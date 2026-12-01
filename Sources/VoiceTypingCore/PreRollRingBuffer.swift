import Foundation

/// 16 kHz mono Int16 ses için sabit kapasiteli, tahsissiz (allocation-free) dairesel
/// ön-tampon (pre-roll ring buffer).
///
/// Sıcak bekleme (hot-linger) sırasında son `250 ms` sesi bellek tahsisi yapmadan
/// tutar. Kullanıcı kısayola bastığında bu tampon çekilip kayıt başına eklenir;
/// böylece ilk hecenin yutulması önlenir ve nedensel (causal) ML önbellekleri
/// gerçek oda gürültüsü üzerinde anında ısınır.
public struct PreRollRingBuffer {
    public static let defaultSampleRate = 16_000
    public static let defaultDurationSeconds: TimeInterval = 0.25

    public let capacitySamples: Int
    public let sampleRate: Int

    private var storage: [Int16]
    private var writeIndex: Int = 0
    private var count: Int = 0

    public init(
        durationSeconds: TimeInterval = PreRollRingBuffer.defaultDurationSeconds,
        sampleRate: Int = PreRollRingBuffer.defaultSampleRate
    ) {
        let safeRate = max(1, sampleRate)
        let safeDuration = max(0.0, durationSeconds)
        let samples = max(1, Int((Double(safeRate) * safeDuration).rounded()))
        self.sampleRate = safeRate
        self.capacitySamples = samples
        self.storage = [Int16](repeating: 0, count: samples)
    }

    public var sampleCount: Int {
        count
    }

    public var isEmpty: Bool {
        count == 0
    }

    public var durationSeconds: TimeInterval {
        Double(count) / Double(sampleRate)
    }

    /// Yeni 16-bit little-endian PCM örneklerini dairesel tampona yazar.
    /// Gelen veri kapasiteden büyükse yalnızca en güncel `capacitySamples` örnek tutulur.
    public mutating func append(pcm16Data: Data) {
        let totalSamples = pcm16Data.count / MemoryLayout<Int16>.size
        guard totalSamples > 0 else { return }

        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let startSample: Int
            let samplesToWrite: Int
            if totalSamples >= capacitySamples {
                startSample = totalSamples - capacitySamples
                samplesToWrite = capacitySamples
                writeIndex = 0
                count = 0
            } else {
                startSample = 0
                samplesToWrite = totalSamples
            }

            for i in 0..<samplesToWrite {
                let byteOffset = (startSample + i) * MemoryLayout<Int16>.size
                let raw = base.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                storage[writeIndex] = Int16(littleEndian: raw)
                writeIndex += 1
                if writeIndex == capacitySamples {
                    writeIndex = 0
                }
            }
            count = min(capacitySamples, count + samplesToWrite)
        }
    }

    /// Tamponda biriken örnekleri kronolojik sırayla 16-bit LE PCM olarak döner ve sıfırlar.
    public mutating func drainPCM16Data() -> Data {
        guard count > 0 else { return Data() }
        let ordered = snapshotSamples()
        reset()

        var data = Data(count: ordered.count * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { outRaw in
            guard let dst = outRaw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<ordered.count {
                dst[i] = ordered[i].littleEndian
            }
        }
        return data
    }

    /// Test ve tanılama için mevcut örnekleri sıfırlamadan kronolojik sırayla döner.
    public func snapshotSamples() -> [Int16] {
        guard count > 0 else { return [] }
        var result = [Int16]()
        result.reserveCapacity(count)

        let readStart = (writeIndex - count + capacitySamples) % capacitySamples
        let firstPart = min(count, capacitySamples - readStart)
        result.append(contentsOf: storage[readStart..<(readStart + firstPart)])
        let secondPart = count - firstPart
        if secondPart > 0 {
            result.append(contentsOf: storage[0..<secondPart])
        }
        return result
    }

    public mutating func reset() {
        writeIndex = 0
        count = 0
    }
}
