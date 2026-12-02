import Foundation
import CoreML

/// Silero VAD v6 (16 kHz, MIT) tabanlı nedensel (causal) sinirsel ses etkinliği algılayıcı.
///
/// Her `512` örnek (`32 ms`) kare için önceki `64` örnek bağlamı (toplam `576` örnek)
/// ve kalıcı `[2, 1, 128]` LSTM durumunu kullanarak `[0, 1]` konuşma olasılığı üretir.
/// Model `cpuOnly` üzerinde ~0.05 ms/kare (~640× gerçek zamanlı) çalışır ve hem
/// Apple Silicon hem Intel Mac'lerde deterministik FP32 sonuç verir.
public final class NeuralSpeechVAD {
    public static let sampleRate = 16_000
    public static let frameSamples = 512
    public static let contextSamples = 64
    public static let inputSamples = contextSamples + frameSamples // 576
    public static let stateHiddenSize = 128

    private let model: MLModel
    private let audioInputArray: MLMultiArray
    private var vadState: MLMultiArray
    private var context: [Float]
    private var pendingSamples: [Float]
    private var pendingSamplesOffset: Int
    private var frameBuffer: [Float]

    public private(set) var latestProbability: Float?

    /// Paket içindeki derlenmiş `SileroVAD.mlmodelc` modelini yükler.
    /// Model bulunamazsa veya yüklenemezse `nil` döner (akustik SpeechGate'e güvenli geri dönüş).
    public static func loadBundled(mainBundle: Bundle = .main) -> NeuralSpeechVAD? {
        guard let url = VoiceTypeResources.url(
            forResource: "SileroVAD",
            withExtension: "mlmodelc",
            subdirectory: "MLModels",
            mainBundle: mainBundle
        ) else {
            print("[NeuralVAD] ℹ️ SileroVAD.mlmodelc pakette bulunamadı; akustik konuşma kapısı kullanılacak.")
            return nil
        }
        do {
            return try NeuralSpeechVAD(modelURL: url)
        } catch {
            print("[NeuralVAD] ⚠️ SileroVAD yüklenemedi; akustik konuşma kapısına dönülüyor: \(error.localizedDescription)")
            return nil
        }
    }

    public init(modelURL: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        self.model = try MLModel(contentsOf: modelURL, configuration: config)
        self.audioInputArray = try MLMultiArray(shape: [1, NSNumber(value: Self.inputSamples)], dataType: .float32)
        self.vadState = try MLMultiArray(shape: [2, 1, NSNumber(value: Self.stateHiddenSize)], dataType: .float32)
        self.context = [Float](repeating: 0, count: Self.contextSamples)
        self.pendingSamples = []
        self.pendingSamples.reserveCapacity(Self.frameSamples * 4)
        self.pendingSamplesOffset = 0
        self.frameBuffer = [Float](repeating: 0, count: Self.frameSamples)
        zeroStateArray(self.vadState)
    }

    /// Yeni kayıt oturumu için LSTM durumunu, bağlamı ve birikmiş kareleri sıfırlar.
    public func reset() {
        zeroStateArray(vadState)
        for i in 0..<Self.contextSamples {
            context[i] = 0
        }
        pendingSamples.removeAll(keepingCapacity: true)
        pendingSamplesOffset = 0
        latestProbability = nil
    }

    /// 16 kHz mono Int16 PCM verisini işler.
    ///
    /// Blok içinde bir veya daha fazla `512`-örnek (32 ms) kare tamamlandıysa
    /// bloktaki en yüksek konuşma olasılığını döner (kısa hecelerin kaçmaması için);
    /// henüz tam kare dolmadıysa son bilinen olasılığı döner.
    public func processPCM16(_ pcm16Data: Data) -> Float? {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return latestProbability }

        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let scale: Float = 1.0 / 32768.0
            // Let Array's geometric growth policy amortize repeated audio appends.
            for i in 0..<sampleCount {
                let raw = base.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                pendingSamples.append(Float(Int16(littleEndian: raw)) * scale)
            }
        }

        var maxProbInChunk: Float?
        while pendingSamples.count - pendingSamplesOffset >= Self.frameSamples {
            pendingSamples.withUnsafeBufferPointer { source in
                frameBuffer.withUnsafeMutableBufferPointer { destination in
                    destination.baseAddress!.update(
                        from: source.baseAddress!.advanced(by: pendingSamplesOffset),
                        count: Self.frameSamples
                    )
                }
            }

            if let probability = runFrame(frameBuffer) {
                latestProbability = probability
                maxProbInChunk = max(maxProbInChunk ?? 0, probability)
            }
            pendingSamplesOffset += Self.frameSamples
        }

        // Keep consumed samples as a logical prefix until compaction is worthwhile.
        // This avoids Array slicing and O(n) removeFirst on every 32 ms frame.
        if pendingSamplesOffset == pendingSamples.count {
            pendingSamples.removeAll(keepingCapacity: true)
            pendingSamplesOffset = 0
        } else if pendingSamplesOffset >= Self.frameSamples * 4,
                  pendingSamplesOffset * 2 >= pendingSamples.count {
            pendingSamples.removeSubrange(0..<pendingSamplesOffset)
            pendingSamplesOffset = 0
        }

        return maxProbInChunk ?? latestProbability
    }

    /// Tam `512` adet `[-1, 1]` Float32 örneği üzerinde tek bir Silero VAD çıkarımı çalıştırır.
    public func processFrame(_ samples512: [Float]) -> Float? {
        guard samples512.count == Self.frameSamples else { return nil }
        let prob = runFrame(samples512)
        if let prob {
            latestProbability = prob
        }
        return prob
    }

    private func runFrame(_ frame: [Float]) -> Float? {
        let ptr = audioInputArray.dataPointer.bindMemory(to: Float.self, capacity: Self.inputSamples)
        let stride = audioInputArray.strides[1].intValue
        if stride == 1 {
            for i in 0..<Self.contextSamples {
                ptr[i] = context[i]
            }
            for i in 0..<Self.frameSamples {
                ptr[Self.contextSamples + i] = frame[i]
            }
        } else {
            for i in 0..<Self.contextSamples {
                ptr[i * stride] = context[i]
            }
            for i in 0..<Self.frameSamples {
                ptr[(Self.contextSamples + i) * stride] = frame[i]
            }
        }

        // Sonraki kare için son 64 örneği bağlam olarak sakla.
        let tailOffset = Self.frameSamples - Self.contextSamples
        for i in 0..<Self.contextSamples {
            context[i] = frame[tailOffset + i]
        }

        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "audio": MLFeatureValue(multiArray: audioInputArray),
                "vad_state": MLFeatureValue(multiArray: vadState)
            ])
            let output = try model.prediction(from: provider)
            if let nextState = output.featureValue(for: "vad_state_out")?.multiArrayValue {
                vadState = nextState
            }
            guard let probArray = output.featureValue(for: "prob")?.multiArrayValue else {
                return nil
            }
            let prob = probArray.dataPointer.bindMemory(to: Float.self, capacity: 1)[0]
            guard prob.isFinite else { return nil }
            return min(1.0, max(0.0, prob))
        } catch {
            return nil
        }
    }

    private func zeroStateArray(_ array: MLMultiArray) {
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
}
