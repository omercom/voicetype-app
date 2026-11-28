import CoreAudio
import Foundation

/// Mikrofon yakalama aşamasında uygulanacak CoreAudio / DSP modu.
public enum MicrophoneProcessingMode: String, CaseIterable, Codable, Sendable {
    /// Varsayılan düşük gecikmeli CoreAudio AUHAL modu: arka plan müziği ve
    /// sistem hoparlörünü bozmadan sıfır kekeme ile yakalama + 80 Hz HPF + yerel ducking sunar.
    case auto = "auto"
    /// Tüm giriş cihazlarında Apple Voice Processing (sanal speaker+mic aggregate + AEC/AGC) zorlar (deneysel).
    case appleVoiceProcessing = "apple_voice_processing"
    /// Ham, işlenmemiş mikrofon akışı (harici stüdyo preamp / ses kartı için).
    case raw = "raw"

    public static func resolve(_ raw: String) -> MicrophoneProcessingMode {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return MicrophoneProcessingMode(rawValue: norm) ?? .auto
    }
}

/// Aktif giriş mikrofonunun CoreAudio donanım ve kazanç durumu.
public struct InputHardwareInfo: Equatable, Sendable {
    public let deviceID: AudioDeviceID
    public let name: String
    public let sampleRate: Double
    public let channelCount: Int
    public let transportLabel: String
    public let isBluetooth: Bool
    public let hardwareGainScalar: Float?
    public let voiceProcessingActive: Bool

    public init(
        deviceID: AudioDeviceID,
        name: String,
        sampleRate: Double,
        channelCount: Int,
        transportLabel: String,
        isBluetooth: Bool,
        hardwareGainScalar: Float?,
        voiceProcessingActive: Bool
    ) {
        self.deviceID = deviceID
        self.name = name
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.transportLabel = transportLabel
        self.isBluetooth = isBluetooth
        self.hardwareGainScalar = hardwareGainScalar
        self.voiceProcessingActive = voiceProcessingActive
    }

    public var isGainCriticallyLow: Bool {
        guard let g = hardwareGainScalar else { return false }
        return g < 0.45
    }
}

/// 2. dereceden Butterworth High-Pass Biquad filtresi (Direct Form II Transposed, varsayılan 80 Hz).
/// DC ofseti, 50/60 Hz şebeke vızıltısını, MacBook fan uğultusunu ve masa darbelerini
/// ses seviyesi ölçümü, SpeechGate ve 16 kHz resampling öncesinde sıfır gecikmeyle temizler.
public final class VoiceHighPassFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleRate: Double
    private var cutoffHz: Double

    // Biquad katsayıları (normalize edilmiş)
    private var b0: Double = 1.0
    private var b1: Double = 0.0
    private var b2: Double = 0.0
    private var a1: Double = 0.0
    private var a2: Double = 0.0

    // Direct Form II Transposed durum register'ları (kanal başına bağımsız)
    private var z1ByChannel: [Double] = [0.0, 0.0]
    private var z2ByChannel: [Double] = [0.0, 0.0]

    public init(sampleRate: Double = 48_000.0, cutoffHz: Double = 80.0) {
        self.sampleRate = sampleRate
        self.cutoffHz = cutoffHz
        recomputeCoefficientsLocked()
    }

    public func configure(sampleRate: Double, cutoffHz: Double = 80.0) {
        lock.lock()
        let clampedSR = max(8_000.0, min(192_000.0, sampleRate.isFinite ? sampleRate : 48_000.0))
        let clampedFC = max(20.0, min(clampedSR * 0.40, cutoffHz.isFinite ? cutoffHz : 80.0))
        if abs(self.sampleRate - clampedSR) > 0.5 || abs(self.cutoffHz - clampedFC) > 0.5 {
            self.sampleRate = clampedSR
            self.cutoffHz = clampedFC
            resetStateLocked()
            recomputeCoefficientsLocked()
        }
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        resetStateLocked()
        lock.unlock()
    }

    private func resetStateLocked() {
        for idx in z1ByChannel.indices {
            z1ByChannel[idx] = 0.0
            z2ByChannel[idx] = 0.0
        }
    }

    private func recomputeCoefficientsLocked() {
        let omega = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(omega)
        let sinW = sin(omega)
        // Butterworth Q = 1 / sqrt(2)
        let alpha = sinW / (2.0 * 0.7071067811865475)
        let a0 = 1.0 + alpha
        guard a0 > 1e-12 else {
            b0 = 1.0; b1 = 0.0; b2 = 0.0; a1 = 0.0; a2 = 0.0
            return
        }
        b0 = ((1.0 + cosW) * 0.5) / a0
        b1 = (-(1.0 + cosW)) / a0
        b2 = ((1.0 + cosW) * 0.5) / a0
        a1 = (-2.0 * cosW) / a0
        a2 = (1.0 - alpha) / a0
    }

    /// Tek kanallı Float32 ses tamponunu yerinde filtreler (audio-callback dostu, allocation yok).
    public func processInPlace(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        processInPlace(samples, count: count, channel: 0, stride: 1)
    }

    /// Belirtilen kanal durumunu koruyarak Float32 ses tamponunu yerinde filtreler (interleaved ve non-interleaved destekli).
    public func processInPlace(_ samples: UnsafeMutablePointer<Float>, count: Int, channel: Int, stride: Int = 1) {
        guard count > 0, channel >= 0, stride >= 1 else { return }
        lock.lock()
        if channel >= z1ByChannel.count {
            let growBy = channel - z1ByChannel.count + 1
            z1ByChannel.append(contentsOf: repeatElement(0.0, count: growBy))
            z2ByChannel.append(contentsOf: repeatElement(0.0, count: growBy))
        }
        var lz1 = z1ByChannel[channel]
        var lz2 = z2ByChannel[channel]
        let lb0 = b0, lb1 = b1, lb2 = b2, la1 = a1, la2 = a2

        for i in 0..<count {
            let idx = i * stride
            let raw = samples[idx]
            let x = raw.isFinite ? Double(raw) : 0.0
            let y = lb0 * x + lz1
            lz1 = lb1 * x - la1 * y + lz2
            lz2 = lb2 * x - la2 * y
            if abs(lz1) < 1e-20 { lz1 = 0.0 }
            if abs(lz2) < 1e-20 { lz2 = 0.0 }
            samples[idx] = y.isFinite ? Float(y) : 0.0
        }

        z1ByChannel[channel] = lz1
        z2ByChannel[channel] = lz2
        lock.unlock()
    }

    public func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var copy = samples
        copy.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                processInPlace(base, count: buf.count)
            }
        }
        return copy
    }
}
