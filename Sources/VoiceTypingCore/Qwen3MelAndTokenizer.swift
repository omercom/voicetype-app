import Accelerate
import Foundation

// MARK: - In-Memory WAV PCM16 16kHz Mono Loader

public enum WAVPCM16Loader {
    public static func load16kMonoFloatSamples(from wavData: Data, trailingSilenceSamples: Int = 0) throws -> [Float] {
        guard wavData.count > 44,
              wavData.count <= 40_000_000,
              String(data: wavData.prefix(4), encoding: .ascii) == "RIFF",
              String(data: wavData.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            throw NSError(
                domain: "WAVPCM16Loader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Geçerli bir WAV kaydı bekleniyor."]
            )
        }

        var offset = 12
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var audioFormat: UInt16 = 0
        var pcmRange: Range<Int>? = nil

        while offset + 8 <= wavData.count {
            let chunkID = String(data: wavData.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(wavData.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).littleEndian
            })
            let bodyStart = offset + 8
            let bodyEnd = min(wavData.count, bodyStart + chunkSize)

            if chunkID == "fmt ", bodyEnd - bodyStart >= 16 {
                wavData.withUnsafeBytes { raw in
                    audioFormat = raw.loadUnaligned(fromByteOffset: bodyStart, as: UInt16.self).littleEndian
                    channels = raw.loadUnaligned(fromByteOffset: bodyStart + 2, as: UInt16.self).littleEndian
                    sampleRate = raw.loadUnaligned(fromByteOffset: bodyStart + 4, as: UInt32.self).littleEndian
                    bitsPerSample = raw.loadUnaligned(fromByteOffset: bodyStart + 14, as: UInt16.self).littleEndian
                }
            } else if chunkID == "data" {
                pcmRange = bodyStart..<bodyEnd
                break
            }

            let step = 8 + chunkSize + (chunkSize & 1)
            if step <= 8 { break }
            offset += step
        }

        guard audioFormat == 1, channels >= 1, channels <= 2, sampleRate == 16_000, bitsPerSample == 16,
              let range = pcmRange, range.count > 0 else {
            throw NSError(
                domain: "WAVPCM16Loader",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "16 kHz PCM16 WAV bekleniyor."]
            )
        }

        let chCount = Int(channels)
        let frameCount = range.count / (2 * chCount)
        var samples = [Float](repeating: 0, count: frameCount + max(0, trailingSilenceSamples))
        let scale: Float = 1.0 / 32768.0
        wavData.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: range.lowerBound)
            if chCount == 1 {
                for i in 0..<frameCount {
                    let s = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian
                    samples[i] = Float(s) * scale
                }
            } else {
                for i in 0..<frameCount {
                    let l = base.loadUnaligned(fromByteOffset: (i * 2) * 2, as: Int16.self).littleEndian
                    let r = base.loadUnaligned(fromByteOffset: (i * 2 + 1) * 2, as: Int16.self).littleEndian
                    samples[i] = (Float(l) + Float(r)) * (0.5 * scale)
                }
            }
        }
        return samples
    }
}

// MARK: - Whisper-Compatible 128-Bin Log-Mel Spectrogram Extractor

/// Computes the exact 128-bin Slaney log-mel spectrogram expected by HuggingFace
/// `WhisperFeatureExtractor` and `Qwen/Qwen3-ASR-1.7B`'s `AudioEncoder8s`:
///   - sr = 16000 Hz, n_fft = 400, hop_length = 160, n_mels = 128, fmin = 0, fmax = 8000
///   - exact 400-point DFT (201 positive frequency bins) via BLAS SGEMM on M5 AMX
///   - center reflect padding + final frame dropped (`stft[..., :-1]`)
/// Output layout: `[128, T]` row-major (`mel[m * T + t]`).
public final class WhisperMelExtractor {
    public static let sampleRate = 16_000
    public static let nFFT = 400
    public static let hopLength = 160
    public static let nMels = 128
    public static let nFreqBins = 201 // nFFT / 2 + 1

    private let cosBasis: [Float] // [nFFT, nFreqBins] row-major (windowed)
    private let sinBasis: [Float] // [nFFT, nFreqBins] row-major (windowed)
    private let melFilter: [Float] // [nMels, nFreqBins] row-major

    public init() {
        // Periodic Hann window matching torch.hann_window(400, periodic=True)
        var win = [Float](repeating: 0, count: Self.nFFT)
        let twoPiOverN = (2.0 * Double.pi) / Double(Self.nFFT)
        for n in 0..<Self.nFFT {
            win[n] = Float(0.5 * (1.0 - cos(twoPiOverN * Double(n))))
        }

        // Precompute windowed DFT basis matrices [nFFT, nFreqBins]
        var cBasis = [Float](repeating: 0, count: Self.nFFT * Self.nFreqBins)
        var sBasis = [Float](repeating: 0, count: Self.nFFT * Self.nFreqBins)
        for n in 0..<Self.nFFT {
            let w = Double(win[n])
            for k in 0..<Self.nFreqBins {
                let angle = twoPiOverN * Double(k * n)
                cBasis[n * Self.nFreqBins + k] = Float(w * cos(angle))
                sBasis[n * Self.nFreqBins + k] = Float(-w * sin(angle))
            }
        }
        self.cosBasis = cBasis
        self.sinBasis = sBasis
        self.melFilter = Self.buildSlaneyMelFilterBank()
    }

    public func extract(samples: [Float]) -> (mel: [Float], frameCount: Int) {
        let count = samples.count
        let frameCount = max(1, count / Self.hopLength)
        if count == 0 {
            return ([Float](repeating: -1.0, count: Self.nMels), 1)
        }

        let halfFFT = Self.nFFT / 2
        var frames = [Float](repeating: 0, count: frameCount * Self.nFFT)
        samples.withUnsafeBufferPointer { src in
            let maxIdx = count - 1
            for t in 0..<frameCount {
                let baseOffset = t * Self.hopLength - halfFFT
                let rowStart = t * Self.nFFT
                for n in 0..<Self.nFFT {
                    var idx = baseOffset + n
                    if count > 1 {
                        if idx < 0 { idx = -idx }
                        if idx > maxIdx { idx = 2 * maxIdx - idx }
                        if idx < 0 { idx = 0 }
                        if idx > maxIdx { idx = maxIdx }
                    } else {
                        idx = 0
                    }
                    frames[rowStart + n] = src[idx]
                }
            }
        }

        // Real & Imag parts: [frameCount, nFreqBins]
        var realOut = [Float](repeating: 0, count: frameCount * Self.nFreqBins)
        var imagOut = [Float](repeating: 0, count: frameCount * Self.nFreqBins)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(frameCount), Int32(Self.nFreqBins), Int32(Self.nFFT),
            1.0,
            frames, Int32(Self.nFFT),
            cosBasis, Int32(Self.nFreqBins),
            0.0,
            &realOut, Int32(Self.nFreqBins)
        )
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasNoTrans,
            Int32(frameCount), Int32(Self.nFreqBins), Int32(Self.nFFT),
            1.0,
            frames, Int32(Self.nFFT),
            sinBasis, Int32(Self.nFreqBins),
            0.0,
            &imagOut, Int32(Self.nFreqBins)
        )

        // Power spectrum: real^2 + imag^2 [frameCount, nFreqBins]
        var power = [Float](repeating: 0, count: frameCount * Self.nFreqBins)
        vDSP_vsq(realOut, 1, &realOut, 1, vDSP_Length(realOut.count))
        vDSP_vsq(imagOut, 1, &imagOut, 1, vDSP_Length(imagOut.count))
        vDSP_vadd(realOut, 1, imagOut, 1, &power, 1, vDSP_Length(power.count))

        // Mel projection: melFilter[nMels, nFreqBins] * power^T[nFreqBins, frameCount] -> [nMels, frameCount]
        var mel = [Float](repeating: 0, count: Self.nMels * frameCount)
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasTrans,
            Int32(Self.nMels), Int32(frameCount), Int32(Self.nFreqBins),
            1.0,
            melFilter, Int32(Self.nFreqBins),
            power, Int32(Self.nFreqBins),
            0.0,
            &mel, Int32(frameCount)
        )

        // Clamp >= 1e-10 -> log10 -> clamp max(val, maxVal - 8.0) -> (val + 4.0) / 4.0
        var minPower: Float = 1e-10
        var maxPower: Float = Float.greatestFiniteMagnitude
        vDSP_vclip(mel, 1, &minPower, &maxPower, &mel, 1, vDSP_Length(mel.count))

        var countInt = Int32(mel.count)
        vvlog10f(&mel, mel, &countInt)

        var maxLog: Float = -Float.greatestFiniteMagnitude
        vDSP_maxv(mel, 1, &maxLog, vDSP_Length(mel.count))

        var lowerLog = maxLog - 8.0
        vDSP_vclip(mel, 1, &lowerLog, &maxPower, &mel, 1, vDSP_Length(mel.count))

        var addFour: Float = 4.0
        var quarter: Float = 0.25
        vDSP_vsadd(mel, 1, &addFour, &mel, 1, vDSP_Length(mel.count))
        vDSP_vsmul(mel, 1, &quarter, &mel, 1, vDSP_Length(mel.count))

        return (mel, frameCount)
    }

    private static func hzToMelSlaney(_ hz: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if hz >= minLogHz {
            return minLogMel + log(hz / minLogHz) / logStep
        }
        return hz / fSp
    }

    private static func melToHzSlaney(_ mel: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        if mel >= minLogMel {
            return minLogHz * exp(logStep * (mel - minLogMel))
        }
        return fSp * mel
    }

    private static func buildSlaneyMelFilterBank() -> [Float] {
        let melMin = hzToMelSlaney(0.0)
        let melMax = hzToMelSlaney(Double(sampleRate) / 2.0)
        var melPts = [Double](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            melPts[i] = melMin + (melMax - melMin) * Double(i) / Double(nMels + 1)
        }
        let hzPts = melPts.map(melToHzSlaney)

        var fftFreqs = [Double](repeating: 0, count: nFreqBins)
        for k in 0..<nFreqBins {
            fftFreqs[k] = (Double(sampleRate) / 2.0) * Double(k) / Double(nFreqBins - 1)
        }

        var filters = [Float](repeating: 0, count: nMels * nFreqBins)
        for m in 0..<nMels {
            let left = hzPts[m]
            let center = hzPts[m + 1]
            let right = hzPts[m + 2]
            let enorm = 2.0 / (right - left)
            let dLeft = center - left
            let dRight = right - center
            let rowStart = m * nFreqBins
            for k in 0..<nFreqBins {
                let f = fftFreqs[k]
                let lower = (f - left) / dLeft
                let upper = (right - f) / dRight
                let w = max(0.0, min(lower, upper)) * enorm
                filters[rowStart + k] = Float(w)
            }
        }
        return filters
    }
}

// MARK: - Qwen3 Full-Vocabulary Byte-Level BPE Tokenizer (151,936 tokens, Turkish-safe)

public final class Qwen3BPETokenizer {
    public enum SpecialToken {
        public static let endoftext: Int32 = 151643
        public static let imStart: Int32 = 151644
        public static let imEnd: Int32 = 151645
        public static let audioStart: Int32 = 151669
        public static let audioEnd: Int32 = 151670
        public static let audioPad: Int32 = 151676
        public static let asrText: Int32 = 151704
        public static let system: Int32 = 8948
        public static let user: Int32 = 872
        public static let assistant: Int32 = 77091
        public static let newline: Int32 = 198
        public static let language: Int32 = 11528
        public static let turkish: Int32 = 23734  // " Turkish"
        public static let english: Int32 = 6364   // " English"
    }

    private let idToToken: [Int32: String]
    private let tokenToId: [String: Int32]
    private let bpeMergeRanks: [String: Int]
    private let preTokenRegex: NSRegularExpression?

    public var vocabCount: Int { tokenToId.count }

    public init(directory: URL) throws {
        let vocabData = try Data(contentsOf: directory.appendingPathComponent("vocab.json"))
        guard let rawVocab = try JSONSerialization.jsonObject(with: vocabData) as? [String: Int] else {
            throw NSError(
                domain: "Qwen3BPETokenizer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Geçersiz Qwen3 vocab.json."]
            )
        }

        var t2i: [String: Int32] = [:]
        var i2t: [Int32: String] = [:]
        t2i.reserveCapacity(rawVocab.count)
        i2t.reserveCapacity(rawVocab.count)
        for (tok, idx) in rawVocab {
            let tid = Int32(idx)
            t2i[tok] = tid
            i2t[tid] = tok
        }
        self.tokenToId = t2i
        self.idToToken = i2t

        let mergesText = try String(contentsOf: directory.appendingPathComponent("merges.txt"), encoding: .utf8)
        var ranks: [String: Int] = [:]
        var rank = 0
        for line in mergesText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .newlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            ranks[trimmed] = rank
            rank += 1
        }
        self.bpeMergeRanks = ranks

        // Standard Qwen2/Qwen3 regex pre-tokenizer (lossless UTF-8 word/punctuation/digit splitting)
        let pattern = "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"
        self.preTokenRegex = try? NSRegularExpression(pattern: pattern, options: [])
    }

    public func encode(_ text: String) -> [Int32] {
        guard !text.isEmpty else { return [] }
        let chunks = preTokenize(text)
        var result: [Int32] = []
        result.reserveCapacity(chunks.count * 2)

        for chunk in chunks {
            let byteEncoded = encodeByteLevel(chunk)
            for piece in bpe(byteEncoded) {
                if let tid = tokenToId[piece] {
                    result.append(tid)
                } else {
                    for ch in piece {
                        if let tid = tokenToId[String(ch)] {
                            result.append(tid)
                        }
                    }
                }
            }
        }
        return result
    }

    public func decode(_ tokenIDs: [Int32]) -> String {
        // When language wasn't forced, strip prefix up through `<asr_text>` (151704)
        var slice = ArraySlice(tokenIDs)
        if let asrIdx = slice.firstIndex(of: SpecialToken.asrText) {
            slice = slice[(asrIdx + 1)...]
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(slice.count * 4)
        for tid in slice {
            if tid >= SpecialToken.endoftext { continue }
            guard let piece = idToToken[tid] else { continue }
            if piece.hasPrefix("<|") && piece.hasSuffix("|>") { continue }
            for ch in piece {
                if let b = Self.unicodeToByte[ch] {
                    bytes.append(b)
                } else {
                    bytes.append(contentsOf: String(ch).utf8)
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func preTokenize(_ text: String) -> [String] {
        guard let regex = preTokenRegex else {
            return [text]
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        return matches.map { ns.substring(with: $0.range) }
    }

    private func encodeByteLevel(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            if let ch = Self.byteToUnicode[b] {
                out.append(ch)
            }
        }
        return out
    }

    private func bpe(_ token: String) -> [String] {
        var word = token.map { String($0) }
        if word.count <= 1 { return word }

        while word.count > 1 {
            var bestRank = Int.max
            var bestIdx = -1
            for i in 0..<(word.count - 1) {
                let key = "\(word[i]) \(word[i + 1])"
                if let r = bpeMergeRanks[key], r < bestRank {
                    bestRank = r
                    bestIdx = i
                }
            }
            if bestIdx < 0 { break }

            let first = word[bestIdx]
            let second = word[bestIdx + 1]
            var merged: [String] = []
            merged.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i < word.count - 1 && word[i] == first && word[i + 1] == second {
                    merged.append(first + second)
                    i += 2
                } else {
                    merged.append(word[i])
                    i += 1
                }
            }
            word = merged
        }
        return word
    }

    private static let byteToUnicode: [UInt8: Character] = {
        var map: [UInt8: Character] = [:]
        let ranges: [ClosedRange<UInt8>] = [
            UInt8(ascii: "!")...UInt8(ascii: "~"),
            161...172,
            174...255
        ]
        var direct = Set<UInt8>()
        for range in ranges {
            for b in range {
                direct.insert(b)
                map[b] = Character(UnicodeScalar(b))
            }
        }
        var n = 0
        for b in UInt8.min...UInt8.max where !direct.contains(b) {
            if let scalar = UnicodeScalar(256 + n) {
                map[b] = Character(scalar)
            }
            n += 1
        }
        return map
    }()

    private static let unicodeToByte: [Character: UInt8] = {
        var rev: [Character: UInt8] = [:]
        for (b, ch) in byteToUnicode {
            rev[ch] = b
        }
        return rev
    }()
}
