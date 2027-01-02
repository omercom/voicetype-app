import Foundation
import XCTest
@testable import VoiceTypingCore

final class TinyASRTests: XCTestCase {

    func testRegistryPlacesTinyASRFirstAndAsDefault() {
        XCTAssertEqual(TranscriptionProviderRegistry.defaultProviderID, "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.all.first?.id, "tinyasr")
        XCTAssertEqual(AppConfig.defaultConfig.provider, "tinyasr")

        let descriptor = TranscriptionProviderRegistry.descriptor(for: "tinyasr")
        XCTAssertTrue(descriptor.capabilities.contains(.streaming))
        XCTAssertTrue(descriptor.capabilities.contains(.batch))
        XCTAssertTrue(descriptor.capabilities.contains(.languageDetection))
        XCTAssertTrue(descriptor.capabilities.contains(.hotwords))
        XCTAssertTrue(descriptor.capabilities.contains(.onDevice))
        XCTAssertTrue(descriptor.capabilities.contains(.timestamps))
        XCTAssertFalse(descriptor.capabilities.contains(.requiresAPIKey))
        XCTAssertFalse(descriptor.capabilities.contains(.requiresSpeechPermission))
    }

    func testNormalizeMapsTinyASRAliases() {
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("tinyasr"), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("TINY_ASR"), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("tiny-asr"), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("telegram"), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("telegram_tinyasr"), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize(""), "tinyasr")
        XCTAssertEqual(TranscriptionProviderRegistry.normalize("openai"), "tinyasr")
    }

    func testNativeLibraryVersionIsLoaded() {
        XCTAssertGreaterThanOrEqual(TinyASRTranscriber.libraryVersion, 11)
    }

    func testTranscriptAccumulatorJoinsWordsAndParagraphs() {
        var acc = TinyASRTranscriptAccumulator()
        let partialJSON = #"[{"type":"partial","open":[{"text":"Merhaba","start":0.1,"end":0.5}],"tail":[{"text":"dünya...","start":0.5,"end":0.9}]}]"#
        XCTAssertTrue(acc.applyEventsJSON(partialJSON))
        XCTAssertEqual(acc.currentInterimText, "Merhaba dünya...")

        let commitJSON = #"[{"type":"commit","words":[{"text":"Merhaba","start":0.1,"end":0.5},{"text":"dünya.","start":0.5,"end":0.9}]}]"#
        XCTAssertTrue(acc.applyEventsJSON(commitJSON))
        XCTAssertEqual(acc.finalCommittedText, "Merhaba dünya.")

        let replaceJSON = #"[{"type":"replace","words":[{"text":"Birinci","start":0.1,"end":0.4},{"text":"satır.","start":0.4,"end":0.8},{"text":"\n\n","start":0.8,"end":0.8,"join":true},{"text":"İkinci","start":1.0,"end":1.3},{"text":"satır.","start":1.3,"end":1.6}]}]"#
        XCTAssertTrue(acc.applyEventsJSON(replaceJSON))
        XCTAssertEqual(acc.finalCommittedText, "Birinci satır.\n\nİkinci satır.")
    }

    func testLanguagePackResolutionCoversTurkishEnglishGermanAndAuto() {
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "tr").id, "tr-az")
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "tr-TR").id, "tr-az")
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "en-US").id, "en")
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "es").id, "en-es-it-pt")
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "de").id, "fr-de")
        XCTAssertEqual(TinyASRTranscriber.preferredPack(for: "ar").id, "ar")
    }

    func testRealAudioTurkishStreamingAndBatchTranscription() throws {
        guard TinyASRTranscriber.isInstalled(language: "tr") else {
            throw XCTSkip("TinyASR tr-az modeli ~/.voice_typing/stt/tinyasr altında kurulu değil.")
        }

        let wavData = try synthesizeSpeechWAV(text: "Merhaba, bugün hava çok güzel ve sistem hızlı çalışıyor.", voice: "Yelda")
        let transcriber = TinyASRTranscriber()

        // 1. Batch deşifre testi
        let batchExp = expectation(description: "TinyASR batch TR")
        var batchResult: TranscriptionResult?
        transcriber.transcribe(audioData: wavData, language: "tr", customVocabulary: "BridgeBench") { result in
            batchResult = result
            batchExp.fulfill()
        }
        wait(for: [batchExp], timeout: 15)
        let batch = try XCTUnwrap(batchResult)
        XCTAssertTrue(batch.success, "Batch hatası: \(batch.error ?? "")")
        XCTAssertEqual(batch.provider, "tinyasr")
        let batchLower = batch.text.lowercased(with: Locale(identifier: "tr_TR"))
        XCTAssertTrue(batchLower.contains("merhaba"), "Beklenen Türkçe metin gelmedi: \(batch.text)")
        XCTAssertTrue(batchLower.contains("hava") || batchLower.contains("güzel"), "Beklenen Türkçe metin gelmedi: \(batch.text)")

        // 2. Canlı akış (Streaming + 2. geçiş beam=4) testi
        let streamExp = expectation(description: "TinyASR live stream TR")
        var interims: [String] = []
        var streamResult: TranscriptionResult?

        let session = transcriber.startLiveSession(
            language: "tr",
            customVocabulary: "BridgeBench",
            onInterim: { text in
                interims.append(text)
            },
            completion: { result in
                streamResult = result
                streamExp.fulfill()
            }
        )

        // WAV başlığını atlayıp 100 ms (3200 bayt) paketler halinde canlı akıt
        let pcm = wavData.subdata(in: 44..<wavData.count)
        let chunkBytes = 3200
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + chunkBytes, pcm.count)
            session.sendAudioChunk(pcm.subdata(in: offset..<end))
            offset = end
        }
        session.finishAudio()

        wait(for: [streamExp], timeout: 15)
        let stream = try XCTUnwrap(streamResult)
        XCTAssertTrue(stream.success, "Stream hatası: \(stream.error ?? "")")
        let streamLower = stream.text.lowercased(with: Locale(identifier: "tr_TR"))
        XCTAssertTrue(streamLower.contains("merhaba"), "Canlı akış çıktısı beklenenden farklı: \(stream.text)")
        print("[TinyASR E2E TR] batch=\"\(batch.text)\" (\(String(format: "%.3f", batch.latency))s) | stream=\"\(stream.text)\" (\(String(format: "%.3f", stream.latency))s, interims=\(interims.count))")
    }

    func testRealAudioEnglishAndAutoLanguageDetection() throws {
        guard TinyASRTranscriber.isInstalled(language: "en"),
              TinyASRTranscriber.isInstalled(language: "tr"),
              TinyASRTranscriber.isLIDInstalled() else {
            throw XCTSkip("TinyASR tr-az + en + tinylid kurulu değil.")
        }

        let wavData = try synthesizeSpeechWAV(text: "Hello world, this is a fast local speech recognition test.", voice: "Samantha")
        let transcriber = TinyASRTranscriber()

        let exp = expectation(description: "TinyASR auto-LID EN")
        var result: TranscriptionResult?
        transcriber.transcribe(audioData: wavData, language: "auto") { res in
            result = res
            exp.fulfill()
        }
        wait(for: [exp], timeout: 15)
        let res = try XCTUnwrap(result)
        XCTAssertTrue(res.success, "Auto-LID hatası: \(res.error ?? "")")
        XCTAssertTrue(res.model.contains(":en"), "TinyLID İngilizceyi seçmeliydi: \(res.model)")
        XCTAssertTrue(res.text.lowercased().contains("hello"), "Beklenen İngilizce metin gelmedi: \(res.text)")
        print("[TinyASR E2E EN-AUTO] model=\(res.model) text=\"\(res.text)\" (\(String(format: "%.3f", res.latency))s)")
    }

    // MARK: - Yardımcı: macOS `say` + `afconvert` ile gerçek 16 kHz mono PCM16 WAV üretimi

    private func synthesizeSpeechWAV(text: String, voice: String) throws -> Data {
        let tmpDir = FileManager.default.temporaryDirectory
        let aiffURL = tmpDir.appendingPathComponent("tinyasr-test-\(UUID().uuidString).aiff")
        let wavURL = tmpDir.appendingPathComponent("tinyasr-test-\(UUID().uuidString).wav")
        defer {
            try? FileManager.default.removeItem(at: aiffURL)
            try? FileManager.default.removeItem(at: wavURL)
        }

        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", aiffURL.path, text]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else {
            throw XCTSkip("macOS say sesi (\(voice)) bulunamadı.")
        }

        let conv = Process()
        conv.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        conv.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiffURL.path, wavURL.path]
        try conv.run()
        conv.waitUntilExit()
        guard conv.terminationStatus == 0 else {
            throw NSError(domain: "TinyASRTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "afconvert başarısız"])
        }

        return try Data(contentsOf: wavURL)
    }
}
