import Foundation
import CoreML
import Accelerate

/// Kullanılacak yerel CoreML sinirsel gürültü temizleyici modeli.
public enum NeuralDenoiserModel: String, CaseIterable, Codable, Sendable {
    /// Ceva-IP/DPDFNet baseline (`fast-dpdfnet` chunked T=4 + INT8 ağırlık optimizasyonlu):
    /// Kafe konuşmaları, trafik/korna, fan ve klavye gürültüsünde yüksek bastırma + ~98× gerçek zamanlı CPU.
    case dpdfnet = "dpdfnet"
    /// GTCRN (DNS3, MIT): 520 KB ultra hafif, 16 ms gecikmeli yedek/hafif model.
    case gtcrn = "gtcrn"

    public static func resolve(_ raw: String) -> NeuralDenoiserModel {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return NeuralDenoiserModel(rawValue: norm) ?? .dpdfnet
    }
}

/// Gerçek zamanlı akış tabanlı sinirsel gürültü temizleyici ortak arayüzü.
public protocol NeuralAudioDenoiser: AnyObject {
    var modelName: String { get }
    func reset()
    func processPCM16(_ pcm16Data: Data) -> Data
    func flushPCM16() -> Data
}

/// Ceva-IP/DPDFNet (`fast-dpdfnet` T=4 chunked CoreML optimizasyonu, Apache-2.0) tabanlı
/// gerçek zamanlı nedensel sinirsel gürültü temizleyici.
///
/// DSP zinciri (16 kHz):
/// - `320` örnek (`20 ms`) Vorbis pencereleme + `160` örnek (`10 ms`) atlama (50% örtüşme, tam COLA)
/// - Apple Accelerate `vDSP_DFT_zrop` (320 = 5 × 2^6, yerel karma-radix gerçek DFT)
/// - `fast-dpdfnet` çoklu-kare paketlemesi (`T = 4`, `40 ms` = `640` örnek/çağrı):
///   `T = 1` yerine `4×` daha az CoreML çağrısıyla ağırlıklar CPU önbelleğinde sıcak kalır.
/// - FP32 özellik çıkarımı (32 ERB bandı + 96 kompleks spektral bant, EMA α=0.98) +
///   FP32 aktivasyon / per-channel INT8 ağırlıklı CoreML çıkarımı (~2.4 MB, ~0.41 ms / 40 ms ≈ ~98× gerçek zamanlı).
/// - Toplam `5` hop (`800` örnek / `50 ms`) nedensel öngörü + OLA gecikmesi otomatik hizalanır ve
///   kayıt sonunda `flushPCM16()` ile eksiksiz boşaltılır (`output.count == input.count`).
public final class StreamingDPDFNetDenoiser: NeuralAudioDenoiser {
    public static let sampleRate = 16_000
    public static let fftSize = 320
    public static let hopSize = 160
    public static let freqBins = fftSize / 2 + 1 // 161
    public static let erbBins = 32
    public static let dfBins = 96
    public static let chunkFrames = 4 // 40 ms @ 16 kHz (AudioRecorder ilk akış paketiyle birebir eşleşir)
    public static let chunkSamples = chunkFrames * hopSize // 640
    public static let modelLookaheadHops = 5 // 1 STFT/OLA + 2 mask_spec_buf + 2 df_spec_buf = 800 örnek (50 ms)

    private static let erbBandWidths: [Int] = [
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 3, 3,
        3, 4, 4, 4, 5, 6, 7, 7, 8, 8, 10, 12, 12, 14, 16, 18
    ]
    private static let specScale: Float = 1.0 / 320.0
    private static let logToDb: Float = 10.0 / 2.3025851249694824
    private static let emaAlpha: Float = 0.9800000190734863
    private static let emaOneMinusAlpha: Float = 0.019999999552965164

    public var modelName: String { "DPDFNet" }

    private let model: MLModel?
    private let primingHopsToDrop: Int
    private let dftForward: vDSP_DFT_Setup
    private let dftInverse: vDSP_DFT_Setup
    private let window: [Float]

    // Önceden tahsis edilmiş CoreML giriş tensörleri
    private let erbFeatArray: MLMultiArray   // [1, 1, 4, 32]
    private let specFeatArray: MLMultiArray  // [1, 2, 4, 96]
    private let specRawArray: MLMultiArray   // [1, 4, 161, 2]

    // Kalıcı nedensel durum tensörleri
    private var erbC0Buf: MLMultiArray       // [1, 1, 2, 32]
    private var dfC0Buf: MLMultiArray        // [1, 2, 2, 96]
    private var hEnc: MLMultiArray           // [1, 1, 256]
    private var hErb: MLMultiArray           // [2, 1, 256]
    private var hDf: MLMultiArray            // [2, 1, 256]
    private var dfConvpBuf: MLMultiArray     // [1, 64, 4, 96]
    private var maskSpecBuf: MLMultiArray    // [1, 2, 161, 2]
    private var coefsBuf: MLMultiArray       // [1, 2, 96, 5, 2]
    private var dfSpecBuf: MLMultiArray      // [1, 4, 161, 2]

    // Host FP32 ERB & spektral normalizasyon EMA durumları
    private var erbState: [Float]
    private var specState: [Float]

    // Önceden tahsis edilmiş STFT/iSTFT ve OLA çalışma tamponları (blok başına sıfır tahsis)
    private var stftTail: [Float]
    private var olaTail: [Float]
    private var pendingSamples: [Float]
    private var windowedFrame: [Float]
    private var dftInReal: [Float]
    private var dftInImag: [Float]
    private var dftOutReal: [Float]
    private var dftOutImag: [Float]
    private var powerBins: [Float]
    private var synthFrame: [Float]
    private var chunkOutput: [Float]
    private var paddedChunk: [Float]
    private let zeroChunk: [Float]
    private var pcmInputFloatScratch: [Float] = []

    private var droppedPrimingHops = 0
    private var totalInputSamples = 0
    private var totalEmittedSamples = 0

    /// Paket içindeki derlenmiş `DPDFNetDenoiser.mlmodelc` modelini yükler.
    public static func loadBundled(mainBundle: Bundle = .main) -> StreamingDPDFNetDenoiser? {
        guard let url = VoiceTypeResources.url(
            forResource: "DPDFNetDenoiser",
            withExtension: "mlmodelc",
            subdirectory: "MLModels",
            mainBundle: mainBundle
        ) else {
            print("[NeuralDenoiser] ℹ️ DPDFNetDenoiser.mlmodelc pakette bulunamadı.")
            return nil
        }
        do {
            return try StreamingDPDFNetDenoiser(modelURL: url)
        } catch {
            print("[NeuralDenoiser] ⚠️ DPDFNetDenoiser yüklenemedi: \(error.localizedDescription)")
            return nil
        }
    }

    public convenience init(modelURL: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let loaded = try MLModel(contentsOf: modelURL, configuration: config)
        try self.init(model: loaded)
    }

    /// Testlerde Vorbis STFT/iSTFT COLA özdeşlik doğrulaması için modelsiz (pass-through) kurucu.
    internal static func makeSTFTIdentityPassThrough() throws -> StreamingDPDFNetDenoiser {
        try StreamingDPDFNetDenoiser(model: nil)
    }

    private init(model: MLModel?) throws {
        guard let fwd = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(Self.fftSize), .FORWARD),
              let inv = vDSP_DFT_zrop_CreateSetup(fwd, vDSP_Length(Self.fftSize), .INVERSE) else {
            throw NSError(domain: "StreamingDPDFNetDenoiser", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "vDSP 320-nokta DFT kurulumu oluşturulamadı."
            ])
        }
        self.model = model
        self.primingHopsToDrop = (model == nil) ? 1 : Self.modelLookaheadHops
        self.dftForward = fwd
        self.dftInverse = inv

        // Vorbis analiz/sentez penceresi (Ceva-IP/DPDFNet & fast-dpdfnet ile birebir)
        var win = [Float](repeating: 0, count: Self.fftSize)
        for n in 0..<Self.fftSize {
            let s = sin(Double.pi * (Double(n) + 0.5) / Double(Self.fftSize))
            win[n] = Float(sin(0.5 * Double.pi * s * s))
        }
        self.window = win

        let tNum = NSNumber(value: Self.chunkFrames)
        self.erbFeatArray = try MLMultiArray(shape: [1, 1, tNum, NSNumber(value: Self.erbBins)], dataType: .float32)
        self.specFeatArray = try MLMultiArray(shape: [1, 2, tNum, NSNumber(value: Self.dfBins)], dataType: .float32)
        self.specRawArray = try MLMultiArray(shape: [1, tNum, NSNumber(value: Self.freqBins), 2], dataType: .float32)

        self.erbC0Buf = try MLMultiArray(shape: [1, 1, 2, NSNumber(value: Self.erbBins)], dataType: .float32)
        self.dfC0Buf = try MLMultiArray(shape: [1, 2, 2, NSNumber(value: Self.dfBins)], dataType: .float32)
        self.hEnc = try MLMultiArray(shape: [1, 1, 256], dataType: .float32)
        self.hErb = try MLMultiArray(shape: [2, 1, 256], dataType: .float32)
        self.hDf = try MLMultiArray(shape: [2, 1, 256], dataType: .float32)
        self.dfConvpBuf = try MLMultiArray(shape: [1, 64, 4, NSNumber(value: Self.dfBins)], dataType: .float32)
        self.maskSpecBuf = try MLMultiArray(shape: [1, 2, NSNumber(value: Self.freqBins), 2], dataType: .float32)
        self.coefsBuf = try MLMultiArray(shape: [1, 2, NSNumber(value: Self.dfBins), 5, 2], dataType: .float32)
        self.dfSpecBuf = try MLMultiArray(shape: [1, 4, NSNumber(value: Self.freqBins), 2], dataType: .float32)

        self.erbState = [Float](repeating: 0, count: Self.erbBins)
        self.specState = [Float](repeating: 0, count: Self.dfBins)

        self.stftTail = [Float](repeating: 0, count: Self.hopSize)
        self.olaTail = [Float](repeating: 0, count: Self.hopSize)
        self.pendingSamples = []
        self.pendingSamples.reserveCapacity(Self.chunkSamples * 4)
        self.windowedFrame = [Float](repeating: 0, count: Self.fftSize)
        self.dftInReal = [Float](repeating: 0, count: Self.hopSize)
        self.dftInImag = [Float](repeating: 0, count: Self.hopSize)
        self.dftOutReal = [Float](repeating: 0, count: Self.hopSize)
        self.dftOutImag = [Float](repeating: 0, count: Self.hopSize)
        self.powerBins = [Float](repeating: 0, count: Self.freqBins)
        self.synthFrame = [Float](repeating: 0, count: Self.fftSize)
        self.chunkOutput = [Float](repeating: 0, count: Self.chunkSamples)
        self.paddedChunk = [Float](repeating: 0, count: Self.chunkSamples)
        self.zeroChunk = [Float](repeating: 0, count: Self.chunkSamples)

        reset()
    }

    deinit {
        vDSP_DFT_DestroySetup(dftForward)
        vDSP_DFT_DestroySetup(dftInverse)
    }

    /// Yeni kayıt oturumu için tüm nedensel önbellekleri, EMA durumlarını ve OLA tamponlarını sıfırlar.
    public func reset() {
        zeroArray(erbC0Buf)
        zeroArray(dfC0Buf)
        zeroArray(hEnc)
        zeroArray(hErb)
        zeroArray(hDf)
        zeroArray(dfConvpBuf)
        zeroArray(maskSpecBuf)
        zeroArray(coefsBuf)
        zeroArray(dfSpecBuf)

        // Ceva-IP/DPDFNet başlangıç normalizasyon durumları:
        // erb_norm_init = linspace(-60, -90, 32), spec_norm_init = linspace(1e-3, 1e-4, 96)
        for b in 0..<Self.erbBins {
            erbState[b] = -60.0 - 30.0 * Float(b) / Float(Self.erbBins - 1)
        }
        for k in 0..<Self.dfBins {
            specState[k] = 0.001 - 0.0009 * Float(k) / Float(Self.dfBins - 1)
        }

        for i in 0..<Self.hopSize {
            stftTail[i] = 0
            olaTail[i] = 0
        }
        pendingSamples.removeAll(keepingCapacity: true)
        droppedPrimingHops = 0
        totalInputSamples = 0
        totalEmittedSamples = 0
    }

    /// 16 kHz mono Int16 PCM bloğunu gerçek zamanlı olarak temizler.
    public func processPCM16(_ pcm16Data: Data) -> Data {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return Data() }

        if pcmInputFloatScratch.count != sampleCount {
            pcmInputFloatScratch = [Float](repeating: 0, count: sampleCount)
        }
        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let src = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            pcmInputFloatScratch.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                vDSP_vflt16(src, 1, dstBase, 1, vDSP_Length(sampleCount))
                var scale: Float = 1.0 / 32768.0
                vDSP_vsmul(dstBase, 1, &scale, dstBase, 1, vDSP_Length(sampleCount))
            }
        }

        let cleaned = processFloatSamples(pcmInputFloatScratch)
        return Self.encodePCM16(cleaned)
    }

    /// Kayıt sonunda kalan kısmi bloğu ve 50 ms nedensel öngörü + OLA kuyruğunu eksiksiz boşaltır.
    public func flushPCM16() -> Data {
        let cleaned = flushFloatSamples()
        return Self.encodePCM16(cleaned)
    }

    /// Float32 `[-1, 1]` örneklerini `T = 4` (40 ms) bloklar halinde nedensel olarak işler.
    public func processFloatSamples(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        totalInputSamples += samples.count
        pendingSamples.append(contentsOf: samples)

        var output = [Float]()
        let chunksReady = pendingSamples.count / Self.chunkSamples
        if chunksReady > 0 {
            output.reserveCapacity(chunksReady * Self.chunkSamples)
        }

        var offset = 0
        while pendingSamples.count - offset >= Self.chunkSamples {
            processChunk(pendingSamples, offset: offset)
            appendAlignedChunkOutput(to: &output)
            offset += Self.chunkSamples
        }

        if offset > 0 {
            if offset == pendingSamples.count {
                pendingSamples.removeAll(keepingCapacity: true)
            } else {
                pendingSamples.removeFirst(offset)
            }
        }

        totalEmittedSamples += output.count
        return output
    }

    /// Kalan Float32 örnekleri ve 50 ms öngörü/OLA kuyruğunu tam girdi uzunluğuna hizalayarak boşaltır.
    public func flushFloatSamples() -> [Float] {
        let remainingNeeded = totalInputSamples - totalEmittedSamples
        guard remainingNeeded > 0 else {
            reset()
            return []
        }

        var output = [Float]()
        output.reserveCapacity(remainingNeeded + Self.chunkSamples)

        if !pendingSamples.isEmpty {
            let count = min(Self.chunkSamples, pendingSamples.count)
            for i in 0..<count {
                paddedChunk[i] = pendingSamples[i]
            }
            for i in count..<Self.chunkSamples {
                paddedChunk[i] = 0
            }
            pendingSamples.removeAll(keepingCapacity: true)
            processChunk(paddedChunk, offset: 0)
            appendAlignedChunkOutput(to: &output)
        }

        while output.count < remainingNeeded {
            processChunk(zeroChunk, offset: 0)
            appendAlignedChunkOutput(to: &output)
        }

        if output.count > remainingNeeded {
            output.removeSubrange(remainingNeeded..<output.count)
        }
        totalEmittedSamples += output.count
        return output
    }

    // MARK: - 4-Frame Chunked STFT -> ERB/Spec Norm -> CoreML DPDFNet -> iSTFT + Vorbis OLA

    private func appendAlignedChunkOutput(to output: inout [Float]) {
        if droppedPrimingHops >= primingHopsToDrop {
            output.append(contentsOf: chunkOutput)
            return
        }
        let hopsRemainingToDrop = primingHopsToDrop - droppedPrimingHops
        if hopsRemainingToDrop >= Self.chunkFrames {
            droppedPrimingHops += Self.chunkFrames
            return
        }
        let startSample = hopsRemainingToDrop * Self.hopSize
        droppedPrimingHops = primingHopsToDrop
        output.append(contentsOf: chunkOutput[startSample..<Self.chunkSamples])
    }

    /// `source[offset ..< offset + 640]` (4 × 10 ms hop) üzerinde tam DPDFNet bloğunu çalıştırır
    /// ve 640 temizlenmiş örneği `chunkOutput` tamponuna yazar.
    private func processChunk(_ source: [Float], offset: Int) {
        let erbFeatPtr = erbFeatArray.dataPointer.bindMemory(to: Float.self, capacity: erbFeatArray.count)
        let erbTStride = erbFeatArray.strides[2].intValue
        let erbBStride = erbFeatArray.strides[3].intValue

        let specFeatPtr = specFeatArray.dataPointer.bindMemory(to: Float.self, capacity: specFeatArray.count)
        let sfCStride = specFeatArray.strides[1].intValue
        let sfTStride = specFeatArray.strides[2].intValue
        let sfKStride = specFeatArray.strides[3].intValue

        let specRawPtr = specRawArray.dataPointer.bindMemory(to: Float.self, capacity: specRawArray.count)
        let srTStride = specRawArray.strides[1].intValue
        let srKStride = specRawArray.strides[2].intValue
        let srRIStride = specRawArray.strides[3].intValue

        // 1. 4 kare için analiz STFT (Vorbis pencere + vDSP 320-nokta gerçek DFT) + FP32 ERB/Spec normalizasyonu
        for t in 0..<Self.chunkFrames {
            let hopOffset = offset + t * Self.hopSize
            for i in 0..<Self.hopSize {
                windowedFrame[i] = stftTail[i] * window[i]
                let s = source[hopOffset + i]
                windowedFrame[Self.hopSize + i] = s * window[Self.hopSize + i]
                stftTail[i] = s
            }

            // Çift/tek ayırma (vDSP_DFT_zrop giriş formatı)
            for i in 0..<Self.hopSize {
                dftInReal[i] = windowedFrame[2 * i]
                dftInImag[i] = windowedFrame[2 * i + 1]
            }

            // İleri 320-nokta gerçek DFT (çıktı matematiksel rfft'nin 2 katıdır)
            vDSP_DFT_Execute(dftForward, dftInReal, dftInImag, &dftOutReal, &dftOutImag)

            let srFrameBase = t * srTStride

            // DC (k = 0)
            let dcRe = dftOutReal[0] * 0.5
            specRawPtr[srFrameBase] = dcRe
            specRawPtr[srFrameBase + srRIStride] = 0.0
            let dcSc = dcRe * Self.specScale
            powerBins[0] = dcSc * dcSc

            // Ara frekanslar (k = 1...159)
            for k in 1..<Self.hopSize {
                let re = dftOutReal[k] * 0.5
                let im = dftOutImag[k] * 0.5
                let idx = srFrameBase + k * srKStride
                specRawPtr[idx] = re
                specRawPtr[idx + srRIStride] = im
                let reSc = re * Self.specScale
                let imSc = im * Self.specScale
                powerBins[k] = reSc * reSc + imSc * imSc
            }

            // Nyquist (k = 160, dftOutImag[0] içinde paketli)
            let nyqRe = dftOutImag[0] * 0.5
            let nyqIdx = srFrameBase + Self.hopSize * srKStride
            specRawPtr[nyqIdx] = nyqRe
            specRawPtr[nyqIdx + srRIStride] = 0.0
            let nyqSc = nyqRe * Self.specScale
            powerBins[Self.hopSize] = nyqSc * nyqSc

            if model != nil {
                // 32 ERB bandı (ardışık kutu ortalaması) + log10 dB + nedensel EMA normalizasyon
                let erbFrameBase = t * erbTStride
                var binCursor = 0
                for b in 0..<Self.erbBins {
                    let width = Self.erbBandWidths[b]
                    var sum: Float = 0.0
                    for j in 0..<width {
                        sum += powerBins[binCursor + j]
                    }
                    binCursor += width
                    let meanPwr = sum / Float(width)
                    let erbRaw = logf(meanPwr + 1e-10) * Self.logToDb
                    let nextErbState = erbState[b] * Self.emaAlpha + erbRaw * Self.emaOneMinusAlpha
                    erbState[b] = nextErbState
                    erbFeatPtr[erbFrameBase + b * erbBStride] = (erbRaw - nextErbState) * 0.025
                }

                // İlk 96 frekans kutusu (0..4.8 kHz) için kompleks birim-genlik normalizasyonu
                let sfFrameBase0 = t * sfTStride
                let sfFrameBase1 = sfCStride + sfFrameBase0
                for k in 0..<Self.dfBins {
                    let mag = sqrtf(powerBins[k])
                    let nextSpecState = specState[k] * Self.emaAlpha + mag * Self.emaOneMinusAlpha
                    specState[k] = nextSpecState
                    let invSqrt = 1.0 / sqrtf(nextSpecState + 1e-12)
                    let srIdx = srFrameBase + k * srKStride
                    let reSc = specRawPtr[srIdx] * Self.specScale
                    let imSc = specRawPtr[srIdx + srRIStride] * Self.specScale
                    specFeatPtr[sfFrameBase0 + k * sfKStride] = reSc * invSqrt
                    specFeatPtr[sfFrameBase1 + k * sfKStride] = imSc * invSqrt
                }
            }
        }

        // 2. CoreML DPDFNet çıkarımı + 3. iSTFT sentezi aynı `autoreleasepool` içinde yapılır.
        // Çıktı durum tensörleri ön-ayrılmış CPU tamponlarına kopyalanır ve `spec_e` havuz dışına
        // taşınmaz; böylece CoreML E5RT geçici IOSurface çıktıları uzun kayıtlarda birikmeden
        // her karede anında geri kazanılır.
        autoreleasepool {
            var enhancedSpec: MLMultiArray = specRawArray
            if let model {
                do {
                    let provider = try MLDictionaryFeatureProvider(dictionary: [
                        "erb_feat": MLFeatureValue(multiArray: erbFeatArray),
                        "spec_feat": MLFeatureValue(multiArray: specFeatArray),
                        "spec_raw": MLFeatureValue(multiArray: specRawArray),
                        "erb_c0_buf": MLFeatureValue(multiArray: erbC0Buf),
                        "df_c0_buf": MLFeatureValue(multiArray: dfC0Buf),
                        "h_enc": MLFeatureValue(multiArray: hEnc),
                        "h_erb": MLFeatureValue(multiArray: hErb),
                        "h_df": MLFeatureValue(multiArray: hDf),
                        "df_convp_buf": MLFeatureValue(multiArray: dfConvpBuf),
                        "mask_spec_buf": MLFeatureValue(multiArray: maskSpecBuf),
                        "coefs_buf": MLFeatureValue(multiArray: coefsBuf),
                        "df_spec_buf": MLFeatureValue(multiArray: dfSpecBuf)
                    ])
                    let output = try model.prediction(from: provider)
                    if let specE = output.featureValue(for: "spec_e")?.multiArrayValue,
                       let nextErbC0 = output.featureValue(for: "erb_c0_buf_out")?.multiArrayValue,
                       let nextDfC0 = output.featureValue(for: "df_c0_buf_out")?.multiArrayValue,
                       let nextHEnc = output.featureValue(for: "h_enc_out")?.multiArrayValue,
                       let nextHErb = output.featureValue(for: "h_erb_out")?.multiArrayValue,
                       let nextHDf = output.featureValue(for: "h_df_out")?.multiArrayValue,
                       let nextDfConvp = output.featureValue(for: "df_convp_buf_out")?.multiArrayValue,
                       let nextMaskSpec = output.featureValue(for: "mask_spec_buf_out")?.multiArrayValue,
                       let nextCoefs = output.featureValue(for: "coefs_buf_out")?.multiArrayValue,
                       let nextDfSpec = output.featureValue(for: "df_spec_buf_out")?.multiArrayValue {
                        Self.copyMultiArray(from: nextErbC0, to: erbC0Buf)
                        Self.copyMultiArray(from: nextDfC0, to: dfC0Buf)
                        Self.copyMultiArray(from: nextHEnc, to: hEnc)
                        Self.copyMultiArray(from: nextHErb, to: hErb)
                        Self.copyMultiArray(from: nextHDf, to: hDf)
                        Self.copyMultiArray(from: nextDfConvp, to: dfConvpBuf)
                        Self.copyMultiArray(from: nextMaskSpec, to: maskSpecBuf)
                        Self.copyMultiArray(from: nextCoefs, to: coefsBuf)
                        Self.copyMultiArray(from: nextDfSpec, to: dfSpecBuf)
                        enhancedSpec = specE
                    }
                } catch {
                    // Çıkarım hatasında temiz pass-through (ses asla kesilmez)
                }
            }

            // 3. 4 kare için ters 320-nokta gerçek DFT + Vorbis sentez penceresi + COLA OLA
            let enhPtr = enhancedSpec.dataPointer.bindMemory(to: Float.self, capacity: enhancedSpec.count)
            let enhTStride = enhancedSpec.strides[1].intValue
            let enhKStride = enhancedSpec.strides[2].intValue
            let enhRIStride = enhancedSpec.strides[3].intValue
            let invScale: Float = 1.0 / Float(Self.fftSize)

            for t in 0..<Self.chunkFrames {
                let frameBase = t * enhTStride
                let dc = enhPtr[frameBase]
                let nyq = enhPtr[frameBase + Self.hopSize * enhKStride]
                dftOutReal[0] = dc.isFinite ? dc : 0.0
                dftOutImag[0] = nyq.isFinite ? nyq : 0.0
                for k in 1..<Self.hopSize {
                    let idx = frameBase + k * enhKStride
                    let re = enhPtr[idx]
                    let im = enhPtr[idx + enhRIStride]
                    dftOutReal[k] = re.isFinite ? re : 0.0
                    dftOutImag[k] = im.isFinite ? im : 0.0
                }

                vDSP_DFT_Execute(dftInverse, dftOutReal, dftOutImag, &dftInReal, &dftInImag)

                for i in 0..<Self.hopSize {
                    synthFrame[2 * i] = dftInReal[i] * invScale * window[2 * i]
                    synthFrame[2 * i + 1] = dftInImag[i] * invScale * window[2 * i + 1]
                }

                let outBase = t * Self.hopSize
                for i in 0..<Self.hopSize {
                    chunkOutput[outBase + i] = olaTail[i] + synthFrame[i]
                    olaTail[i] = synthFrame[Self.hopSize + i]
                }
            }
        }
    }

    /// CoreML çıktı tensörünü ön-ayrılmış CPU tamponuna kopyalar (E5RT IOSurface sızıntısını önler).
    private static func copyMultiArray(from src: MLMultiArray, to dst: MLMultiArray) {
        let count = min(src.count, dst.count)
        guard count > 0 else { return }
        if src.dataType == .float32, dst.dataType == .float32,
           src.strides == dst.strides,
           Self.isContiguous(src), Self.isContiguous(dst) {
            memcpy(dst.dataPointer, src.dataPointer, count * MemoryLayout<Float>.size)
            return
        }
        // Strided veya farklı yerleşimli IOSurface çıktısı için şekil-duyarlı kopya
        let dims = src.shape.map(\.intValue)
        let srcStrides = src.strides.map(\.intValue)
        let dstStrides = dst.strides.map(\.intValue)
        let srcPtr = src.dataPointer.bindMemory(to: Float.self, capacity: src.count)
        let dstPtr = dst.dataPointer.bindMemory(to: Float.self, capacity: dst.count)
        if dims.count == 3 {
            for i0 in 0..<dims[0] {
                for i1 in 0..<dims[1] {
                    let sBase = i0 * srcStrides[0] + i1 * srcStrides[1]
                    let dBase = i0 * dstStrides[0] + i1 * dstStrides[1]
                    let s2 = srcStrides[2], d2 = dstStrides[2]
                    for i2 in 0..<dims[2] {
                        dstPtr[dBase + i2 * d2] = srcPtr[sBase + i2 * s2]
                    }
                }
            }
        } else if dims.count == 4 {
            for i0 in 0..<dims[0] {
                for i1 in 0..<dims[1] {
                    for i2 in 0..<dims[2] {
                        let sBase = i0 * srcStrides[0] + i1 * srcStrides[1] + i2 * srcStrides[2]
                        let dBase = i0 * dstStrides[0] + i1 * dstStrides[1] + i2 * dstStrides[2]
                        let s3 = srcStrides[3], d3 = dstStrides[3]
                        for i3 in 0..<dims[3] {
                            dstPtr[dBase + i3 * d3] = srcPtr[sBase + i3 * s3]
                        }
                    }
                }
            }
        } else {
            for i in 0..<count {
                dst[i] = src[i]
            }
        }
    }

    private static func isContiguous(_ array: MLMultiArray) -> Bool {
        var expected = 1
        for i in stride(from: array.shape.count - 1, through: 0, by: -1) {
            if array.strides[i].intValue != expected { return false }
            expected *= array.shape[i].intValue
        }
        return true
    }

    private func zeroArray(_ array: MLMultiArray) {
        let total = array.count
        if array.dataType == .float32 {
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: total)
            memset(ptr, 0, total * MemoryLayout<Float>.size)
        } else {
            for i in 0..<total {
                array[i] = 0
            }
        }
    }

    private static func encodePCM16(_ samples: [Float]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var data = Data(count: samples.count * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { rawOut in
            guard let dst = rawOut.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<samples.count {
                let s = samples[i].isFinite ? samples[i] : 0.0
                let scaled = (s * 32768.0).rounded()
                let clamped = max(-32768.0, min(32767.0, scaled))
                dst[i] = Int16(clamped).littleEndian
            }
        }
        return data
    }
}
