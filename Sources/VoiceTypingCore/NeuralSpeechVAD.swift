import Foundation
import Accelerate
import Darwin

public enum NeuralSpeechVADError: Error, LocalizedError {
    case fileOpenFailed(String)
    case invalidHeader(String)
    case checksumMismatch(expected: UInt64, actual: UInt64)
    case mmapFailed(Int32)
    case fftSetupFailed

    public var errorDescription: String? {
        switch self {
        case .fileOpenFailed(let path):
            return "SileroVAD ağırlık dosyası açılamadı: \(path)"
        case .invalidHeader(let reason):
            return "Geçersiz SileroVAD ağırlık dosyası: \(reason)"
        case .checksumMismatch(let expected, let actual):
            return String(format: "SileroVAD ağırlık bütünlüğü doğrulanamadı (beklenen 0x%016llx, gerçek 0x%016llx).", expected, actual)
        case .mmapFailed(let err):
            return "SileroVAD bellek eşleme (mmap) başarısız (errno=\(err))."
        case .fftSetupFailed:
            return "SileroVAD vDSP FFT kurulumu başlatılamadı."
        }
    }
}

/// Salt okunur, sayfa-eşlemeli (`mmap`) Silero VAD v6.3 ağırlık deposu.
///
/// Tüm `NeuralSpeechVAD` örnekleri tarafından paylaşılan değişmez FP32 ağırlıkları tutar;
/// bu sayede sıcak yolda ağırlıklar için ek kirli bellek (dirty RAM) ayrılmaz.
private final class SileroVADWeights {
    static let magic: UInt32 = 0x4441_5653 // "SVAD" little-endian
    static let formatVersion: UInt32 = 1
    static let headerBytes = 32
    static let expectedFloatCount = 222_593
    static let expectedFileBytes = headerBytes + expectedFloatCount * MemoryLayout<Float>.size

    // Paket içindeki sabit float ofsetleri (her matris 256 bayt hizalı)
    static let offB1      = 0                          // 128
    static let offW1K0T   = offB1 + 128                // 129 * 128 = 16_512
    static let offW1K1T   = offW1K0T + 16_512          // 129 * 128 = 16_512
    static let offW1K2T   = offW1K1T + 16_512          // 129 * 128 = 16_512
    static let offB2      = offW1K2T + 16_512          // 64
    static let offW2      = offB2 + 64                 // 64 * 384 = 24_576
    static let offB3      = offW2 + 24_576             // 64
    static let offW3      = offB3 + 64                 // 64 * 128 = 8_192
    static let offB4      = offW3 + 8_192              // 128
    static let offW4      = offB4 + 128                // 128 * 64 = 8_192
    static let offBLstm   = offW4 + 8_192              // 512 ([i, f, o, g])
    static let offWLstm   = offBLstm + 512             // 512 * 256 = 131_072
    static let offWDec    = offWLstm + 131_072         // 128
    static let offBDec    = offWDec + 128              // 1

    private static let cacheLock = NSLock()
    private static var cache: [URL: SileroVADWeights] = [:]

    /// POSIX `mmap(PROT_READ, MAP_PRIVATE)` ile sahip olunan 16 KB sayfa-hizalı salt okunur bölge.
    private let mappedRegion: UnsafeMutableRawPointer
    private let mappedLength: Int
    let basePointer: UnsafePointer<Float>
    let decBias: Float

    static func loadShared(from url: URL) throws -> SileroVADWeights {
        let key = url.standardizedFileURL
        cacheLock.lock()
        if let existing = cache[key] {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let loaded = try SileroVADWeights(url: key)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let raced = cache[key] {
            return raced
        }
        cache[key] = loaded
        return loaded
    }

    init(url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw NeuralSpeechVADError.fileOpenFailed(url.path)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw NeuralSpeechVADError.fileOpenFailed(url.path)
        }
        let fileSize = Int(st.st_size)
        guard fileSize == Self.expectedFileBytes else {
            throw NeuralSpeechVADError.invalidHeader("boyut \(fileSize) != \(Self.expectedFileBytes)")
        }

        let mapped = mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, fd, 0)
        guard let mapped, mapped != MAP_FAILED else {
            throw NeuralSpeechVADError.mmapFailed(errno)
        }

        // Hata fırlatılırsa eşlenen sayfayı derhal serbest bırak.
        var committed = false
        defer {
            if !committed {
                munmap(mapped, fileSize)
            }
        }

        let raw = UnsafeRawBufferPointer(start: mapped, count: fileSize)
        let magic = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        let version = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        let floatCount = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let expectedChecksum = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))

        guard magic == Self.magic else {
            throw NeuralSpeechVADError.invalidHeader("sihirli başlık uyuşmuyor")
        }
        guard version == Self.formatVersion else {
            throw NeuralSpeechVADError.invalidHeader("desteklenmeyen sürüm \(version)")
        }
        guard Int(floatCount) == Self.expectedFloatCount else {
            throw NeuralSpeechVADError.invalidHeader("ağırlık sayısı \(floatCount) != \(Self.expectedFloatCount)")
        }

        let payloadBytes = mapped.advanced(by: Self.headerBytes).assumingMemoryBound(to: UInt8.self)
        let byteCount = Self.expectedFloatCount * MemoryLayout<Float>.size
        var actualChecksum: UInt64 = 0xCBF2_9CE4_8422_2325
        for i in 0..<byteCount {
            actualChecksum ^= UInt64(payloadBytes[i])
            actualChecksum &*= 0x0000_0100_0000_01B3
        }
        guard actualChecksum == expectedChecksum else {
            throw NeuralSpeechVADError.checksumMismatch(expected: expectedChecksum, actual: actualChecksum)
        }

        // mmap sayfa-hizalı (4 KB / 16 KB) döner; 32 bayt başlık sonrası payload daima 32-bayt hizalıdır.
        let floatPtr = UnsafeRawPointer(mapped.advanced(by: Self.headerBytes)).assumingMemoryBound(to: Float.self)
        self.mappedRegion = mapped
        self.mappedLength = fileSize
        self.basePointer = floatPtr
        self.decBias = floatPtr[Self.offBDec]
        committed = true
    }

    deinit {
        munmap(mappedRegion, mappedLength)
    }
}

/// Silero VAD v6.3 (16 kHz, MIT) tabanlı saf Swift + Apple Accelerate sinirsel ses etkinliği algılayıcı.
///
/// Her `512` örnek (`32 ms`) kare için önceki `64` örnek bağlamı (toplam `576` örnek)
/// ve kalıcı `128` boyutlu LSTM `(h, c)` durumunu (`1.280 B` akış durumu) kullanarak
/// `[0, 1]` konuşma olasılığı üretir.
///
/// CoreML bağımlılığı olmadan çalışır:
/// - Sabit `258×256` STFT tablosu yerine `vDSP_fft_zrip` 256-nokta gerçek FFT kullanır (%21,3 ağırlık tasarrufu).
/// - `conv3`/`conv4` sıfır-dolguya çarpan ölü ağırlıklar paketten çıkarılmıştır (%6,6 ağırlık tasarrufu).
/// - Konvolüsyon ve LSTM matris çarpımları Apple AMX (`cblas_sgemm`/`cblas_sgemv`),
///   aktivasyonlar `vForce` (`vvexpf`/`vvtanhf`) ile kare başına `0 B` heap tahsisiyle çalışır.
public final class NeuralSpeechVAD {
    public static let sampleRate = 16_000
    public static let frameSamples = 512
    public static let contextSamples = 64
    public static let inputSamples = contextSamples + frameSamples // 576
    public static let stateHiddenSize = 128
    public static let liveWeightFloatCount = SileroVADWeights.expectedFloatCount

    private static let fftSize = 256
    private static let fftHalf = 128
    private static let fftBins = 129
    private static let fftLog2N: vDSP_Length = 8 // 2^8 = 256
    private static let paddedSamples = inputSamples + contextSamples // 640

    private let weights: SileroVADWeights
    private let fftSetup: FFTSetup
    private let hannWindow: [Float]

    // Akış durumu (1.280 bayt): context[64], h[128], c[128]
    private var context: [Float]
    private var lstmH: [Float]
    private var lstmC: [Float]

    // Ön-ayrılmış sıcak-yol çalışma tamponları (kare başına 0 B heap tahsisi)
    private var paddedInput: [Float]      // 640
    private var windowBuffer: [Float]     // 256
    private var fftReal: [Float]          // 128
    private var fftImag: [Float]          // 128
    private var stftMag: [Float]          // 4 * 129
    private var conv1Out: [Float]         // 4 * 128
    private var conv2Out: [Float]         // 2 * 64
    private var conv3Out: [Float]         // 64
    private var lstmInput: [Float]        // 256 = [e(128) | h(128)]
    private var lstmGates: [Float]        // 512 = [i(128) | f(128) | o(128) | g(128)]
    private var lstmGateAct: [Float]      // 512
    private var lstmTanhC: [Float]        // 128

    // Akış parçalama tamponu
    private var pendingSamples: [Float]
    private var pendingSamplesOffset: Int

    public private(set) var latestProbability: Float?

    /// Paket içindeki sıkıştırılmış `SileroVAD.bin` (890 KB) ağırlıklarını yükler.
    /// Dosya bulunamazsa veya bozuksa `nil` döner (akustik SpeechGate'e güvenli geri dönüş).
    public static func loadBundled(mainBundle: Bundle = .main) -> NeuralSpeechVAD? {
        guard let url = VoiceTypeResources.url(
            forResource: "SileroVAD",
            withExtension: "bin",
            subdirectory: "MLModels",
            mainBundle: mainBundle
        ) else {
            print("[NeuralVAD] ℹ️ SileroVAD.bin pakette bulunamadı; akustik konuşma kapısı kullanılacak.")
            return nil
        }
        do {
            return try NeuralSpeechVAD(weightsURL: url)
        } catch {
            print("[NeuralVAD] ⚠️ SileroVAD yüklenemedi; akustik konuşma kapısına dönülüyor: \(error.localizedDescription)")
            return nil
        }
    }

    public init(weightsURL: URL) throws {
        self.weights = try SileroVADWeights.loadShared(from: weightsURL)
        guard let setup = vDSP_create_fftsetup(Self.fftLog2N, FFTRadix(kFFTRadix2)) else {
            throw NeuralSpeechVADError.fftSetupFailed
        }
        self.fftSetup = setup

        // Periyodik Hann penceresi (Silero v6 STFT tablosuyla 0.5 ULP içinde eşleşir)
        var hann = [Float](repeating: 0, count: Self.fftSize)
        for n in 0..<Self.fftSize {
            hann[n] = Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(n) / Double(Self.fftSize)))
        }
        self.hannWindow = hann

        self.context = [Float](repeating: 0, count: Self.contextSamples)
        self.lstmH = [Float](repeating: 0, count: Self.stateHiddenSize)
        self.lstmC = [Float](repeating: 0, count: Self.stateHiddenSize)

        self.paddedInput = [Float](repeating: 0, count: Self.paddedSamples)
        self.windowBuffer = [Float](repeating: 0, count: Self.fftSize)
        self.fftReal = [Float](repeating: 0, count: Self.fftHalf)
        self.fftImag = [Float](repeating: 0, count: Self.fftHalf)
        self.stftMag = [Float](repeating: 0, count: 4 * Self.fftBins)
        self.conv1Out = [Float](repeating: 0, count: 4 * 128)
        self.conv2Out = [Float](repeating: 0, count: 2 * 64)
        self.conv3Out = [Float](repeating: 0, count: 64)
        self.lstmInput = [Float](repeating: 0, count: 256)
        self.lstmGates = [Float](repeating: 0, count: 512)
        self.lstmGateAct = [Float](repeating: 0, count: 512)
        self.lstmTanhC = [Float](repeating: 0, count: 128)

        self.pendingSamples = []
        self.pendingSamples.reserveCapacity(Self.frameSamples * 4)
        self.pendingSamplesOffset = 0
    }

    /// Geriye dönük kaynak uyumluluğu için `weightsURL` başlatıcısına yönlendirir.
    public convenience init(modelURL: URL) throws {
        try self.init(weightsURL: modelURL)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Yeni kayıt oturumu için LSTM durumunu, bağlamı ve birikmiş kareleri sıfırlar.
    public func reset() {
        context.withUnsafeMutableBufferPointer { _ = memset($0.baseAddress!, 0, Self.contextSamples * MemoryLayout<Float>.size) }
        lstmH.withUnsafeMutableBufferPointer { _ = memset($0.baseAddress!, 0, Self.stateHiddenSize * MemoryLayout<Float>.size) }
        lstmC.withUnsafeMutableBufferPointer { _ = memset($0.baseAddress!, 0, Self.stateHiddenSize * MemoryLayout<Float>.size) }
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

        let oldCount = pendingSamples.count
        let newCount = oldCount + sampleCount
        pendingSamples.reserveCapacity(max(newCount, Self.frameSamples * 4))

        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var scale: Float = 1.0 / 32768.0
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                // Hizalı little-endian Int16 tamponu doğrudan vDSP ile vektörize dönüştür.
                pendingSamples.append(contentsOf: repeatElement(Float(0), count: sampleCount))
                pendingSamples.withUnsafeMutableBufferPointer { dst in
                    let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                    let outPtr = dst.baseAddress!.advanced(by: oldCount)
                    vDSP_vflt16(int16Ptr, 1, outPtr, 1, vDSP_Length(sampleCount))
                    vDSP_vsmul(outPtr, 1, &scale, outPtr, 1, vDSP_Length(sampleCount))
                }
            } else {
                for i in 0..<sampleCount {
                    let raw = base.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                    pendingSamples.append(Float(Int16(littleEndian: raw)) * scale)
                }
            }
        }

        var maxProbInChunk: Float?
        let availableFrames = (pendingSamples.count - pendingSamplesOffset) / Self.frameSamples
        if availableFrames > 0 {
            pendingSamples.withUnsafeBufferPointer { source in
                let base = source.baseAddress!
                for _ in 0..<availableFrames {
                    let prob = runFrame(base.advanced(by: pendingSamplesOffset))
                    if prob.isFinite {
                        latestProbability = prob
                        maxProbInChunk = max(maxProbInChunk ?? 0, prob)
                    }
                    pendingSamplesOffset += Self.frameSamples
                }
            }
        }

        // Tüketilen örnekleri yalnızca sıkıştırma anlamlı olduğunda kaydır (O(n) removeFirst önlenir).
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
        let prob = samples512.withUnsafeBufferPointer { buf in
            runFrame(buf.baseAddress!)
        }
        guard prob.isFinite else { return nil }
        latestProbability = prob
        return prob
    }

    /// Tam `512` adet `[-1, 1]` Float32 örneği işaretçisi üzerinde sıfır-kopya Silero VAD çıkarımı çalıştırır.
    @discardableResult
    public func processFrame(_ samples512: UnsafePointer<Float>) -> Float {
        let prob = runFrame(samples512)
        if prob.isFinite {
            latestProbability = prob
        }
        return prob
    }

    // MARK: - Saf Accelerate Çıkarım Çekirdeği (0 B Heap Tahsisi)

    private func runFrame(_ frame: UnsafePointer<Float>) -> Float {
        let wBase = weights.basePointer

        // 1. Bağlam (64) + kare (512) + sağ yansıma dolgusu (64) -> 640 örnek
        paddedInput.withUnsafeMutableBufferPointer { pp in
            let pb = pp.baseAddress!
            context.withUnsafeBufferPointer { cp in
                _ = memcpy(pb, cp.baseAddress!, Self.contextSamples * MemoryLayout<Float>.size)
            }
            _ = memcpy(pb.advanced(by: Self.contextSamples), frame, Self.frameSamples * MemoryLayout<Float>.size)
            for i in 0..<Self.contextSamples {
                pb[576 + i] = pb[574 - i]
            }
        }
        // Sonraki kare için son 64 örneği bağlam olarak sakla.
        context.withUnsafeMutableBufferPointer { cp in
            _ = memcpy(
                cp.baseAddress!,
                frame.advanced(by: Self.frameSamples - Self.contextSamples),
                Self.contextSamples * MemoryLayout<Float>.size
            )
        }

        // 2. 4× 256-nokta Hann pencereli gerçek FFT (hop=128) -> stftMag[4, 129]
        paddedInput.withUnsafeBufferPointer { pp in
            let pb = pp.baseAddress!
            hannWindow.withUnsafeBufferPointer { hp in
                let hb = hp.baseAddress!
                windowBuffer.withUnsafeMutableBufferPointer { wp in
                    let wb = wp.baseAddress!
                    fftReal.withUnsafeMutableBufferPointer { rp in
                        fftImag.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            stftMag.withUnsafeMutableBufferPointer { mp in
                                let mb = mp.baseAddress!
                                var half: Float = 0.5
                                for t in 0..<4 {
                                    vDSP_vmul(pb.advanced(by: t * 128), 1, hb, 1, wb, 1, vDSP_Length(Self.fftSize))
                                    wb.withMemoryRebound(to: DSPComplex.self, capacity: Self.fftHalf) { cptr in
                                        vDSP_ctoz(cptr, 2, &split, 1, vDSP_Length(Self.fftHalf))
                                    }
                                    vDSP_fft_zrip(fftSetup, &split, 1, Self.fftLog2N, FFTDirection(kFFTDirection_Forward))

                                    let out = mb.advanced(by: t * Self.fftBins)
                                    // vDSP_fft_zrip gerçek FFT'yi 2x ölçekler; DC realp[0], Nyquist imagp[0]'da paketlidir.
                                    out[0] = abs(rp[0]) * 0.5
                                    out[128] = abs(ip[0]) * 0.5
                                    var interior = DSPSplitComplex(
                                        realp: rp.baseAddress!.advanced(by: 1),
                                        imagp: ip.baseAddress!.advanced(by: 1)
                                    )
                                    vDSP_zvabs(&interior, 1, out.advanced(by: 1), 1, 127)
                                    vDSP_vsmul(out.advanced(by: 1), 1, &half, out.advanced(by: 1), 1, 127)
                                }
                            }
                        }
                    }
                }
            }
        }

        // 3. conv1: [4, 129] -> [4, 128] + bias + ReLU (sıfır-dolgu kenarları atlanır)
        // Çok kısık (-46 dB) seslerde mantissa kaybını önlemek için beta=0 ile biriktirip bias sona eklenir.
        conv1Out.withUnsafeMutableBufferPointer { y1p in
            let y1b = y1p.baseAddress!
            stftMag.withUnsafeBufferPointer { mp in
                let mb = mp.baseAddress!
                // tap k=1: t=0..3
                cblas_sgemm(
                    CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    4, 128, 129, 1.0,
                    mb, 129,
                    wBase.advanced(by: SileroVADWeights.offW1K1T), 128,
                    0.0, y1b, 128
                )
                // tap k=0: t=1..3 (t=0 sol sıfır-dolguya çarpar)
                cblas_sgemm(
                    CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    3, 128, 129, 1.0,
                    mb, 129,
                    wBase.advanced(by: SileroVADWeights.offW1K0T), 128,
                    1.0, y1b.advanced(by: 128), 128
                )
                // tap k=2: t=0..2 (t=3 sağ sıfır-dolguya çarpar)
                cblas_sgemm(
                    CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    3, 128, 129, 1.0,
                    mb.advanced(by: 129), 129,
                    wBase.advanced(by: SileroVADWeights.offW1K2T), 128,
                    1.0, y1b, 128
                )
            }
            let yRaw = UnsafeMutableRawPointer(y1b).assumingMemoryBound(to: SIMD4<Float>.self)
            let bRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offB1)).assumingMemoryBound(to: SIMD4<Float>.self)
            let zero = SIMD4<Float>.zero
            for t in 0..<4 {
                let row = t * 32
                for i in 0..<32 {
                    yRaw[row + i] = pointwiseMax(yRaw[row + i] + bRaw[i], zero)
                }
            }
        }

        // 4. conv2: [4, 128] -> [2, 64] + bias + ReLU (stride=2; t=0 sol sıfır-dolgu atlanır)
        conv2Out.withUnsafeMutableBufferPointer { y2p in
            let y2b = y2p.baseAddress!
            let w2Ptr = wBase.advanced(by: SileroVADWeights.offW2)
            conv1Out.withUnsafeBufferPointer { y1p in
                let y1b = y1p.baseAddress!
                // t=0: [k1 | k2] * [y1[0], y1[1]]
                cblas_sgemv(CblasRowMajor, CblasNoTrans, 64, 256, 1.0, w2Ptr.advanced(by: 128), 384, y1b, 1, 0.0, y2b, 1)
                // t=1: [k0 | k1 | k2] * [y1[1], y1[2], y1[3]]
                cblas_sgemv(CblasRowMajor, CblasNoTrans, 64, 384, 1.0, w2Ptr, 384, y1b.advanced(by: 128), 1, 0.0, y2b.advanced(by: 64), 1)
            }
            let yRaw = UnsafeMutableRawPointer(y2b).assumingMemoryBound(to: SIMD4<Float>.self)
            let bRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offB2)).assumingMemoryBound(to: SIMD4<Float>.self)
            let zero = SIMD4<Float>.zero
            for i in 0..<16 {
                yRaw[i] = pointwiseMax(yRaw[i] + bRaw[i], zero)
                yRaw[16 + i] = pointwiseMax(yRaw[16 + i] + bRaw[i], zero)
            }
        }

        // 5. conv3: [2, 64] -> [64] + bias + ReLU (yalnızca canlı k=1,2 ağırlıkları)
        conv3Out.withUnsafeMutableBufferPointer { y3p in
            let y3b = y3p.baseAddress!
            conv2Out.withUnsafeBufferPointer { y2p in
                cblas_sgemv(
                    CblasRowMajor, CblasNoTrans,
                    64, 128, 1.0,
                    wBase.advanced(by: SileroVADWeights.offW3), 128,
                    y2p.baseAddress!, 1,
                    0.0, y3b, 1
                )
            }
            let yRaw = UnsafeMutableRawPointer(y3b).assumingMemoryBound(to: SIMD4<Float>.self)
            let bRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offB3)).assumingMemoryBound(to: SIMD4<Float>.self)
            let zero = SIMD4<Float>.zero
            for i in 0..<16 {
                yRaw[i] = pointwiseMax(yRaw[i] + bRaw[i], zero)
            }
        }

        // 6. conv4: [64] -> lstmInput[0..<128] + bias + ReLU (yalnızca canlı k=1 ağırlığı)
        lstmInput.withUnsafeMutableBufferPointer { ehp in
            let ehb = ehp.baseAddress!
            conv3Out.withUnsafeBufferPointer { y3p in
                cblas_sgemv(
                    CblasRowMajor, CblasNoTrans,
                    128, 64, 1.0,
                    wBase.advanced(by: SileroVADWeights.offW4), 64,
                    y3p.baseAddress!, 1,
                    0.0, ehb, 1
                )
            }
            let eRaw = UnsafeMutableRawPointer(ehb).assumingMemoryBound(to: SIMD4<Float>.self)
            let bRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offB4)).assumingMemoryBound(to: SIMD4<Float>.self)
            let zero = SIMD4<Float>.zero
            for i in 0..<32 {
                eRaw[i] = pointwiseMax(eRaw[i] + bRaw[i], zero)
            }
            lstmH.withUnsafeBufferPointer { hp in
                _ = memcpy(ehb.advanced(by: 128), hp.baseAddress!, 128 * MemoryLayout<Float>.size)
            }
        }

        // 7. LSTM: gates[512] = [w_ih | w_hh] * [e | h] + (b_ih + b_hh)
        // Kapı sırası pakette [i(0..<128), f(128..<256), o(256..<384), g(384..<512)] olarak düzenlidir.
        lstmGates.withUnsafeMutableBufferPointer { gp in
            let gb = gp.baseAddress!
            lstmInput.withUnsafeBufferPointer { ehp in
                cblas_sgemv(
                    CblasRowMajor, CblasNoTrans,
                    512, 256, 1.0,
                    wBase.advanced(by: SileroVADWeights.offWLstm), 256,
                    ehp.baseAddress!, 1,
                    0.0, gb, 1
                )
            }
            let gRaw = UnsafeMutableRawPointer(gb).assumingMemoryBound(to: SIMD4<Float>.self)
            let bRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offBLstm)).assumingMemoryBound(to: SIMD4<Float>.self)
            for i in 0..<128 {
                gRaw[i] += bRaw[i]
            }
        }

        // 8. LSTM kapı aktivasyonları (tek blok vvexpf(384) + vvtanhf(128)) + durum güncelleme + decoder
        var zAcc = SIMD4<Float>.zero
        lstmGates.withUnsafeBufferPointer { gp in
            let gb = gp.baseAddress!
            lstmGateAct.withUnsafeMutableBufferPointer { ap in
                let ab = ap.baseAddress!
                var n384: Int32 = 384
                var n128: Int32 = 128
                // Tek vektörel blokta i, f, o için exp(-x)
                vDSP_vneg(gb, 1, ab, 1, 384)
                vvexpf(ab, ab, &n384)
                // g için tanh(x)
                vvtanhf(ab.advanced(by: 384), gb.advanced(by: 384), &n128)

                let aRaw = UnsafeRawPointer(ab).assumingMemoryBound(to: SIMD4<Float>.self)
                let one = SIMD4<Float>(repeating: 1.0)
                let zero = SIMD4<Float>.zero

                lstmC.withUnsafeMutableBufferPointer { cp in
                    let cb = cp.baseAddress!
                    let cRaw = UnsafeMutableRawPointer(cb).assumingMemoryBound(to: SIMD4<Float>.self)
                    for i in 0..<32 {
                        let gi = one / (one + aRaw[i])
                        let gf = one / (one + aRaw[32 + i])
                        let gg = aRaw[96 + i]
                        cRaw[i] = gf * cRaw[i] + gi * gg
                    }
                    lstmTanhC.withUnsafeMutableBufferPointer { tp in
                        let tb = tp.baseAddress!
                        vvtanhf(tb, cb, &n128)
                        let tRaw = UnsafeRawPointer(tb).assumingMemoryBound(to: SIMD4<Float>.self)
                        let dwRaw = UnsafeRawPointer(wBase.advanced(by: SileroVADWeights.offWDec)).assumingMemoryBound(to: SIMD4<Float>.self)
                        lstmH.withUnsafeMutableBufferPointer { hp in
                            let hRaw = UnsafeMutableRawPointer(hp.baseAddress!).assumingMemoryBound(to: SIMD4<Float>.self)
                            for i in 0..<32 {
                                let go = one / (one + aRaw[64 + i])
                                let hn = go * tRaw[i]
                                hRaw[i] = hn
                                zAcc.addProduct(pointwiseMax(hn, zero), dwRaw[i])
                            }
                        }
                    }
                }
            }
        }

        let logit = zAcc.sum() + weights.decBias
        let prob = 1.0 / (1.0 + expf(-logit))
        guard prob.isFinite else { return 0 }
        return min(1.0, max(0.0, prob))
    }
}
