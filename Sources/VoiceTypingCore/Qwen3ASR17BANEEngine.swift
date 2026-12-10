import Accelerate
import CoreML
import Foundation

// MARK: - Full-Vocabulary INT8 Embedding Table Reader (`qwen3-embed.bin`)

/// Memory-mapped INT8 embedding table (`u32 count | i32 ids[count] | f32 scales[count] | i8 rows[count * 2048]`).
/// O(1) direct indexing for full 151,936 Qwen3 vocabulary (zero Turkish pruning).
@available(macOS 15.0, *)
public final class Qwen3EmbeddingTable {
    public let vocabSize: Int
    public let hiddenSize: Int

    private let mappedData: Data
    private let scalesOffset: Int
    private let rowsOffset: Int

    public init(url: URL, expectedHiddenSize: Int? = nil) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 4 else {
            throw NSError(
                domain: "Qwen3EmbeddingTable",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "qwen3-embed.bin okunamadı veya bozuk."]
            )
        }

        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian })
        let idsOffset = 4
        let scalesOff = idsOffset + count * 4
        let rowsOff = scalesOff + count * 4
        let remaining = data.count - rowsOff

        let resolvedHidden: Int
        if let expectedHiddenSize {
            resolvedHidden = expectedHiddenSize
        } else if count > 0, remaining > 0, remaining % count == 0 {
            resolvedHidden = remaining / count
        } else {
            resolvedHidden = 2048
        }
        let expectedSize = rowsOff + count * resolvedHidden

        guard count > 0, resolvedHidden > 0, data.count == expectedSize else {
            throw NSError(
                domain: "Qwen3EmbeddingTable",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "qwen3-embed.bin boyutu uyumsuz (\(data.count) != \(expectedSize))."]
            )
        }

        self.vocabSize = count
        self.hiddenSize = resolvedHidden
        self.mappedData = data
        self.scalesOffset = scalesOff
        self.rowsOffset = rowsOff
    }

    @inline(__always)
    public func writeEmbedding(tokenID: Int32, into dst: UnsafeMutablePointer<Float16>) {
        let idx = (tokenID >= 0 && Int(tokenID) < vocabSize) ? Int(tokenID) : 0
        mappedData.withUnsafeBytes { raw in
            let scale = raw.loadUnaligned(fromByteOffset: scalesOffset + idx * 4, as: Float.self)
            let rowPtr = raw.baseAddress!.advanced(by: rowsOffset + idx * hiddenSize).assumingMemoryBound(to: Int8.self)
            for c in 0..<hiddenSize {
                dst[c] = Float16(Float(rowPtr[c]) * scale)
            }
        }
    }
}

// MARK: - Qwen3-ASR 1.7B Pure-Swift CoreML ANE Engine

/// Tek segment deşifresinin metni ve ham token dizisi (LocalAgreement-2 için).
public struct SegmentDecodeResult: Sendable {
    public let text: String
    public let tokens: [Int32]

    public init(text: String, tokens: [Int32]) {
        self.text = text
        self.tokens = tokens
    }
}

@available(macOS 15.0, *)
public final class Qwen3ASR17BANEEngine {
    public static let sampleRate = 16_000
    public static let headDim = 128
    public static let kvMaxLen = 320
    public static let prefillChunkSize = 64
    public static let encoderMelFrames = 800
    public static let encoderAudioTokens = 104
    public static let ropeTheta: Double = 1_000_000.0
    public static let negInfFP16 = Float16(-10000.0)
    public static let zeroFP16 = Float16(0.0)

    // Single-pass budget: up to 12.0s audio (2 x 8s encoder windows -> <=156 tokens) in 320-token KV cache,
    // leaving >= 95 tokens for prompt+custom_vocabulary and decoded Turkish text.
    private static let singlePassMaxSamples = 12 * sampleRate
    private static let segmentTargetSamples = 10 * sampleRate

    public let hiddenSize: Int
    public let modelTag: String

    private let encoderModel: MLModel
    private let part0Prefill: MLModel
    private let part0Decode: MLModel
    private let part1Prefill: MLModel
    private let part1Decode: MLModel

    public let embeddings: Qwen3EmbeddingTable
    public let tokenizer: Qwen3BPETokenizer
    private let melExtractor = WhisperMelExtractor()

    // 8 sn'lik ilk encoder penceresi önbelleği (8-12 sn canlı akışta tekrar encode önler)
    private var cachedFirstWindowKey: UInt64 = 0
    private var cachedFirstWindowEmbeds: [Float16] = []
    private var cachedFirstWindowTokens: Int = 0

    // Precomputed RoPE cos/sin tables: [kvMaxLen, headDim]
    private let cosTable: [Float16]
    private let sinTable: [Float16]

    // Reusable pre-allocated CoreML input/output buffers (zero heap allocation in hot decode loop)
    private let melArray: MLMultiArray
    private let keyMaskArray: MLMultiArray
    private let audioOutBacking: MLMultiArray
    private let prefillX: MLMultiArray
    private let prefillCos: MLMultiArray
    private let prefillSin: MLMultiArray
    private let prefillMask: MLMultiArray
    private let hMidPrefillBacking: MLMultiArray
    private let decodeX: MLMultiArray
    private let decodeCos: MLMultiArray
    private let decodeSin: MLMultiArray
    private let decodeMask: MLMultiArray
    private let hMidDecodeBacking: MLMultiArray
    private let tokenOutBacking: MLMultiArray
    private let posArray: MLMultiArray

    // Reusable CoreML feature providers & zero-copy output backing options
    private let encOptions: MLPredictionOptions
    private let p0PrefillOptions: MLPredictionOptions
    private let p1PrefillOptions: MLPredictionOptions
    private let p0DecodeOptions: MLPredictionOptions
    private let p1DecodeOptions: MLPredictionOptions
    private let encInputProvider: MLDictionaryFeatureProvider
    private let p0PrefillInputProvider: MLDictionaryFeatureProvider
    private let p1PrefillInputProvider: MLDictionaryFeatureProvider
    private let p0DecodeInputProvider: MLDictionaryFeatureProvider
    private let p1DecodeInputProvider: MLDictionaryFeatureProvider

    private struct LoadedModels: @unchecked Sendable {
        let encoder: MLModel
        let part0Prefill: MLModel
        let part0Decode: MLModel
        let part1Prefill: MLModel
        let part1Decode: MLModel
    }

    private final class LoadResultBox: @unchecked Sendable {
        var result: Result<LoadedModels, Error>?
    }

    /// 3 `MLModelAsset` (encoder + 2 decoder yarısı) üzerinden 5 `MLModel` tutamağını
    /// eşzamanlı yükler. Aynı asset `prefill` ve `decode` için paylaşıldığından ağırlıklar
    /// bir kez açılır; `.fastPrediction` ipucu kullanılmaz (2+ GB özelleştirilmiş ANE yazar).
    private static func loadModelsInParallel(
        encoderURL: URL,
        part0URL: URL,
        part1URL: URL,
        computeUnits: MLComputeUnits
    ) throws -> LoadedModels {
        let box = LoadResultBox()
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            @Sendable func makeConfig(_ functionName: String?) -> MLModelConfiguration {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = computeUnits
                if let functionName {
                    cfg.functionName = functionName
                }
                return cfg
            }
            do {
                let encAsset = try MLModelAsset(url: encoderURL)
                let p0Asset = try MLModelAsset(url: part0URL)
                let p1Asset = try MLModelAsset(url: part1URL)
                async let enc = MLModel.load(asset: encAsset, configuration: makeConfig(nil))
                async let p0p = MLModel.load(asset: p0Asset, configuration: makeConfig("prefill"))
                async let p0d = MLModel.load(asset: p0Asset, configuration: makeConfig("decode"))
                async let p1p = MLModel.load(asset: p1Asset, configuration: makeConfig("prefill"))
                async let p1d = MLModel.load(asset: p1Asset, configuration: makeConfig("decode"))
                let models = try await LoadedModels(
                    encoder: enc,
                    part0Prefill: p0p,
                    part0Decode: p0d,
                    part1Prefill: p1p,
                    part1Decode: p1d
                )
                box.result = .success(models)
            } catch {
                box.result = .failure(error)
            }
            sem.signal()
        }
        sem.wait()
        guard let result = box.result else {
            throw NSError(
                domain: "Qwen3ASR17BANEEngine",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "CoreML ANE modelleri yüklenemedi."]
            )
        }
        return try result.get()
    }

    public init(directory: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let tLoad = CFAbsoluteTimeGetCurrent()
        self.embeddings = try Qwen3EmbeddingTable(url: directory.appendingPathComponent("qwen3-embed.bin"))
        self.hiddenSize = embeddings.hiddenSize
        self.modelTag = (embeddings.hiddenSize <= 1024) ? "Qwen3-0.6B-ANE" : "Qwen3-1.7B-ANE"
        self.tokenizer = try Qwen3BPETokenizer(directory: directory)

        let loaded = try Self.loadModelsInParallel(
            encoderURL: directory.appendingPathComponent("AudioEncoder8s.mlmodelc"),
            part0URL: directory.appendingPathComponent("Qwen3DecoderPart0of2.mlmodelc"),
            part1URL: directory.appendingPathComponent("Qwen3DecoderPart1of2.mlmodelc"),
            computeUnits: computeUnits
        )
        self.encoderModel = loaded.encoder
        self.part0Prefill = loaded.part0Prefill
        self.part0Decode = loaded.part0Decode
        self.part1Prefill = loaded.part1Prefill
        self.part1Decode = loaded.part1Decode
        print(String(format: "[\(self.modelTag)] 5 CoreML ANE modeli paralel yüklendi (%.2f sn, hidden=%d).", CFAbsoluteTimeGetCurrent() - tLoad, self.hiddenSize))
        // LaunchAgent stdout dosyaya yönlendirilir (tam tamponlu): yükleme süresi anında app.log'a düşsün.
        fflush(stdout)

        // Precompute RoPE tables [kvMaxLen, headDim]
        let half = Self.headDim / 2
        var invFreq = [Double](repeating: 0, count: half)
        for i in 0..<half {
            invFreq[i] = 1.0 / pow(Self.ropeTheta, Double(2 * i) / Double(Self.headDim))
        }
        var cTab = [Float16](repeating: 0, count: Self.kvMaxLen * Self.headDim)
        var sTab = [Float16](repeating: 0, count: Self.kvMaxLen * Self.headDim)
        for pos in 0..<Self.kvMaxLen {
            let row = pos * Self.headDim
            for i in 0..<half {
                let angle = Double(pos) * invFreq[i]
                let cv = Float16(cos(angle))
                let sv = Float16(sin(angle))
                cTab[row + i] = cv
                cTab[row + half + i] = cv
                sTab[row + i] = sv
                sTab[row + half + i] = sv
            }
        }
        self.cosTable = cTab
        self.sinTable = sTab

        self.melArray = try MLMultiArray(shape: [1, 128, NSNumber(value: Self.encoderMelFrames)], dataType: .float16)
        self.keyMaskArray = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.encoderAudioTokens)], dataType: .float16)
        self.audioOutBacking = try MLMultiArray(shape: [NSNumber(value: Self.encoderAudioTokens), NSNumber(value: self.hiddenSize)], dataType: .float16)
        self.prefillX = try MLMultiArray(shape: [1, NSNumber(value: Self.prefillChunkSize), NSNumber(value: self.hiddenSize)], dataType: .float16)
        self.prefillCos = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.prefillChunkSize), NSNumber(value: Self.headDim)], dataType: .float16)
        self.prefillSin = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.prefillChunkSize), NSNumber(value: Self.headDim)], dataType: .float16)
        self.prefillMask = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.prefillChunkSize), NSNumber(value: Self.kvMaxLen)], dataType: .float16)
        self.hMidPrefillBacking = try MLMultiArray(shape: [1, NSNumber(value: Self.prefillChunkSize), NSNumber(value: self.hiddenSize)], dataType: .float16)
        self.decodeX = try MLMultiArray(shape: [1, 1, NSNumber(value: self.hiddenSize)], dataType: .float16)
        self.decodeCos = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        self.decodeSin = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        self.decodeMask = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.kvMaxLen)], dataType: .float16)
        self.hMidDecodeBacking = try MLMultiArray(shape: [1, 1, NSNumber(value: self.hiddenSize)], dataType: .float16)
        self.tokenOutBacking = try MLMultiArray(shape: [1, 1], dataType: .int32)
        self.posArray = try MLMultiArray(shape: [1], dataType: .int32)

        let eOpts = MLPredictionOptions()
        eOpts.outputBackings = ["audio": audioOutBacking]
        self.encOptions = eOpts

        let p0POpts = MLPredictionOptions()
        p0POpts.outputBackings = ["h": hMidPrefillBacking]
        self.p0PrefillOptions = p0POpts

        let p1POpts = MLPredictionOptions()
        p1POpts.outputBackings = ["token": tokenOutBacking]
        self.p1PrefillOptions = p1POpts

        let p0DOpts = MLPredictionOptions()
        p0DOpts.outputBackings = ["h": hMidDecodeBacking]
        self.p0DecodeOptions = p0DOpts

        let p1DOpts = MLPredictionOptions()
        p1DOpts.outputBackings = ["token": tokenOutBacking]
        self.p1DecodeOptions = p1DOpts

        self.encInputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "mel": MLFeatureValue(multiArray: melArray),
            "key_mask": MLFeatureValue(multiArray: keyMaskArray),
        ])
        self.p0PrefillInputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "x": MLFeatureValue(multiArray: prefillX),
            "cos": MLFeatureValue(multiArray: prefillCos),
            "sin": MLFeatureValue(multiArray: prefillSin),
            "mask": MLFeatureValue(multiArray: prefillMask),
            "pos": MLFeatureValue(multiArray: posArray),
        ])
        self.p1PrefillInputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "x": MLFeatureValue(multiArray: hMidPrefillBacking),
            "cos": MLFeatureValue(multiArray: prefillCos),
            "sin": MLFeatureValue(multiArray: prefillSin),
            "mask": MLFeatureValue(multiArray: prefillMask),
            "pos": MLFeatureValue(multiArray: posArray),
        ])
        self.p0DecodeInputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "x": MLFeatureValue(multiArray: decodeX),
            "cos": MLFeatureValue(multiArray: decodeCos),
            "sin": MLFeatureValue(multiArray: decodeSin),
            "mask": MLFeatureValue(multiArray: decodeMask),
            "pos": MLFeatureValue(multiArray: posArray),
        ])
        self.p1DecodeInputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "x": MLFeatureValue(multiArray: hMidDecodeBacking),
            "cos": MLFeatureValue(multiArray: decodeCos),
            "sin": MLFeatureValue(multiArray: decodeSin),
            "mask": MLFeatureValue(multiArray: decodeMask),
            "pos": MLFeatureValue(multiArray: posArray),
        ])
    }

    public func warmUp() throws {
        let dummySamples = [Float](repeating: 0, count: 16_000)
        _ = try transcribeSegment(
            samples: dummySamples,
            language: "tr",
            customVocabulary: "",
            maxNewTokens: 1,
            isCancelled: { false },
            logMetrics: false
        )
    }

    public func transcribeWAV(
        wavData: Data,
        language: String,
        customVocabulary: String,
        isCancelled: () -> Bool
    ) throws -> String {
        let samples = try WAVPCM16Loader.load16kMonoFloatSamples(from: wavData)
        return try transcribeSamples(
            samples,
            language: language,
            customVocabulary: customVocabulary,
            isCancelled: isCancelled
        )
    }

    public func transcribeSamples(
        _ samples: [Float],
        language: String,
        customVocabulary: String,
        isCancelled: () -> Bool,
        onPartialText: ((String) -> Void)? = nil
    ) throws -> String {
        guard !samples.isEmpty else { return "" }

        let segments: [ArraySlice<Float>]
        if samples.count <= Self.singlePassMaxSamples {
            segments = [samples[...]]
        } else {
            segments = splitAtSilenceValleys(samples)
        }

        var parts: [String] = []
        parts.reserveCapacity(segments.count)
        for seg in segments {
            if isCancelled() {
                throw CancellationError()
            }
            let prefixSoFar = parts.reduce("") { Self.joinTranscriptSegments($0, $1) }
            let segmentStreamCallback: ((String) -> Void)? = onPartialText.map { cb in
                { partial in
                    if prefixSoFar.isEmpty {
                        cb(partial)
                    } else if !partial.isEmpty {
                        cb("\(prefixSoFar) \(partial)")
                    }
                }
            }
            let text = try transcribeSegment(
                samples: Array(seg),
                language: language,
                customVocabulary: customVocabulary,
                maxNewTokens: 160,
                isCancelled: isCancelled,
                logMetrics: true,
                onPartialText: segmentStreamCallback
            ).text
            if !text.isEmpty {
                parts.append(text)
            }
        }
        return parts.reduce("") { Self.joinTranscriptSegments($0, $1) }
    }

    /// İki ardışık segment metnini birleştirir. Kesilen ses sonuna model yapay bir nokta ekler
    /// (ör. "henüz. kesin bir karar"); devam eden kelime küçük harfle başlıyorsa ve noktadan önceki
    /// kelime yalnızca harflerden oluşuyorsa (kısaltma/sayı sırası değilse) bu nokta kaldırılır.
    public static func joinTranscriptSegments(_ a: String, _ b: String) -> String {
        var left = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        if left.hasSuffix("."), !left.hasSuffix(".."), let first = right.first, first.isLowercase {
            let body = left.dropLast()
            if let lastWord = body.split(whereSeparator: { $0.isWhitespace }).last,
               lastWord.count >= 3,
               lastWord.allSatisfy({ $0.isLetter }) {
                left = String(body)
            }
        }
        return "\(left) \(right)"
    }

    public func transcribeSingleSegment(
        _ samples: [Float],
        language: String,
        customVocabulary: String,
        maxNewTokens: Int = 160,
        logMetrics: Bool = false,
        isCancelled: () -> Bool,
        onPartialText: ((String) -> Void)? = nil
    ) throws -> String {
        return try transcribeSegment(
            samples: samples,
            language: language,
            customVocabulary: customVocabulary,
            maxNewTokens: maxNewTokens,
            isCancelled: isCancelled,
            logMetrics: logMetrics,
            onPartialText: onPartialText
        ).text
    }

    /// `forcedPrefixTokens`: önceki iki önizlemenin üzerinde uzlaştığı (LocalAgreement-2) token
    /// öneki. Bu tokenlar `<asr_text>` sonrasına paralel `prefill` ile (≈ 25 ms) işlenir; özyinelemeli
    /// decode yalnızca yeni konuşulan kısmı üretir. Dönen `tokens` önek + yeni tokenların tamamıdır.
    public func transcribeSingleSegmentWithTokens(
        _ samples: [Float],
        language: String,
        customVocabulary: String,
        forcedPrefixTokens: [Int32] = [],
        maxNewTokens: Int = 160,
        logMetrics: Bool = false,
        isCancelled: () -> Bool,
        onPartialText: ((String) -> Void)? = nil
    ) throws -> SegmentDecodeResult {
        return try transcribeSegment(
            samples: samples,
            language: language,
            customVocabulary: customVocabulary,
            maxNewTokens: maxNewTokens,
            isCancelled: isCancelled,
            logMetrics: logMetrics,
            onPartialText: onPartialText,
            forcedPrefixTokens: forcedPrefixTokens
        )
    }

    public static func computeRMS(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var meanSq: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_measqv(base, 1, &meanSq, vDSP_Length(samples.count))
        }
        return sqrt(max(0, meanSq))
    }

    /// Geriye dönük uyumluluk: eski tek-40 ms çukur araması artık güvenli sessizlik arayıcısına yönlenir.
    public static func lowestEnergyValleyIndex(in samples: [Float], searchStart: Int, searchEnd: Int) -> Int {
        bestSilenceCutIndex(in: samples, searchStart: searchStart, searchEnd: searchEnd)
    }

    /// Kesintisiz uzun konuşmayı bölmek için KELİME ORTASINA DÜŞMEYEN kesim noktası bulur.
    ///
    /// Faz 1: `searchStart..<searchEnd` içinde sürekli sessizlik koşularını (40 ms pencerelerin RMS'i
    /// `silenceThreshold` altında) arar. >= 400 ms'lik gerçek bir duraklama varsa en SON olanın (en uzun
    /// cümleyi tek geçişte tutar), aksi halde `minGapSamples` (160 ms) ve üstü en UZUN koşunun ortasından keser.
    /// Faz 2: Hiç sessizlik koşusu yoksa 160 ms'lik EN DÜŞÜK enerjili pencerenin ortasından keser; tek bir
    /// 40 ms'lik patlayıcı ünsüz çukuru ("Post|greSQL") asla tek başına kesim noktası seçilmez.
    public static func bestSilenceCutIndex(
        in samples: [Float],
        searchStart: Int,
        searchEnd: Int,
        silenceThreshold: Float = 0.004,
        minGapSamples: Int = 2_560
    ) -> Int {
        let rmsWindow = 640         // 40 ms @ 16 kHz
        let step = 320              // 20 ms
        let pauseRunSamples = 6_400 // 400 ms: gerçek duraklama / cümle sınırı
        let lo = max(0, min(samples.count, searchStart))
        let hi = max(lo, min(samples.count, searchEnd))
        guard hi - lo >= rmsWindow else {
            return min(samples.count, max(0, (searchStart + searchEnd) / 2))
        }

        // Faz 1: 40 ms pencerelerin sessizlik bayrakları (20 ms adım) -> ardışık sessiz koşular.
        let thresholdSq = silenceThreshold * silenceThreshold
        var quiet: [Bool] = []
        quiet.reserveCapacity((hi - lo - rmsWindow) / step + 1)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var idx = lo
            while idx + rmsWindow <= hi {
                var meanSq: Float = 0
                vDSP_measqv(base.advanced(by: idx), 1, &meanSq, vDSP_Length(rmsWindow))
                quiet.append(meanSq < thresholdSq)
                idx += step
            }
        }

        var latestPauseRun: (start: Int, end: Int)?
        var longestRun: (start: Int, end: Int)?
        var i = 0
        while i < quiet.count {
            if !quiet[i] {
                i += 1
                continue
            }
            var j = i
            while j + 1 < quiet.count, quiet[j + 1] {
                j += 1
            }
            let runStart = lo + i * step
            let runEnd = lo + j * step + rmsWindow
            let length = runEnd - runStart
            if length >= minGapSamples {
                if length >= pauseRunSamples {
                    latestPauseRun = (runStart, runEnd)
                }
                if let best = longestRun {
                    if length >= best.end - best.start {
                        longestRun = (runStart, runEnd)
                    }
                } else {
                    longestRun = (runStart, runEnd)
                }
            }
            i = j + 1
        }
        if let run = latestPauseRun ?? longestRun {
            return (run.start + run.end) / 2
        }

        // Faz 2: sessizlik koşusu yok -> 160 ms'lik en düşük enerjili pencerenin ortası.
        let wide = min(2_560, hi - lo)
        var bestIdx = lo
        var bestEnergy: Float = .greatestFiniteMagnitude
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var idx = lo
            while idx + wide <= hi {
                var meanSq: Float = 0
                vDSP_measqv(base.advanced(by: idx), 1, &meanSq, vDSP_Length(wide))
                if meanSq < bestEnergy {
                    bestEnergy = meanSq
                    bestIdx = idx
                }
                idx += step
            }
        }
        return bestIdx + wide / 2
    }

    // MARK: - Single-Segment ANE Pipeline (<= 12s)

    private func transcribeSegment(
        samples: [Float],
        language: String,
        customVocabulary: String,
        maxNewTokens: Int,
        isCancelled: () -> Bool,
        logMetrics: Bool,
        onPartialText: ((String) -> Void)? = nil,
        forcedPrefixTokens: [Int32] = []
    ) throws -> SegmentDecodeResult {
        let tTotalStart = CFAbsoluteTimeGetCurrent()

        let (mel, totalFrames) = melExtractor.extract(samples: samples)
        var audioEmbeds: [Float16] = []
        var audioTokenCount = 0

        let tEncStart = CFAbsoluteTimeGetCurrent()
        var frameOffset = 0
        while frameOffset < totalFrames {
            let chunkFrames = min(Self.encoderMelFrames, totalFrames - frameOffset)
            if frameOffset == 0 && chunkFrames == Self.encoderMelFrames && totalFrames > Self.encoderMelFrames {
                let winKey = Self.firstWindowHash(mel: mel, totalFrames: totalFrames)
                if winKey != 0 && winKey == cachedFirstWindowKey && !cachedFirstWindowEmbeds.isEmpty {
                    audioEmbeds.append(contentsOf: cachedFirstWindowEmbeds)
                    audioTokenCount += cachedFirstWindowTokens
                    frameOffset += chunkFrames
                    continue
                }
                let (winEmbeds, winTokens) = try encode8sWindow(
                    mel: mel,
                    totalFrames: totalFrames,
                    frameOffset: frameOffset,
                    windowFrames: chunkFrames
                )
                cachedFirstWindowKey = winKey
                cachedFirstWindowEmbeds = winEmbeds
                cachedFirstWindowTokens = winTokens
                audioEmbeds.append(contentsOf: winEmbeds)
                audioTokenCount += winTokens
                frameOffset += chunkFrames
                continue
            }
            let (winEmbeds, winTokens) = try encode8sWindow(
                mel: mel,
                totalFrames: totalFrames,
                frameOffset: frameOffset,
                windowFrames: chunkFrames
            )
            audioEmbeds.append(contentsOf: winEmbeds)
            audioTokenCount += winTokens
            frameOffset += chunkFrames
        }
        let encMs = (CFAbsoluteTimeGetCurrent() - tEncStart) * 1000.0

        // Prompt construction (System custom_vocabulary + User Audio + Assistant prompt)
        var prefixIDs: [Int32] = [
            Qwen3BPETokenizer.SpecialToken.imStart,
            Qwen3BPETokenizer.SpecialToken.system,
            Qwen3BPETokenizer.SpecialToken.newline,
        ]
        let cleanedVocab = customVocabulary
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        if !cleanedVocab.isEmpty {
            let ctxIDs = tokenizer.encode(cleanedVocab)
            let maxCtx = max(0, min(48, Self.kvMaxLen - audioTokenCount - 96))
            prefixIDs.append(contentsOf: ctxIDs.prefix(maxCtx))
        }
        prefixIDs.append(contentsOf: [
            Qwen3BPETokenizer.SpecialToken.imEnd,
            Qwen3BPETokenizer.SpecialToken.newline,
            Qwen3BPETokenizer.SpecialToken.imStart,
            Qwen3BPETokenizer.SpecialToken.user,
            Qwen3BPETokenizer.SpecialToken.newline,
            Qwen3BPETokenizer.SpecialToken.audioStart,
        ])

        var suffixIDs: [Int32] = [
            Qwen3BPETokenizer.SpecialToken.audioEnd,
            Qwen3BPETokenizer.SpecialToken.imEnd,
            Qwen3BPETokenizer.SpecialToken.newline,
            Qwen3BPETokenizer.SpecialToken.imStart,
            Qwen3BPETokenizer.SpecialToken.assistant,
            Qwen3BPETokenizer.SpecialToken.newline,
        ]
        let normLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normLang.hasPrefix("tr") {
            suffixIDs.append(contentsOf: [
                Qwen3BPETokenizer.SpecialToken.language,
                Qwen3BPETokenizer.SpecialToken.turkish,
                Qwen3BPETokenizer.SpecialToken.asrText,
            ])
        } else if normLang.hasPrefix("en") {
            suffixIDs.append(contentsOf: [
                Qwen3BPETokenizer.SpecialToken.language,
                Qwen3BPETokenizer.SpecialToken.english,
                Qwen3BPETokenizer.SpecialToken.asrText,
            ])
        }

        // LocalAgreement-2 kilitli önek: `<asr_text>` sonrasına eklenir ve paralel prefill ile işlenir.
        var appliedForced: [Int32] = []
        if !forcedPrefixTokens.isEmpty,
           suffixIDs.last == Qwen3BPETokenizer.SpecialToken.asrText {
            let maxForced = max(0, Self.kvMaxLen - prefixIDs.count - audioTokenCount - suffixIDs.count - 24)
            appliedForced = Array(forcedPrefixTokens.prefix(maxForced))
            suffixIDs.append(contentsOf: appliedForced)
        }

        let promptTokenCount = prefixIDs.count + audioTokenCount + suffixIDs.count
        guard promptTokenCount < Self.kvMaxLen - 4 else {
            throw NSError(
                domain: "Qwen3ASR17BANEEngine",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Ses parçası bağlam penceresini aştı (\(promptTokenCount) token)."]
            )
        }

        // Pack contiguous Float16 prompt embeddings [promptTokenCount, hiddenSize]
        var promptEmbeds = [Float16](repeating: 0, count: promptTokenCount * self.hiddenSize)
        promptEmbeds.withUnsafeMutableBufferPointer { dst in
            let base = dst.baseAddress!
            var row = 0
            for tid in prefixIDs {
                embeddings.writeEmbedding(tokenID: tid, into: base.advanced(by: row * self.hiddenSize))
                row += 1
            }
            audioEmbeds.withUnsafeBufferPointer { aBuf in
                base.advanced(by: row * self.hiddenSize).initialize(from: aBuf.baseAddress!, count: audioTokenCount * self.hiddenSize)
            }
            row += audioTokenCount
            for tid in suffixIDs {
                embeddings.writeEmbedding(tokenID: tid, into: base.advanced(by: row * self.hiddenSize))
                row += 1
            }
        }

        let state0 = part0Prefill.makeState()
        let state1 = part1Prefill.makeState()

        // 1. Prefill positions 0 ..< (promptTokenCount - 1)
        let tPrefillStart = CFAbsoluteTimeGetCurrent()
        let prefillCount = promptTokenCount - 1
        var pos = 0

        while pos + 4 <= prefillCount && pos + Self.prefillChunkSize <= Self.kvMaxLen {
            let chunkLen = min(Self.prefillChunkSize, prefillCount - pos)
            try runPrefillChunk(
                promptEmbeds: promptEmbeds,
                startPos: pos,
                validLen: chunkLen,
                state0: state0,
                state1: state1
            )
            pos += chunkLen
        }

        while pos < prefillCount {
            if isCancelled() { throw CancellationError() }
            promptEmbeds.withUnsafeBufferPointer { pBuf in
                let ptr = decodeX.dataPointer.assumingMemoryBound(to: Float16.self)
                ptr.initialize(from: pBuf.baseAddress!.advanced(by: pos * self.hiddenSize), count: self.hiddenSize)
            }
            _ = try runDecodeStep(pos: pos, state0: state0, state1: state1)
            pos += 1
        }
        let prefillMs = (CFAbsoluteTimeGetCurrent() - tPrefillStart) * 1000.0

        // 2. Autoregressive Decode starting at pos = promptTokenCount - 1
        let tDecodeStart = CFAbsoluteTimeGetCurrent()
        promptEmbeds.withUnsafeBufferPointer { pBuf in
            let ptr = decodeX.dataPointer.assumingMemoryBound(to: Float16.self)
            ptr.initialize(from: pBuf.baseAddress!.advanced(by: pos * self.hiddenSize), count: self.hiddenSize)
        }

        var generated: [Int32] = appliedForced
        generated.reserveCapacity(appliedForced.count + min(maxNewTokens, 96))
        var newTokenCount = 0

        while pos < Self.kvMaxLen - 1 && newTokenCount < maxNewTokens {
            if isCancelled() { throw CancellationError() }
            let nextTok = try runDecodeStep(pos: pos, state0: state0, state1: state1)
            if nextTok == Qwen3BPETokenizer.SpecialToken.imEnd ||
               nextTok == Qwen3BPETokenizer.SpecialToken.endoftext {
                break
            }
            generated.append(nextTok)
            newTokenCount += 1
            if hasConsecutiveNGramLoop(generated) {
                break
            }
            if let onPartialText {
                var partial = tokenizer.decode(generated)
                while partial.hasSuffix("\u{FFFD}") {
                    partial.removeLast()
                }
                if !partial.isEmpty {
                    onPartialText(partial)
                }
            }
            pos += 1
            let ptr = decodeX.dataPointer.assumingMemoryBound(to: Float16.self)
            embeddings.writeEmbedding(tokenID: nextTok, into: ptr)
        }

        let decodeMs = (CFAbsoluteTimeGetCurrent() - tDecodeStart) * 1000.0
        let totalMs = (CFAbsoluteTimeGetCurrent() - tTotalStart) * 1000.0
        let text = tokenizer.decode(generated)

        if logMetrics {
            let msPerTok = newTokenCount == 0 ? 0.0 : decodeMs / Double(newTokenCount)
            print(
                String(
                    format: "[\(self.modelTag)] enc=%.1fms prefill=%.1fms (%d tok, %d zorlanmış önek) decode=%.1fms (%d yeni tok, %.1f ms/tok) total=%.1fms",
                    encMs, prefillMs, prefillCount, appliedForced.count, decodeMs, newTokenCount, msPerTok, totalMs
                )
            )
        }

        return SegmentDecodeResult(text: text, tokens: generated)
    }

    private func encode8sWindow(
        mel: [Float],
        totalFrames: Int,
        frameOffset: Int,
        windowFrames: Int
    ) throws -> ([Float16], Int) {
        let melPtr = melArray.dataPointer.assumingMemoryBound(to: Float16.self)
        melPtr.initialize(repeating: Self.zeroFP16, count: 128 * Self.encoderMelFrames)

        mel.withUnsafeBufferPointer { src in
            for m in 0..<128 {
                let srcBase = m * totalFrames + frameOffset
                let dstBase = m * Self.encoderMelFrames
                for t in 0..<windowFrames {
                    melPtr[dstBase + t] = Float16(src[srcBase + t])
                }
            }
        }

        let fullChunks = windowFrames / 100
        let rem = windowFrames % 100
        let remTokens = (rem == 0) ? 0 : (((((rem + 1) / 2) + 1) / 2) + 1) / 2
        let nAudio = max(1, min(Self.encoderAudioTokens, fullChunks * 13 + remTokens))

        let kmPtr = keyMaskArray.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<Self.encoderAudioTokens {
            kmPtr[i] = (i < nAudio) ? Self.zeroFP16 : Self.negInfFP16
        }

        let out = try encoderModel.prediction(from: encInputProvider, options: encOptions)
        let audioArr = out.featureValue(for: "audio")?.multiArrayValue ?? audioOutBacking

        let rowStride = audioArr.strides.first?.intValue ?? self.hiddenSize
        let colStride = (audioArr.strides.count > 1 ? audioArr.strides[1].intValue : 1)
        var result = [Float16](repeating: 0, count: nAudio * self.hiddenSize)
        let srcPtr = audioArr.dataPointer.assumingMemoryBound(to: Float16.self)

        if colStride == 1 {
            result.withUnsafeMutableBufferPointer { dst in
                for r in 0..<nAudio {
                    dst.baseAddress!.advanced(by: r * self.hiddenSize).initialize(
                        from: srcPtr.advanced(by: r * rowStride),
                        count: self.hiddenSize
                    )
                }
            }
        } else {
            for r in 0..<nAudio {
                let dstRow = r * self.hiddenSize
                let srcRow = r * rowStride
                for c in 0..<self.hiddenSize {
                    result[dstRow + c] = srcPtr[srcRow + c * colStride]
                }
            }
        }

        return (result, nAudio)
    }

    /// İlk 8 sn'lik (800 mel frame) pencere için hızlı FNV-1a özeti. Canlı akışta 8-12 sn arası
    /// ilk pencere değişmediğinde `AudioEncoder8s` çıktısını önbellekten döndürmek için kullanılır.
    private static func firstWindowHash(mel: [Float], totalFrames: Int) -> UInt64 {
        guard totalFrames >= encoderMelFrames else { return 0 }
        var h: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        // 128 mel bandının 8 örnekli (0..799) izi: < 0.01 ms maliyet
        let probeCols = [0, 77, 199, 341, 487, 613, 733, 799]
        for m in stride(from: 0, to: 128, by: 4) {
            let base = m * totalFrames
            for col in probeCols {
                let bits = UInt64(mel[base + col].bitPattern)
                h = (h ^ bits) &* prime
            }
        }
        return h == 0 ? 1 : h
    }

    private func runPrefillChunk(
        promptEmbeds: [Float16],
        startPos: Int,
        validLen: Int,
        state0: MLState,
        state1: MLState
    ) throws {
        let xPtr = prefillX.dataPointer.assumingMemoryBound(to: Float16.self)
        xPtr.initialize(repeating: Self.zeroFP16, count: Self.prefillChunkSize * self.hiddenSize)
        promptEmbeds.withUnsafeBufferPointer { pBuf in
            xPtr.initialize(from: pBuf.baseAddress!.advanced(by: startPos * self.hiddenSize), count: validLen * self.hiddenSize)
        }

        let cosPtr = prefillCos.dataPointer.assumingMemoryBound(to: Float16.self)
        let sinPtr = prefillSin.dataPointer.assumingMemoryBound(to: Float16.self)
        cosTable.withUnsafeBufferPointer { cBuf in
            cosPtr.initialize(from: cBuf.baseAddress!.advanced(by: startPos * Self.headDim), count: Self.prefillChunkSize * Self.headDim)
        }
        sinTable.withUnsafeBufferPointer { sBuf in
            sinPtr.initialize(from: sBuf.baseAddress!.advanced(by: startPos * Self.headDim), count: Self.prefillChunkSize * Self.headDim)
        }

        let maskPtr = prefillMask.dataPointer.assumingMemoryBound(to: Float16.self)
        maskPtr.initialize(repeating: Self.negInfFP16, count: Self.prefillChunkSize * Self.kvMaxLen)
        for i in 0..<validLen {
            let allowEnd = startPos + i + 1
            let rowStart = i * Self.kvMaxLen
            for j in 0..<allowEnd {
                maskPtr[rowStart + j] = Self.zeroFP16
            }
        }

        posArray.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(startPos)

        _ = try part0Prefill.prediction(from: p0PrefillInputProvider, using: state0, options: p0PrefillOptions)
        _ = try part1Prefill.prediction(from: p1PrefillInputProvider, using: state1, options: p1PrefillOptions)
    }

    private func runDecodeStep(pos: Int, state0: MLState, state1: MLState) throws -> Int32 {
        let cosPtr = decodeCos.dataPointer.assumingMemoryBound(to: Float16.self)
        let sinPtr = decodeSin.dataPointer.assumingMemoryBound(to: Float16.self)
        cosTable.withUnsafeBufferPointer { cBuf in
            cosPtr.initialize(from: cBuf.baseAddress!.advanced(by: pos * Self.headDim), count: Self.headDim)
        }
        sinTable.withUnsafeBufferPointer { sBuf in
            sinPtr.initialize(from: sBuf.baseAddress!.advanced(by: pos * Self.headDim), count: Self.headDim)
        }

        let maskPtr = decodeMask.dataPointer.assumingMemoryBound(to: Float16.self)
        maskPtr.initialize(repeating: Self.negInfFP16, count: Self.kvMaxLen)
        let allowEnd = pos + 1
        for j in 0..<allowEnd {
            maskPtr[j] = Self.zeroFP16
        }

        posArray.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(pos)

        _ = try part0Decode.prediction(from: p0DecodeInputProvider, using: state0, options: p0DecodeOptions)
        let p1Out = try part1Decode.prediction(from: p1DecodeInputProvider, using: state1, options: p1DecodeOptions)
        let tokArr = p1Out.featureValue(for: "token")?.multiArrayValue ?? tokenOutBacking
        return tokArr.dataPointer.assumingMemoryBound(to: Int32.self)[0]
    }

    private func splitAtSilenceValleys(_ samples: [Float]) -> [ArraySlice<Float>] {
        var result: [ArraySlice<Float>] = []
        var start = 0
        // 6.5-11.5 sn penceresinde gerçek bir duraklama (>= 400 ms) veya >= 160 ms sessizlik aranır;
        // tek bir 40 ms'lik ünsüz çukuruna (kelime ortası) asla kesilmez.
        let minWin = Int(6.5 * Double(Self.sampleRate))
        let maxWin = Int(11.5 * Double(Self.sampleRate))
        let rmsWindow = 640 // 40 ms

        while start < samples.count {
            if samples.count - start <= Self.singlePassMaxSamples {
                result.append(samples[start..<samples.count])
                break
            }

            let lo = min(samples.count - rmsWindow, start + minWin)
            let hi = min(samples.count - rmsWindow, start + maxWin)
            var bestCut = start + Self.segmentTargetSamples

            if lo < hi {
                bestCut = Self.bestSilenceCutIndex(in: samples, searchStart: lo, searchEnd: hi)
            }

            bestCut = max(start + 16_000, min(bestCut, samples.count))
            result.append(samples[start..<bestCut])
            start = bestCut
        }
        return result
    }

    private func hasConsecutiveNGramLoop(_ tokens: [Int32]) -> Bool {
        let count = tokens.count
        for n in [4, 6] {
            if count >= n * 3 {
                let a = tokens[(count - n)..<count]
                let b = tokens[(count - 2 * n)..<(count - n)]
                let c = tokens[(count - 3 * n)..<(count - 2 * n)]
                if a.elementsEqual(b) && b.elementsEqual(c) {
                    return true
                }
            }
        }
        return false
    }
}
