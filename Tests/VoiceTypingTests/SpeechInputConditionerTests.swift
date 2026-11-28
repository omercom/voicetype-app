import Foundation
import XCTest
@testable import VoiceTypingCore

final class SpeechInputConditionerTests: XCTestCase {
    private func sineWave(frequency: Double, sampleRate: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let count = Int(sampleRate * seconds)
        return (0..<count).map { idx in
            let t = Double(idx) / sampleRate
            return amplitude * Float(sin(2.0 * .pi * frequency * t))
        }
    }

    private func steadyRMS(_ samples: [Float], skipFraction: Double = 0.25) -> Float {
        let start = min(samples.count, Int(Double(samples.count) * skipFraction))
        let slice = samples[start...]
        guard !slice.isEmpty else { return 0 }
        let sumSq = slice.reduce(Float.zero) { $0 + $1 * $1 }
        return sqrt(sumSq / Float(slice.count))
    }

    func testHighPassFilterAttenuatesRumbleAndMainsHumWhilePreservingSpeechBand() {
        for sr in [48_000.0, 16_000.0] {
            let filter = VoiceHighPassFilter(sampleRate: sr, cutoffHz: 80.0)

            let rumble35 = sineWave(frequency: 35.0, sampleRate: sr, seconds: 0.6)
            let filtered35 = filter.process(rumble35)
            let ratio35 = steadyRMS(filtered35) / max(1e-6, steadyRMS(rumble35))
            XCTAssertLessThan(ratio35, 0.25, "35 Hz alt-ses \(sr) Hz'de en az 12 dB bastırılmalı.")

            filter.reset()
            let hum50 = sineWave(frequency: 50.0, sampleRate: sr, seconds: 0.6)
            let filtered50 = filter.process(hum50)
            let ratio50 = steadyRMS(filtered50) / max(1e-6, steadyRMS(hum50))
            XCTAssertLessThan(ratio50, 0.45, "50 Hz şebeke vızıltısı \(sr) Hz'de bastırılmalı.")

            filter.reset()
            let speech1k = sineWave(frequency: 1_000.0, sampleRate: sr, seconds: 0.4)
            let filtered1k = filter.process(speech1k)
            let ratio1k = steadyRMS(filtered1k) / max(1e-6, steadyRMS(speech1k))
            XCTAssertEqual(ratio1k, 1.0, accuracy: 0.05, "1000 Hz konuşma bandı \(sr) Hz'de korunmalı.")
        }
    }

    func testHighPassFilterRemovesDCOffsetAndSanitizesNonFiniteInputs() {
        let filter = VoiceHighPassFilter(sampleRate: 48_000.0, cutoffHz: 80.0)
        var dc = [Float](repeating: 0.5, count: 16_000)
        dc[0] = .nan
        dc[1] = .infinity
        let out = filter.process(dc)

        XCTAssertTrue(out.allSatisfy { $0.isFinite })
        let tailMean = out.suffix(1_000).reduce(Float.zero) { $0 + abs($1) } / 1_000.0
        XCTAssertLessThan(tailMean, 0.01, "Sabit DC ofseti kısa sürede sıfıra inmelidir.")
    }

    func testMicrophoneProcessingModeResolutionAndLegacyConfigFallback() throws {
        XCTAssertEqual(MicrophoneProcessingMode.resolve("auto"), .auto)
        XCTAssertEqual(MicrophoneProcessingMode.resolve("APPLE_VOICE_PROCESSING"), .appleVoiceProcessing)
        XCTAssertEqual(MicrophoneProcessingMode.resolve("raw"), .raw)
        XCTAssertEqual(MicrophoneProcessingMode.resolve("unknown_mode"), .auto)

        // Yeni alanlar olmadan eski config.json geriye dönük uyumlu çözülmeli
        let legacyJSON = """
        {
          "provider": "apple",
          "language": "tr"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        XCTAssertEqual(decoded.microphone_processing_mode, "auto")
        XCTAssertTrue(decoded.enable_high_pass_filter)
        XCTAssertFalse(decoded.mute_system_audio)
        XCTAssertEqual(AppConfig.defaultConfig.microphone_processing_mode, "auto")
        XCTAssertTrue(AppConfig.defaultConfig.enable_high_pass_filter)
        XCTAssertFalse(AppConfig.defaultConfig.mute_system_audio)
    }

    func testHighPassFilterSeparatesChannelsForStereoNonInterleavedAndInterleaved() {
        let sr = 48_000.0
        let ch0Speech = sineWave(frequency: 1_000.0, sampleRate: sr, seconds: 0.5)
        let ch1Rumble = sineWave(frequency: 35.0, sampleRate: sr, seconds: 0.5).map { $0 + 0.35 }

        // Non-interleaved stereo: ch0 speech korunmalı, ch1 rumble+DC temizlenmeli
        let nonInterleaved = VoiceHighPassFilter(sampleRate: sr, cutoffHz: 80.0)
        var left = ch0Speech
        var right = ch1Rumble
        left.withUnsafeMutableBufferPointer { buf in
            nonInterleaved.processInPlace(buf.baseAddress!, count: buf.count, channel: 0, stride: 1)
        }
        right.withUnsafeMutableBufferPointer { buf in
            nonInterleaved.processInPlace(buf.baseAddress!, count: buf.count, channel: 1, stride: 1)
        }
        XCTAssertEqual(steadyRMS(left) / max(1e-6, steadyRMS(ch0Speech)), 1.0, accuracy: 0.05)
        XCTAssertLessThan(steadyRMS(right), 0.12)

        // Interleaved stereo: aynı davranış stride=2 ile korunmalı
        let interleavedFilter = VoiceHighPassFilter(sampleRate: sr, cutoffHz: 80.0)
        var interleaved = [Float](repeating: 0, count: ch0Speech.count * 2)
        for i in ch0Speech.indices {
            interleaved[i * 2] = ch0Speech[i]
            interleaved[i * 2 + 1] = ch1Rumble[i]
        }
        interleaved.withUnsafeMutableBufferPointer { buf in
            interleavedFilter.processInPlace(buf.baseAddress!, count: ch0Speech.count, channel: 0, stride: 2)
            interleavedFilter.processInPlace(buf.baseAddress!.advanced(by: 1), count: ch0Speech.count, channel: 1, stride: 2)
        }
        let interleavedLeft = stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] }
        let interleavedRight = stride(from: 1, to: interleaved.count, by: 2).map { interleaved[$0] }
        XCTAssertEqual(steadyRMS(interleavedLeft) / max(1e-6, steadyRMS(ch0Speech)), 1.0, accuracy: 0.05)
        XCTAssertLessThan(steadyRMS(interleavedRight), 0.12)
    }

    func testAudioRecorderCurrentHardwareInfoIsSafe() {
        let info = AudioRecorder.shared.currentInputHardwareInfo()
        XCTAssertFalse(info.name.isEmpty)
        XCTAssertGreaterThanOrEqual(info.channelCount, 0)
    }
}
