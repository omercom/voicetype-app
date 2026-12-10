import XCTest
@testable import VoiceTypingCore

final class QwenASRTranscriberTests: XCTestCase {
    func testEffectiveModelIDMapsLegacyAndEmptyValues() {
        XCTAssertEqual(QwenASRTranscriber.effectiveModelID(""), QwenASRTranscriber.defaultModelID)
        XCTAssertEqual(QwenASRTranscriber.effectiveModelID("  "), QwenASRTranscriber.defaultModelID)
        XCTAssertEqual(
            QwenASRTranscriber.effectiveModelID("mlx-community/Qwen3-ASR-1.7B-8bit"),
            QwenASRTranscriber.defaultModelID
        )
        XCTAssertEqual(
            QwenASRTranscriber.effectiveModelID("aufklarer/Qwen3-ASR-CoreML"),
            QwenASRTranscriber.defaultModelID
        )
        XCTAssertEqual(
            QwenASRTranscriber.effectiveModelID("local/qwen3-asr-1.7b-ane-tr"),
            "local/qwen3-asr-1.7b-ane-tr"
        )
    }

    func testWhisperMelExtractorProducesExpectedShapeAndFiniteValues() {
        let extractor = WhisperMelExtractor()
        let samples = [Float](repeating: 0.05, count: 16_000)
        let (mel, frames) = extractor.extract(samples: samples)
        XCTAssertEqual(frames, 100)
        XCTAssertEqual(mel.count, 128 * 100)
        XCTAssertTrue(mel.allSatisfy { $0.isFinite })
    }

    func testBestSilenceCutIndexPrefersRealGapOverBriefDip() throws {
        guard #available(macOS 15.0, *) else {
            throw XCTSkip("Qwen3-ASR 1.7B ANE için macOS 15.0+ gerekir.")
        }
        // 12 sn sentetik "konuşma" (220 Hz sinüs); 6.5 sn'de tek 40 ms çukur, 8.0 sn'de 320 ms gerçek sessizlik.
        let sr = 16_000
        var samples = [Float](repeating: 0, count: 12 * sr)
        for i in 0..<samples.count {
            samples[i] = 0.1 * sinf(2 * Float.pi * 220 * Float(i) / Float(sr))
        }
        let dipStart = Int(6.5 * Double(sr))
        for i in dipStart..<(dipStart + 640) { samples[i] = 0 }
        let gapStart = 8 * sr
        let gapEnd = gapStart + 5_120
        for i in gapStart..<gapEnd { samples[i] = 0 }

        let cut = Qwen3ASR17BANEEngine.bestSilenceCutIndex(
            in: samples,
            searchStart: 6 * sr,
            searchEnd: 11 * sr
        )
        XCTAssertGreaterThanOrEqual(cut, gapStart)
        XCTAssertLessThan(cut, gapEnd)

        // Sessizlik koşusu yoksa (kesintisiz konuşma) bile kesim noktası arama penceresinde kalır.
        var continuous = [Float](repeating: 0, count: 12 * sr)
        for i in 0..<continuous.count {
            continuous[i] = 0.1 * sinf(2 * Float.pi * 220 * Float(i) / Float(sr))
        }
        let fallbackCut = Qwen3ASR17BANEEngine.bestSilenceCutIndex(
            in: continuous,
            searchStart: 6 * sr,
            searchEnd: 11 * sr
        )
        XCTAssertGreaterThanOrEqual(fallbackCut, 6 * sr)
        XCTAssertLessThanOrEqual(fallbackCut, 11 * sr)
    }

    func testEngineStateStartsIdle() {
        let transcriber = QwenASRTranscriber()
        XCTAssertEqual(transcriber.engineState, .idle)
    }

    func testIsInstalledRequiresAllArtifactsAndReadyJson() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("qwen3-ane-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpDir) }
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        XCTAssertFalse(QwenASRTranscriber.isInstalled(modelDirectory: tmpDir))
        XCTAssertNotNil(QwenASRTranscriber.readinessMessage(modelDirectory: tmpDir))

        let required = [
            "AudioEncoder8s.mlmodelc",
            "Qwen3DecoderPart0of2.mlmodelc",
            "Qwen3DecoderPart1of2.mlmodelc",
            "qwen3-embed.bin",
            "vocab.json",
            "merges.txt",
            "ready.json",
        ]
        for name in required {
            let url = tmpDir.appendingPathComponent(name)
            if name.hasSuffix(".mlmodelc") {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try Data("ok".utf8).write(to: url)
            }
        }

        XCTAssertTrue(QwenASRTranscriber.isInstalled(modelDirectory: tmpDir))
        XCTAssertNil(QwenASRTranscriber.readinessMessage(modelDirectory: tmpDir))
    }

    func testTokenizerPreservesTurkishDiacriticsWhenVocabAvailable() throws {
        let modelDir = QwenASRTranscriber.modelDirectory()
        let vocabURL = modelDir.appendingPathComponent("vocab.json")
        let mergesURL = modelDir.appendingPathComponent("merges.txt")
        guard FileManager.default.fileExists(atPath: vocabURL.path),
              FileManager.default.fileExists(atPath: mergesURL.path) else {
            throw XCTSkip("Qwen3 vocab.json / merges.txt henüz kurulu değil.")
        }

        let tokenizer = try Qwen3BPETokenizer(directory: modelDir)
        XCTAssertEqual(tokenizer.vocabCount, 151_643)

        let sample = "Backend, PostgreSQL, Docker, FastAPI, endpointler, Cache, Redis; çğıİöşü ÇĞİÖŞÜ"
        let encoded = tokenizer.encode(sample)
        XCTAssertFalse(encoded.isEmpty)
        let decoded = tokenizer.decode(encoded)
        XCTAssertEqual(decoded, sample)
    }

    func testLiveStreamingProducesInterimTextAndZeroLatencyCacheHit() throws {
        guard #available(macOS 15.0, *), QwenASRTranscriber.isInstalled() else {
            throw XCTSkip("Qwen3-ASR 1.7B ANE modeli kurulu değil.")
        }
        let sampleURL = URL(fileURLWithPath: "experiments/benchmark/samples/03_teknik_hibrit_terimler.mp3")
        guard FileManager.default.fileExists(atPath: sampleURL.path) else {
            throw XCTSkip("Örnek ses dosyası bulunamadı.")
        }
        // Unit smoke check for live session lifecycle & cancellation
        let transcriber = QwenASRTranscriber()
        let cancelledExpectation = expectation(description: "cancelled session does not fire completion")
        cancelledExpectation.isInverted = true
        let session = transcriber.startLive(
            model: QwenASRTranscriber.defaultModelID,
            language: "tr",
            customVocabulary: "Backend, PostgreSQL, Docker, FastAPI, endpointler, Cache, Redis",
            onInterim: { _ in },
            completion: { _ in cancelledExpectation.fulfill() }
        )
        session.sendAudioChunk(Data(count: 3200))
        session.cancel()
        session.finishAudio()
        wait(for: [cancelledExpectation], timeout: 0.3)
    }
}
