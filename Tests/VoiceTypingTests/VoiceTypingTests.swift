import XCTest
import AppKit
@testable import VoiceTypingCore

private final class FakeMediaPlaybackBackend {
    private var detectionResults: [Bool]
    private(set) var detectionTimeouts: [TimeInterval] = []
    private(set) var commandCount = 0

    init(detectionResults: [Bool]) {
        self.detectionResults = detectionResults
    }

    func detectPlayback(timeout: TimeInterval) -> Bool {
        detectionTimeouts.append(timeout)
        return detectionResults.isEmpty ? false : detectionResults.removeFirst()
    }

    func sendPlayPause() {
        commandCount += 1
    }

    func makeManager() -> MediaPlaybackManager {
        MediaPlaybackManager(
            playbackDetector: detectPlayback,
            playPauseSender: sendPlayPause
        )
    }
}

final class VoiceTypingTests: XCTestCase {

    private var liveSpeechTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["VOICETYPE_TEST_LIVE_SPEECH"] == "1"
    }

    private func liveSpeechSample() throws -> Data {
        guard liveSpeechTestsEnabled else {
            throw XCTSkip("Set VOICETYPE_TEST_LIVE_SPEECH=1 to enable live speech tests.")
        }
        guard let path = ProcessInfo.processInfo.environment["VOICETYPE_TEST_AUDIO_FILE"], !path.isEmpty else {
            throw XCTSkip("Set VOICETYPE_TEST_AUDIO_FILE to an explicitly chosen sample.")
        }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private func requireMicrophoneTest() throws {
        guard ProcessInfo.processInfo.environment["VOICETYPE_TEST_MICROPHONE"] == "1" else {
            throw XCTSkip("Set VOICETYPE_TEST_MICROPHONE=1 to enable microphone tests.")
        }
    }

    func testConfigLoadingAndDefaults() {
        let config = ConfigManager.shared.config
        XCTAssertTrue(TranscriptionProviderRegistry.all.map(\.id).contains(config.provider.lowercased()), "Geçerli bir sağlayıcı seçili olmalıdır: \(config.provider)")
        XCTAssertGreaterThan(config.min_record_duration, 0.0)

        let attributes = try? FileManager.default.attributesOfItem(atPath: ConfigManager.shared.configURL.path)
        if let permissions = attributes?[.posixPermissions] as? NSNumber {
            XCTAssertEqual(permissions.intValue & 0o777, 0o600, "Config dosyası API anahtarlarını korumalıdır.")
        }

        // LaTeX ($) yasağı kontrolü
        for model in ConfigManager.availableAppleModels {
            XCTAssertFalse(model.price.contains("$"), "Apple model fiyat LaTeX ($) içeremez: \(model.price)")
            XCTAssertFalse(model.name.contains("$"), "Apple model adı ($) içeremez.")
        }

        for model in ConfigManager.availableGroqModels {
            XCTAssertFalse(model.price.contains("$"), "Fiyat LaTeX ($) işareti içeremez: \(model.price)")
            XCTAssertFalse(model.name.contains("$"), "Model adı ($) içeremez.")
            XCTAssertTrue(model.price.contains("USD") || model.price.contains("Ücretsiz"))
        }

        for model in ConfigManager.availableGeminiModels {
            XCTAssertFalse(model.price.contains("$"), "Gemini fiyat LaTeX ($) içeremez: \(model.price)")
            XCTAssertTrue(model.price.contains("USD") || model.price.contains("Ücretsiz") || model.price.contains("Maliyet"))
        }
    }

    func testConfigUpdateInMemory() {
        let original = ConfigManager.shared.config.restore_clipboard
        let testVal = !original

        ConfigManager.shared.update { $0.restore_clipboard = testVal }
        XCTAssertEqual(ConfigManager.shared.config.restore_clipboard, testVal)

        // Geri al
        ConfigManager.shared.update { $0.restore_clipboard = original }
        XCTAssertEqual(ConfigManager.shared.config.restore_clipboard, original)
    }

    func testPermissionManagerStatuses() {
        let mic = PermissionManager.shared.getMicrophoneStatus()
        XCTAssertFalse(mic.description.isEmpty)
        XCTAssertFalse(mic.badge.isEmpty)

        let speech = PermissionManager.shared.getSpeechRecognitionStatus()
        XCTAssertFalse(speech.description.isEmpty)
        XCTAssertFalse(speech.badge.isEmpty)

        let acc = PermissionManager.shared.getAccessibilityStatus()
        XCTAssertFalse(acc.description.isEmpty)
        XCTAssertFalse(acc.badge.isEmpty)
    }

    func testAccessibilityPermissionExplanation() {
        let explanation = AccessibilityPermissionInfo.usageDescription(triggerKeyName: "Sağ Cmd")

        XCTAssertTrue(explanation.contains("Sağ Cmd"))
        XCTAssertTrue(explanation.contains("Esc"))
        XCTAssertTrue(explanation.contains("Cmd+V"))
        XCTAssertTrue(AccessibilityPermissionInfo.privacyNotice.contains("Mikrofon"))
        XCTAssertTrue(AccessibilityPermissionInfo.missingPermissionEffect.contains("global"))
    }

    func testSoundManager() {
        let sm = SoundManager.shared
        sm.isEnabled = true
        sm.playStart()
        sm.playStop()
        sm.playSuccess()
        sm.playCancel()

        sm.isEnabled = false
        sm.playStart()
        sm.isEnabled = true
    }

    func testTextInjectorClipboard() {
        let injector = TextInjector.shared
        let original = injector.getClipboard()

        let testStr = "Kadıköy Beşiktaş Şişli 123 Türkçe Karakter Testi: ığüşöç İĞÜŞÖÇ"
        XCTAssertTrue(injector.setClipboard(testStr))
        XCTAssertEqual(injector.getClipboard(), testStr)

        // Boş metin testi
        XCTAssertFalse(injector.paste(text: ""))

        // Eski panoyu geri yükle
        injector.setClipboard(original)
    }

    func testTextInjectorTransientAndSnapshotRestore() {
        let injector = TextInjector.shared
        let originalSnapshot = injector.captureClipboardSnapshot()
        var snapshotRestored = false
        defer {
            if !snapshotRestored { _ = injector.restoreClipboardSnapshot(originalSnapshot) }
        }

        // 1. Transient Pano Testi: org.nspasteboard.TransientType ve AutoGeneratedType
        let testSecret = "Transient Test Secret 12345"
        let item = TextInjector.transientClipboardItem(text: testSecret)
        XCTAssertEqual(item?.string(forType: .string), testSecret)
        XCTAssertTrue(item?.types.contains(TextInjector.transientType) ?? false)
        XCTAssertTrue(item?.types.contains(TextInjector.autoGeneratedType) ?? false)

        // 2. Boş metin injection testi
        let emptyResult = injector.inject(text: "")
        XCTAssertFalse(emptyResult, "Boş metin false dönmelidir.")

        // 3. Snapshot restore testi
        XCTAssertTrue(injector.setClipboard(testSecret))
        XCTAssertEqual(injector.getClipboard(), testSecret)
        snapshotRestored = injector.restoreClipboardSnapshot(originalSnapshot)
        XCTAssertTrue(snapshotRestored)
    }

    func testAudioRecorder() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared
        let started = recorder.start()
        XCTAssertTrue(started, "Mikrofon kaydı başlatılabilmeli.")
        XCTAssertTrue(recorder.isRecording)

        Thread.sleep(forTimeInterval: 0.3)

        let (data, duration) = recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertGreaterThan(duration, 0.25)
        XCTAssertNotNil(data, "Tamamlanmış kayıt sessiz olsa bile WAV döndürmelidir.")
        XCTAssertGreaterThanOrEqual(data?.count ?? 0, 44)
    }

    func testAudioRecorderStopAsyncCompletesOnMainThreadAndAllowsRestart() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared
        XCTAssertTrue(recorder.start())
        Thread.sleep(forTimeInterval: 0.3)

        let stopped = expectation(description: "Asynchronous recorder stop completes")
        recorder.stopAsync { data, duration in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(recorder.isStoppingRecording)
            XCTAssertGreaterThan(duration, 0.25)
            XCTAssertGreaterThanOrEqual(data?.count ?? 0, 44)
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 5.0)

        XCTAssertTrue(recorder.start(), "Recorder yeni bir oturum için tekrar kullanılabilmeli.")
        _ = recorder.stop()
        XCTAssertFalse(recorder.isStoppingRecording)
    }

    func testAudioRecorderAsyncLifecycleCallsWhenIdleCompleteOnMainThread() {
        let recorder = AudioRecorder.shared
        guard !recorder.isRecording, !recorder.isStoppingRecording else {
            return XCTFail("Recorder bu test başlamadan boşta olmalı.")
        }

        let stopped = expectation(description: "Idle stopAsync completes")
        recorder.stopAsync { data, duration in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(data)
            XCTAssertEqual(duration, 0.0)
            stopped.fulfill()
        }
        let cancelled = expectation(description: "Idle cancelAsync completes")
        recorder.cancelAsync {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(recorder.isStoppingRecording)
            cancelled.fulfill()
        }
        wait(for: [stopped, cancelled], timeout: 2.0, enforceOrder: true)
    }

    func testAudioRecorderCancelDuringAsyncStopWaitsForStopOwner() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared
        let firstChunk = DispatchSemaphore(value: 0)
        let releaseDelivery = DispatchSemaphore(value: 0)
        var didBlockDelivery = false // Only touched on the serial delivery queue.
        XCTAssertTrue(recorder.start(onAudioChunk: { _ in
            guard !didBlockDelivery else { return }
            didBlockDelivery = true
            firstChunk.signal()
            releaseDelivery.wait()
        }))
        XCTAssertEqual(firstChunk.wait(timeout: .now() + 3.0), .success, "Mikrofon ses bloğu üretmeli.")

        // The blocked delivery keeps the stop owner inside its transition, so the
        // cancel below deterministically arrives while the stop is finishing.
        let stopped = expectation(description: "Cancelled stop returns no audio")
        recorder.stopAsync { data, _ in
            XCTAssertNil(data, "İptal edilen kaydın WAV verisi teslim edilmemeli.")
            stopped.fulfill()
        }
        XCTAssertTrue(recorder.isStoppingRecording)
        let cancelled = expectation(description: "Cancel completes after the stop owner")
        recorder.cancelAsync {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertFalse(recorder.isStoppingRecording, "Cancel, stop sahibi bitmeden tamamlanmamalı.")
            cancelled.fulfill()
        }
        releaseDelivery.signal()
        wait(for: [cancelled, stopped], timeout: 5.0, enforceOrder: true)

        XCTAssertTrue(recorder.start(), "İptal sonrası yeni oturum başlayabilmeli.")
        recorder.cancel()
        XCTAssertFalse(recorder.isRecording)
    }

    func testRealGroqTranscriptionWithSampleAudio() throws {
        let audioData = try liveSpeechSample()
        let cfg = ConfigManager.shared.config
        guard !cfg.groq_api_key.isEmpty else {
            throw XCTSkip("Groq API anahtarı yapılandırılmamış.")
        }

        let expectation = XCTestExpectation(description: "Groq transcription completes")

        Transcriber.shared.transcribeGroq(audioData: audioData, config: cfg) { result in
            if !result.success, let err = result.error, err.contains("503") || err.contains("over capacity") || err.contains("429") || err.contains("Rate limit") || err.contains("rate_limit") {
                print("Groq API geçici olarak aşırı yüklü veya kotalı (503/429): \(err). Canlı test es geçiliyor.")
                expectation.fulfill()
                return
            }
            XCTAssertTrue(result.success, "Groq transcription başarılı olmalı: \(result.error ?? "")")
            XCTAssertFalse(result.text.isEmpty, "Metin boş olmamalı.")
            XCTAssertGreaterThan(result.latency, 0.0)
            print("Canlı Groq deşifresi tamamlandı (\(result.latency) sn).")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 15.0)
    }

    func testGroqEmptyApiKeyErrorHandling() {
        var dummyConfig = ConfigManager.shared.config
        dummyConfig.groq_api_key = ""

        let expectation = XCTestExpectation(description: "Groq returns error for missing key")
        Transcriber.shared.transcribeGroq(audioData: Data([0, 1, 2]), config: dummyConfig) { result in
            XCTAssertFalse(result.success)
            XCTAssertNotNil(result.error)
            XCTAssertTrue(result.error!.contains("GROQ_API_KEY"))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)
    }

    func testGeminiEmptyApiKeyErrorHandling() {
        var dummyConfig = ConfigManager.shared.config
        dummyConfig.gemini_api_key = ""

        let expectation = XCTestExpectation(description: "Gemini returns error for missing key")
        Transcriber.shared.transcribeGemini(audioData: Data([0, 1, 2]), config: dummyConfig) { result in
            XCTAssertFalse(result.success)
            XCTAssertNotNil(result.error)
            XCTAssertTrue(result.error!.contains("GEMINI_API_KEY"))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)
    }

    func testAudioRecorderCancel() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared
        _ = recorder.start()
        XCTAssertTrue(recorder.isRecording)
        recorder.cancel()
        XCTAssertFalse(recorder.isRecording)
    }

    func testTextInjectorComplexStrings() {
        let injector = TextInjector.shared
        let original = injector.getClipboard()

        let complex = "🎙️ Multiline\nTab\tSpecial: \"'\\ & <xml> 🚀\nTürkçe: şçöğüı"
        injector.setClipboard(complex)
        XCTAssertEqual(injector.getClipboard(), complex)

        injector.setClipboard(original)
    }

    func testRealGeminiTranscriptionWithSampleAudio() throws {
        let audioData = try liveSpeechSample()
        var cfg = ConfigManager.shared.config
        cfg.gemini_model = "gemini-3.5-flash"
        cfg.language = "tr"
        cfg.gemini_system_prompt = "Konuşulan ses kaydını doğrudan Türkçe olarak yazıya dök."
        guard !cfg.gemini_api_key.isEmpty else {
            throw XCTSkip("Gemini API anahtarı yapılandırılmamış.")
        }

        let expectation = XCTestExpectation(description: "Gemini transcription completes")

        Transcriber.shared.transcribeGemini(audioData: audioData, config: cfg) { result in
            if !result.success, let err = result.error, err.contains("503") || err.contains("429") || err.contains("Resource has been exhausted") || err.contains("over capacity") || err.contains("timed out") || err.contains("quota") || err.contains("connection was lost") || err.contains("Bağlantı hatası") {
                print("Gemini API geçici olarak aşırı yüklü, kotalı veya zaman aşımına uğradı: \(err). Canlı test es geçiliyor.")
                expectation.fulfill()
                return
            }
            XCTAssertTrue(result.success, "Gemini transcription başarılı olmalı: \(result.error ?? "")")
            XCTAssertFalse(result.text.isEmpty, "Metin boş olmamalı.")
            let lower = result.text.lowercased()
            XCTAssertTrue(lower.contains("merhaba") || lower.contains("hello"), "Deşifre metni geçerli bir selamlama içermeli.")
            XCTAssertGreaterThan(result.latency, 0.0)
            print("Canlı Gemini deşifresi tamamlandı (\(result.latency) sn).")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 30.0)
    }

    func testQuietAudioSilenceBoundaryMatchesPCMAndWAV() {
        for (amplitude, silent) in [(Int16(0), true), (23, true), (24, false), (-24, false), (34, false)] {
            var sample = amplitude.littleEndian
            let pcm = withUnsafeBytes(of: &sample) { Data($0) }
            XCTAssertEqual(AudioRecorder.isPCM16Silent(data: pcm), silent)
            XCTAssertEqual(AudioRecorder.isAudioSilent(data: AudioRecorder.finalizeRecordingPCM(pcm)), silent)
        }
    }

    func testAudioRecorderSilenceDetection() {
        // Saf dijital sıfırlardan oluşan veri -> Sessiz OLMALI
        let silentWav = Data(count: 44 + 3200) // 44 byte header + 1600 Int16 zeros
        let isSilentZeros = AudioRecorder.isAudioSilent(data: silentWav)
        XCTAssertTrue(isSilentZeros, "Sıfır genlikli ses sessiz olarak algılanmalıdır.")

        // Eşik üstü genlik örneği
        var loudWav = silentWav
        let loudSample: Int16 = 500
        loudWav.withUnsafeMutableBytes { ptr in
            let samplePtr = ptr.baseAddress!.advanced(by: 44).assumingMemoryBound(to: Int16.self)
            samplePtr[10] = loudSample
        }
        let isSilentLoud = AudioRecorder.isAudioSilent(data: loudWav)
        XCTAssertFalse(isSilentLoud, "Yüksek genlikli ses kaydı sessiz işaretlenmemelidir.")

        // Int16.min örneği abs(Int16) taşmasına yol açmamalı.
        var minimumSampleWav = silentWav
        minimumSampleWav.withUnsafeMutableBytes { ptr in
            let samplePtr = ptr.baseAddress!.advanced(by: 44).assumingMemoryBound(to: Int16.self)
            samplePtr[0] = Int16.min
        }
        XCTAssertFalse(AudioRecorder.isAudioSilent(data: minimumSampleWav), "Tam negatif PCM örneği çökmemeli ve ses olarak algılanmalıdır.")
    }

    func testCompletedSilentRecordingFinalizationIsSeparatedFromSubmission() {
        let silentPCM = Data(count: 3_200)
        let silentWAV = AudioRecorder.finalizeRecordingPCM(silentPCM)
        XCTAssertEqual(silentWAV.count, 44 + silentPCM.count)
        XCTAssertTrue(AudioRecorder.isAudioSilent(data: silentWAV))
        XCTAssertTrue(AudioRecorder.isPCM16Silent(data: silentPCM))
        XCTAssertFalse(AppDelegate.shouldSubmitRecording(silentWAV), "Tamamlanmış dijital sessizlik sağlayıcıya gönderilmemeli.")
        XCTAssertFalse(AppDelegate.shouldSubmitRecording(nil))

        var voicedPCM = silentPCM
        voicedPCM.withUnsafeMutableBytes { buffer in
            buffer.bindMemory(to: Int16.self)[100] = 500
        }
        let voicedWAV = AudioRecorder.finalizeRecordingPCM(voicedPCM)
        XCTAssertTrue(AppDelegate.shouldSubmitRecording(voicedWAV))
    }

    func testLivePCMForwardingPreservesSpeechSilenceSpeechTimeline() {
        let firstSpeech = Data((0..<3_200).map { UInt8(truncatingIfNeeded: $0) })
        let twoSecondsSilence = Data(count: 64_000)
        let secondSpeech = Data((0..<4_800).map { UInt8(truncatingIfNeeded: 255 - $0) })
        let chunks = [firstSpeech, twoSecondsSilence, secondSpeech]
        let forwarded = chunks.map(AppDelegate.livePCMChunkForForwarding)

        XCTAssertEqual(forwarded.count, chunks.count)
        XCTAssertEqual(forwarded.map(\.count), chunks.map(\.count))
        XCTAssertEqual(forwarded.reduce(into: Data()) { $0.append($1) }, chunks.reduce(into: Data()) { $0.append($1) })
        XCTAssertEqual(forwarded[1], twoSecondsSilence, "İki saniyelik sessizlik süresi ve byte'ları canlı akışta korunmalı.")
    }

    func testTriggerKeyOptionHelpers() {
        // Standart tuşlar listesi doğrulaması
        let standardKeys = TriggerKeyOption.standardKeys
        XCTAssertTrue(standardKeys.contains(where: { $0.keyCode == 54 }), "Sağ Command (54) bulunmalı.")
        XCTAssertTrue(standardKeys.contains(where: { $0.keyCode == 58 }), "Sol Option (58) bulunmalı.")
        XCTAssertTrue(standardKeys.contains(where: { $0.keyCode == 61 }), "Sağ Option (61) bulunmalı.")
        XCTAssertTrue(standardKeys.contains(where: { $0.keyCode == 62 }), "Sağ Control (62) bulunmalı.")
        XCTAssertTrue(standardKeys.contains(where: { $0.keyCode == 63 }), "Fn / Globe (63) bulunmalı.")

        // İsim üretimi
        XCTAssertTrue(TriggerKeyOption.name(for: 54).contains("Sağ Command"))
        XCTAssertTrue(TriggerKeyOption.name(for: 58).contains("Sol Option"))
        XCTAssertTrue(TriggerKeyOption.name(for: 61).contains("Sağ Option"))
        XCTAssertTrue(TriggerKeyOption.name(for: 62).contains("Sağ Control"))
        XCTAssertTrue(TriggerKeyOption.name(for: 63).contains("Fn"))
        XCTAssertEqual(TriggerKeyOption.name(for: 122), "F1 Tuşu")
        XCTAssertTrue(TriggerKeyOption.name(for: 999).contains("999"))

        // Kısa isim kontrolü
        XCTAssertEqual(TriggerKeyOption.shortName(for: 54), "Sağ Cmd")
        XCTAssertEqual(TriggerKeyOption.shortName(for: 58), "Sol Option")
        XCTAssertEqual(TriggerKeyOption.shortName(for: 61), "Sağ Option")
        XCTAssertEqual(TriggerKeyOption.shortName(for: 62), "Sağ Ctrl")
        XCTAssertEqual(TriggerKeyOption.shortName(for: 63), "Fn/Globe")
    }

    func testKeyListenerModifierDetection() {
        // Modifier tuşlar
        XCTAssertTrue(KeyListener.isModifier(keyCode: 54)) // Right Cmd
        XCTAssertTrue(KeyListener.isModifier(keyCode: 55)) // Left Cmd
        XCTAssertTrue(KeyListener.isModifier(keyCode: 58)) // Left Option
        XCTAssertTrue(KeyListener.isModifier(keyCode: 61)) // Right Option
        XCTAssertTrue(KeyListener.isModifier(keyCode: 59)) // Left Control
        XCTAssertTrue(KeyListener.isModifier(keyCode: 62)) // Right Control
        XCTAssertTrue(KeyListener.isModifier(keyCode: 63)) // Fn / Globe
        XCTAssertTrue(KeyListener.isModifier(keyCode: 56)) // Left Shift
        XCTAssertTrue(KeyListener.isModifier(keyCode: 60)) // Right Shift

        // Normal tuşlar (modifier olmayan)
        XCTAssertFalse(KeyListener.isModifier(keyCode: 96)) // F5
        XCTAssertFalse(KeyListener.isModifier(keyCode: 49)) // Space
        XCTAssertFalse(KeyListener.isModifier(keyCode: 36)) // Return

        // resetState çökmemeli
        KeyListener.shared.resetState()
    }

    func testGroqConnectionValidation() {
        let expectation = XCTestExpectation(description: "Groq connection test responds")

        // Boş anahtar testi
        Transcriber.shared.testGroqConnection(apiKey: "") { success, message in
            XCTAssertFalse(success)
            XCTAssertTrue(message.contains("Groq API"))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)

        // Canlı anahtar testi (açıkça etkinleştirilirse)
        guard liveSpeechTestsEnabled else { return }
        let liveKey = ConfigManager.shared.config.groq_api_key
        if !liveKey.isEmpty {
            let liveExpectation = XCTestExpectation(description: "Live Groq connection responds")
            Transcriber.shared.testGroqConnection(apiKey: liveKey) { success, message in
                XCTAssertTrue(success, "Groq canlı bağlantı testi başarılı olmalı: \(message)")
                liveExpectation.fulfill()
            }
            wait(for: [liveExpectation], timeout: 6.0)
        }
    }

    func testGeminiConnectionValidation() {
        let expectation = XCTestExpectation(description: "Gemini connection test responds")

        // Boş anahtar testi
        Transcriber.shared.testGeminiConnection(apiKey: "") { success, message in
            XCTAssertFalse(success)
            XCTAssertTrue(message.contains("Gemini API"))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)

        // Canlı anahtar testi (açıkça etkinleştirilirse)
        guard liveSpeechTestsEnabled else { return }
        let liveKey = ConfigManager.shared.config.gemini_api_key
        if !liveKey.isEmpty {
            let liveExpectation = XCTestExpectation(description: "Live Gemini connection responds")
            Transcriber.shared.testGeminiConnection(apiKey: liveKey) { success, message in
                XCTAssertTrue(success, "Gemini canlı bağlantı testi başarılı olmalı: \(message)")
                liveExpectation.fulfill()
            }
            wait(for: [liveExpectation], timeout: 6.0)
        }
    }

    func testConfigTriggerKeyPersistence() {
        let originalKey = ConfigManager.shared.config.trigger_key

        // Tuşu 58 (Sol Option) olarak güncelle
        ConfigManager.shared.update { $0.trigger_key = 58 }
        XCTAssertEqual(ConfigManager.shared.config.trigger_key, 58)

        // Geri orijinaline döndür (54)
        ConfigManager.shared.update { $0.trigger_key = originalKey }
        XCTAssertEqual(ConfigManager.shared.config.trigger_key, originalKey)
    }

    func testSettingsWindowInitialization() {
        let controller = SettingsWindowController.shared
        XCTAssertNotNil(controller.window)
        XCTAssertEqual(controller.window?.title, "Voice Typing - Ayarlar")
        let aboutText = SettingsWindowController.aboutVersionText(bundle: .main)
        XCTAssertTrue(aboutText.contains("Native macOS"))
        XCTAssertFalse(aboutText.contains("Swift 6"))
        controller.refreshPermissionStatuses()
        controller.loadValues()

        // Sekme geçiş kontrolü
        controller.selectTab(index: 1)
        controller.selectTab(index: 2)
        controller.selectTab(index: 0)
    }

    func testSettingsWindowAutoSave() {
        let controller = SettingsWindowController.shared
        controller.loadValues()

        var callbackFired = false
        controller.onConfigUpdated = {
            callbackFired = true
        }

        controller.autoSave(showMessage: true)
        XCTAssertTrue(callbackFired, "autoSave çağrıldığında onConfigUpdated callback'i tetiklenmeli.")

        // Geriye uyumluluk için saveClicked() metodunun sorunsuz çalışmasını test et
        callbackFired = false
        controller.saveClicked()
        XCTAssertTrue(callbackFired, "saveClicked çağrıldığında autoSave üzerinden callback tetiklenmeli.")
    }

    func testSettingsWindowAppleAndGeminiProviderSwitching() {
        let originalProvider = ConfigManager.shared.config.provider
        defer {
            ConfigManager.shared.update { $0.provider = originalProvider }
        }

        let controller = SettingsWindowController.shared

        // 1. Apple Yerel seçimi test
        ConfigManager.shared.update { $0.provider = "apple" }
        controller.loadValues()
        XCTAssertEqual(ConfigManager.shared.config.provider, "apple")

        // 2. Gemini Live seçimi test
        ConfigManager.shared.update {
            $0.provider = "gemini"
            $0.gemini_model = "gemini-3.5-transcribe-live"
        }
        controller.loadValues()
        XCTAssertEqual(ConfigManager.shared.config.provider, "gemini")
        XCTAssertEqual(ConfigManager.shared.config.gemini_model, "gemini-3.5-transcribe-live")

        // 3. Groq Whisper seçimi test
        ConfigManager.shared.update {
            $0.provider = "groq"
            $0.groq_model = "whisper-large-v3"
        }
        controller.loadValues()
        XCTAssertEqual(ConfigManager.shared.config.provider, "groq")

        // 4. autoSave testi
        var updated = false
        controller.onConfigUpdated = { updated = true }
        controller.autoSave(showMessage: false)
        XCTAssertTrue(updated)
    }

    func testCapsLockAndModifierDetection() {
        // Caps Lock (57) modifier listesinde olmalı
        XCTAssertTrue(KeyListener.isModifier(keyCode: 57), "Caps Lock (57) modifier olarak algılanmalı.")
        // Standart tuşlar
        XCTAssertTrue(KeyListener.isModifier(keyCode: 54)) // Right Cmd
        XCTAssertTrue(KeyListener.isModifier(keyCode: 63)) // Fn / Globe
        XCTAssertFalse(KeyListener.isModifier(keyCode: 96)) // F5
    }

    func testGroqModelsDoNotContainTurbo() {
        let models = ConfigManager.availableGroqModels
        XCTAssertFalse(models.contains(where: { $0.id.contains("turbo") }), "whisper-large-v3-turbo modellerden tamamen kaldırılmış olmalıdır.")
        XCTAssertTrue(models.contains(where: { $0.id == "whisper-large-v3" }), "whisper-large-v3 standart model olmalıdır.")
        XCTAssertEqual(ConfigManager.shared.config.groq_model, "whisper-large-v3", "Varsayılan Groq modeli whisper-large-v3 olmalıdır.")
    }

    func testRecordingHUDStateTransitions() {
        let hud = RecordingHUD.shared
        XCTAssertNotNil(hud)

        // 1. Idle / Dismiss
        hud.dismiss(animated: false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .idle)

        // 2. Recording
        hud.showRecording()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        XCTAssertEqual(hud.currentState, .recording)
        XCTAssertTrue(hud.isVisible)

        // 3. Transcribing
        hud.showTranscribing()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        XCTAssertEqual(hud.currentState, .transcribing)
        XCTAssertTrue(hud.isVisible)

        // 4. Success
        hud.showSuccess(text: "Yapıştırıldı", autoDismissDelay: 0.1)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .success)

        // 5. Otomatik kapanma
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        XCTAssertEqual(hud.currentState, .idle)

        // 6. Error durumu
        hud.showError(message: "Test Hatası", autoDismissDelay: 0.1)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .error("Test Hatası"))
        XCTAssertTrue(hud.isVisible, "Hata HUD'si önceki bir HUD durumu olmadan da görünmelidir.")

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        XCTAssertEqual(hud.currentState, .idle)

        // 7. Konuşma olmaması teknik hata değil, kullanıcıya bilgi olarak gösterilmeli
        hud.showNotice(message: "Ses algılanmadı", autoDismissDelay: 0.1)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .notice("Ses algılanmadı"))
        XCTAssertTrue(hud.isVisible)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        XCTAssertEqual(hud.currentState, .idle)
    }

    func testFloatingHUDPanelFocusProperties() {
        let panel = FloatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 216, height: 46),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Odak (focus) çalamayacağını garanti et
        XCTAssertFalse(panel.canBecomeKey, "Floating HUD asla klavye odağı (key window) alamaz.")
        XCTAssertFalse(panel.canBecomeMain, "Floating HUD asla ana pencere (main window) olamaz.")
    }

    func testRecordingHUDRapidRetriggerDuringDismiss() {
        let hud = RecordingHUD.shared
        // HUD'ı başarı durumuna geçir ve kapatma animasyonunu başlat
        hud.showSuccess(text: "Yapıştırıldı", autoDismissDelay: 0.05)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))

        // Dismiss animasyonu sürerken kullanıcı aniden tekrar tetikleyici tuşa basarsa:
        hud.showRecording()
        XCTAssertEqual(hud.currentState, .recording)

        // Dismiss animasyonunun tamamlanma süresini bekle (0.20s + margin)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.30))

        // Önceki dismiss animasyonu bittiğinde yeni kaydı kapatmamış olmalıdır!
        XCTAssertEqual(hud.currentState, .recording, "Kullanıcı konuşurken HUD kapanmamış olmalı.")
        XCTAssertTrue(hud.isVisible, "Kullanıcı konuşurken HUD görünür kalmalı.")

        hud.dismiss(animated: false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .idle)
    }

    func testGeminiLiveModelConfiguration() {
        // 1. Varsayılan Gemini modeli gemini-3.5-transcribe-live olmalıdır
        XCTAssertEqual(AppConfig.defaultConfig.gemini_model, "gemini-3.5-transcribe-live")

        // 2. Modeller listesinin ilk öğesi gemini-3.5-transcribe-live olmalıdır
        let firstModel = ConfigManager.availableGeminiModels.first
        XCTAssertEqual(firstModel?.id, "gemini-3.5-transcribe-live")
        XCTAssertTrue(firstModel?.name.contains("Live") == true || firstModel?.name.contains("Canlı") == true)

        // 3. gemini-3.5-transcribe (REST) seçeneği de mevcut olmalıdır
        let restModel = ConfigManager.availableGeminiModels.first(where: { $0.id == "gemini-3.5-transcribe" })
        XCTAssertNotNil(restModel)

        // 4. LaTeX ($) yasağı kontrolü
        for model in ConfigManager.availableGeminiModels {
            XCTAssertFalse(model.price.contains("$"))
            XCTAssertFalse(model.name.contains("$"))
            XCTAssertFalse(model.speed.contains("$"))
        }
    }

    func testWavHeaderGeneration() {
        let dummyPCM = Data(repeating: 0x20, count: 3200) // 100ms
        let wav = AudioRecorder.createWavData(pcmData: dummyPCM, sampleRate: 16000, channels: 1, bitDepth: 16)
        XCTAssertEqual(wav.count, 44 + 3200)

        let riff = String(data: wav.subdata(in: 0..<4), encoding: .ascii)
        XCTAssertEqual(riff, "RIFF")

        let wave = String(data: wav.subdata(in: 8..<12), encoding: .ascii)
        XCTAssertEqual(wave, "WAVE")

        let fmt = String(data: wav.subdata(in: 12..<16), encoding: .ascii)
        XCTAssertEqual(fmt, "fmt ")

        let dataTag = String(data: wav.subdata(in: 36..<40), encoding: .ascii)
        XCTAssertEqual(dataTag, "data")
    }

    func testAudioRecorderRealtimeChunkStreaming() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared
        let callbackLock = NSLock()
        var deliveredPCM = Data()
        var deliveredSizes: [Int] = []
        let started = recorder.start { chunk in
            callbackLock.lock()
            deliveredPCM.append(chunk)
            deliveredSizes.append(chunk.count)
            callbackLock.unlock()
        }
        XCTAssertTrue(started)
        XCTAssertTrue(recorder.isRecording)

        Thread.sleep(forTimeInterval: 0.35)

        let (data, duration) = recorder.stop()
        callbackLock.lock()
        let callbackPCM = deliveredPCM
        let callbackSizes = deliveredSizes
        callbackLock.unlock()

        XCTAssertFalse(recorder.isRecording)
        XCTAssertGreaterThan(duration, 0.25)
        XCTAssertNotNil(data)
        XCTAssertGreaterThanOrEqual(data?.count ?? 0, 44)
        if let data = data {
            XCTAssertEqual(callbackPCM, Data(data.dropFirst(44)), "Callback byte sırası final WAV PCM sırasıyla aynı olmalı.")
            XCTAssertEqual(callbackSizes.first, AudioRecorder.initialStreamingChunkByteCount)
            XCTAssertTrue(
                callbackSizes.dropFirst().dropLast().allSatisfy { $0 == AudioRecorder.streamingChunkByteCount }
            )
            XCTAssertLessThanOrEqual(callbackSizes.last ?? 0, AudioRecorder.streamingChunkByteCount)
        }
    }

    func testRecordingHUDInterimText() {
        let hud = RecordingHUD.shared
        hud.showRecording()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .recording)

        hud.updateInterimText("Canlı ara metin önizlemesi")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .recording)

        // transcribing durumuna geçişte mevcut metin korunmalı
        hud.showTranscribing()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .transcribing)

        // transcribing durumundayken de ara metin güncellenebilmeli (son kelimelerin ekranda akması)
        hud.updateInterimText("Canlı ara metin önizlemesi tamamlandı")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .transcribing)

        // Başarı durumunda kapsül genişliği sıfırlanmalı
        hud.showSuccess(text: "Yapıştırıldı")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .success)

        hud.dismiss(animated: false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(hud.currentState, .idle)
    }

    func testGeminiLiveEmptyApiKeyHandling() {
        var dummyConfig = ConfigManager.shared.config
        dummyConfig.gemini_api_key = ""
        dummyConfig.gemini_model = "gemini-3.5-transcribe-live"

        let expectation = XCTestExpectation(description: "Live session completes with error when API key is empty")
        let session = Transcriber.shared.startLiveGeminiSession(config: dummyConfig, onInterim: nil) { result in
            XCTAssertFalse(result.success)
            XCTAssertNotNil(result.error)
            XCTAssertTrue(result.error!.contains("GEMINI_API_KEY"))
            expectation.fulfill()
        }
        XCTAssertNil(session)
        wait(for: [expectation], timeout: 2.0)
    }

    func testRealGeminiLiveStreamingWithSampleAudio() throws {
        let audioData = try liveSpeechSample()
        var cfg = ConfigManager.shared.config
        cfg.gemini_model = "gemini-3.5-transcribe-live"
        guard !cfg.gemini_api_key.isEmpty else {
            throw XCTSkip("Gemini API anahtarı yapılandırılmamış.")
        }

        let expectation = XCTestExpectation(description: "Gemini Live WebSocket transcription completes")

        Transcriber.shared.transcribeGeminiLive(audioData: audioData, config: cfg) { result in
            if !result.success, let err = result.error, err.contains("503") || err.contains("429") || err.contains("Resource has been exhausted") || err.contains("over capacity") || err.contains("quota") || err.contains("exceeded") || err.contains("Socket is not connected") || err.contains("timed out") {
                print("Gemini Live API geçici olarak kotalı veya sunucu meşgul: \(err). Canlı test es geçiliyor.")
                expectation.fulfill()
                return
            }
            XCTAssertTrue(result.success, "Gemini Live transcription başarılı olmalı: \(result.error ?? "")")
            XCTAssertFalse(result.text.isEmpty, "Deşifre metni boş olmamalı.")
            XCTAssertTrue(result.text.lowercased().contains("merhaba"), "Deşifre metni 'merhaba' içermeli.")
            XCTAssertGreaterThan(result.latency, 0.0)
            print("Canlı Gemini akışı tamamlandı (\(result.latency) sn).")
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 20.0)
    }

    func testRealGeminiLiveStreamingSimulatedRealTime() throws {
        let audioData = try liveSpeechSample()
        var cfg = ConfigManager.shared.config
        cfg.gemini_model = "gemini-3.5-transcribe-live"
        guard !cfg.gemini_api_key.isEmpty else { throw XCTSkip("Gemini API anahtarı yapılandırılmamış.") }

        let pcmData: Data
        if audioData.count > 44, String(data: audioData.prefix(4), encoding: .ascii) == "RIFF" {
            pcmData = audioData.subdata(in: 44..<audioData.count)
        } else {
            pcmData = audioData
        }

        let expectation = XCTestExpectation(description: "Simulated real-time streaming completes")
        var interimCount = 0

        guard let session = Transcriber.shared.startLiveGeminiSession(
            config: cfg,
            onInterim: { text in
                interimCount += 1
            },
            completion: { result in
                if !result.success, let err = result.error, err.contains("503") || err.contains("429") || err.contains("Resource has been exhausted") || err.contains("over capacity") || err.contains("quota") || err.contains("exceeded") || err.contains("Socket is not connected") || err.contains("timed out") {
                    print("Gemini Live API kotalı: \(err). Test es geçiliyor.")
                    expectation.fulfill()
                    return
                }
                XCTAssertTrue(result.success, "Gerçek zamanlı akış başarılı olmalı: \(result.error ?? "")")
                XCTAssertFalse(result.text.isEmpty)
                XCTAssertTrue(result.text.lowercased().contains("merhaba"))
                expectation.fulfill()
            }
        ) else {
            XCTFail("Canlı oturum başlatılamadı.")
            return
        }

        // Parçaları 25ms aralıklarla gerçek zamanlı simüle ederek gönder
        DispatchQueue.global().async {
            let chunkSize = 3200
            var offset = 0
            while offset < pcmData.count {
                let end = min(offset + chunkSize, pcmData.count)
                let chunk = pcmData.subdata(in: offset..<end)
                session.sendAudioChunk(chunk)
                offset = end
                usleep(25_000) // 25ms
            }
            session.finishAudio()
        }

        wait(for: [expectation], timeout: 25.0)
    }

    func testGeminiLiveReconcileTranscriptionText() {
        // Durum 1: Interim, birikmiş metnin tamamını ve son 1-2 kelimeyi içeriyor
        let t1 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Bugün toplantı saat",
            interim: "Bugün toplantı saat üçte olacak"
        )
        XCTAssertEqual(t1, "Bugün toplantı saat üçte olacak", "Interim'deki son kelimeler korunmalı.")

        // Durum 2: Interim yalnızca son eklenen delta kelimeleri içeriyor
        let t2 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Bugün toplantı saat",
            interim: "üçte olacak"
        )
        XCTAssertEqual(t2, "Bugün toplantı saat üçte olacak", "Delta kelimeler sonuna eklenmeli.")

        // Durum 3: Birikmiş metin zaten interim'i içeriyor (tekrar etmeme kontrolü)
        let t3 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Bugün toplantı saat üçte olacak",
            interim: "üçte olacak"
        )
        XCTAssertEqual(t3, "Bugün toplantı saat üçte olacak", "Mevcut son kelimeler yinelenmemeli.")

        // Durum 4: Birikmiş boş, interim dolu
        let t4 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "",
            interim: "Merhaba dünya"
        )
        XCTAssertEqual(t4, "Merhaba dünya")

        // Durum 5: Birikmiş dolu, interim boş
        let t5 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Merhaba dünya",
            interim: ""
        )
        XCTAssertEqual(t5, "Merhaba dünya")

        // Durum 6: Boş / sessizlik etiketleri filtrelenmeli
        let t6 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "[blank_audio]",
            interim: ""
        )
        XCTAssertEqual(t6, "")

        // Durum 7: Kullanıcının bildirdiği hata senaryosu (ara interim daha kısa kalmış ve birikmiş cümlenin alt kümesi)
        let t7 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel.",
            interim: "Sen harika bir insansın. Seni çok seviyorum. Çok"
        )
        XCTAssertEqual(
            t7,
            "Sen harika bir insansın. Seni çok seviyorum. Çok güzel.",
            "Daha kısa kalan ara interim asla tamamlanmış cümlenin sonuna yinelenerek eklenmemeli!"
        )

        // Durum 8: Kelime örtüşmesi (overlap) birleştirme kontrolü
        let t8 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Sen harika bir insansın.",
            interim: "insansın seni çok seviyorum"
        )
        XCTAssertEqual(
            t8,
            "Sen harika bir insansın. seni çok seviyorum",
            "Örtüşen kelimeler mükerrer eklenmeden akıcı birleştirilmeli."
        )

        // Durum 9: Kullanıcının gerçek WebSocket canlı akış senaryosu:
        // Birikmiş metin tam noktalı ("Sen harika bir insansın. Seni çok seviyorum. Çok güzel."),
        // Interim metin noktalama işaretsiz ham metin ("sen harika bir insansın seni çok seviyorum çok")
        let t9 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel.",
            interim: "sen harika bir insansın seni çok seviyorum çok"
        )
        XCTAssertEqual(
            t9,
            "Sen harika bir insansın. Seni çok seviyorum. Çok güzel.",
            "Noktalama işaretsiz ara interim asla tamamlanmış noktalı cümlenin sonuna mükerrer eklenmemeli!"
        )

        // Durum 10: Kümülatif inputTranscription parçaları (noktalama veya büyük/küçük harf farkı olsa bile)
        let t10 = LiveGeminiStreamSession.reconcileTranscriptionText(
            accumulated: "Sen harika bir insansın.",
            interim: "Sen harika bir insansın, seni çok seviyorum."
        )
        XCTAssertEqual(
            t10,
            "Sen harika bir insansın, seni çok seviyorum.",
            "Kümülatif güncellemeler baştaki cümleyi yinelememeli, güncel halini almalı."
        )
    }

    func testStreamingTranscriptAccumulatorPreservesPauseResetContinuationExactlyOnce() {
        var accumulator = StreamingTranscriptAccumulator()

        accumulator.receivePartial("Birinci ifade tamamlandı")
        accumulator.receivePartial("Birinci ifade")
        XCTAssertEqual(accumulator.text, "Birinci ifade tamamlandı", "Daha kısa partial önceki metni silemez.")

        accumulator.receivePartial("ikinci ifade başladı")
        XCTAssertEqual(accumulator.text, "Birinci ifade tamamlandı ikinci ifade başladı")

        accumulator.receivePartial("ikinci ifade başladı")
        accumulator.receivePartial("ikinci ifade başladı ve bitti")
        XCTAssertEqual(
            accumulator.text,
            "Birinci ifade tamamlandı ikinci ifade başladı ve bitti",
            "Pause sonrası sıfırlanan partial devamı tam bir kez eklenmeli."
        )
    }

    func testStreamingTranscriptAccumulatorReplacesUnstableSuffixWithoutDuplication() {
        var accumulator = StreamingTranscriptAccumulator()
        accumulator.receivePartial("Yarın toplantıyı saat üçte yapalım")
        accumulator.receivePartial("Yarın toplantıyı saat dörtte yapalım")

        XCTAssertEqual(accumulator.text, "Yarın toplantıyı saat dörtte yapalım")
        XCTAssertFalse(accumulator.text.contains("üçte yapalım Yarın"))
    }

    func testStreamingTranscriptAccumulatorUsesOverlapAndTimedCorrections() {
        var overlapAccumulator = StreamingTranscriptAccumulator()
        overlapAccumulator.receivePartial("Bugün toplantı saat")
        overlapAccumulator.receivePartial("saat üçte olacak")
        XCTAssertEqual(overlapAccumulator.text, "Bugün toplantı saat üçte olacak")

        var timedAccumulator = StreamingTranscriptAccumulator()
        timedAccumulator.receivePartial(
            "kırmızı elma",
            segments: [TimedTranscriptSegment(startTime: 0, duration: 0.8, text: "kırmızı elma")]
        )
        timedAccumulator.receivePartial(
            "yeşil elma",
            segments: [TimedTranscriptSegment(startTime: 0.02, duration: 0.82, text: "yeşil elma")]
        )
        XCTAssertEqual(timedAccumulator.text, "yeşil elma", "Aynı zaman aralığındaki kökten düzeltme eski hipotezi değiştirmeli.")

        timedAccumulator.receivePartial(
            "ikinci ifade",
            segments: [TimedTranscriptSegment(startTime: 2.0, duration: 0.7, text: "ikinci ifade")]
        )
        XCTAssertEqual(timedAccumulator.text, "yeşil elma ikinci ifade")

        var segmentFallback = StreamingTranscriptAccumulator()
        segmentFallback.receivePartial(
            "",
            segments: [TimedTranscriptSegment(startTime: 0, duration: 0.5, text: "segment metni")]
        )
        XCTAssertEqual(segmentFallback.text, "segment metni")
    }

    func testStreamingTranscriptAccumulatorKeepsGeminiCommittedTextAndPendingTail() {
        var accumulator = StreamingTranscriptAccumulator()
        accumulator.receiveFinal("Birinci ifade")
        accumulator.receivePartial("ikinci ifade")
        XCTAssertEqual(accumulator.committedText, "Birinci ifade")
        XCTAssertEqual(accumulator.text, "Birinci ifade ikinci ifade", "Interim önizleme committed içeriği korumalı.")

        accumulator.receiveFinal("ikinci ifade")
        XCTAssertEqual(accumulator.text, "Birinci ifade ikinci ifade")

        var pendingTail = StreamingTranscriptAccumulator()
        pendingTail.receivePartial("Merhaba dünya devam ediyor")
        pendingTail.receiveFinal("Merhaba dünya")
        XCTAssertEqual(pendingTail.committedText, "Merhaba dünya")
        XCTAssertEqual(pendingTail.activeText, "devam ediyor")
        XCTAssertEqual(pendingTail.text, "Merhaba dünya devam ediyor", "Son unpromoted interim kuyruğu final çıktıda kaybolmamalı.")
    }

    func testStreamingTranscriptReconcilerCumulativeCorrectionDoesNotDuplicateSentence() {
        XCTAssertEqual(
            StreamingTranscriptReconciler.merge(
                existing: "The quick brown fox jumps",
                incoming: "The quick brown fox jumped"
            ),
            "The quick brown fox jumped"
        )
    }

    func testGeminiLiveDeduplicateRepeatedPhrases() {
        // Test 1: Kullanıcının bildirdiği tam duplicate metin (8 kelimelik kuyruk tekrarı)
        let input1 = "Sen harika bir insansın. Seni çok seviyorum. Çok güzel. Sen harika bir insansın. Seni çok seviyorum. Çok"
        let dedup1 = LiveGeminiStreamSession.deduplicateRepeatedPhrases(input1)
        XCTAssertEqual(
            dedup1,
            "Sen harika bir insansın. Seni çok seviyorum. Çok güzel.",
            "Kullanıcının karşılaştığı mükerrer son eklenme hatasız ayıklanmalı."
        )

        // Test 2: Birebir ardışık tekrarlanan tam cümle
        let input2 = "Bugün hava çok güzel. Bugün hava çok güzel."
        let dedup2 = LiveGeminiStreamSession.deduplicateRepeatedPhrases(input2)
        XCTAssertEqual(dedup2, "Bugün hava çok güzel.", "Tam cümle tekrarı teke indirilmeli.")

        // Test 3: Cümle içinde ardışık 3 kelimelik tekrar
        let input3 = "Toplantı yarın saat üçte olacak toplantı yarın saat üçte olacak diye konuştuk."
        let dedup3 = LiveGeminiStreamSession.deduplicateRepeatedPhrases(input3)
        XCTAssertEqual(dedup3, "Toplantı yarın saat üçte olacak diye konuştuk.")

        // Test 4: Doğal Türkçe ikilemeler (1 kelime tekrarları) KORUNMALI
        let input4 = "Evet evet, çok çok teşekkür ederim."
        let dedup4 = LiveGeminiStreamSession.deduplicateRepeatedPhrases(input4)
        XCTAssertEqual(dedup4, "Evet evet, çok çok teşekkür ederim.", "Evet evet ve çok çok gibi doğal ikilemeler korunmalı.")

        // Test 5: Normal akıcı cümle (tekrarsız) bozulmamalı
        let input5 = "Yarın sabah erkenden buluşup projeyi teslim edeceğiz."
        let dedup5 = LiveGeminiStreamSession.deduplicateRepeatedPhrases(input5)
        XCTAssertEqual(dedup5, input5)
    }

    func testGeminiLiveIsCoveredHelper() {
        // Alt küme kontrolü
        XCTAssertTrue(LiveGeminiStreamSession.isCovered(
            subText: "sen harika bir insansın seni çok seviyorum çok",
            in: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel."
        ))

        XCTAssertTrue(LiveGeminiStreamSession.isCovered(
            subText: "Seni çok seviyorum",
            in: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel."
        ))

        XCTAssertFalse(LiveGeminiStreamSession.isCovered(
            subText: "Yarın buluşalım",
            in: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel."
        ))

        XCTAssertFalse(LiveGeminiStreamSession.isCovered(
            subText: "Çok güzel canım",
            in: "Sen harika bir insansın. Seni çok seviyorum. Çok güzel."
        ))
    }

    func testRealGeminiLiveUserPhraseNoDuplication() throws {
        let audioData = try liveSpeechSample()
        var cfg = ConfigManager.shared.config
        cfg.gemini_model = "gemini-3.5-transcribe-live"
        guard !cfg.gemini_api_key.isEmpty else { throw XCTSkip("Gemini API anahtarı yapılandırılmamış.") }

        let pcmData: Data
        if audioData.count > 44, String(data: audioData.prefix(4), encoding: .ascii) == "RIFF" {
            pcmData = audioData.subdata(in: 44..<audioData.count)
        } else {
            pcmData = audioData
        }

        let expectation = XCTestExpectation(description: "User phrase live transcription completes with zero duplicates")

        guard let session = Transcriber.shared.startLiveGeminiSession(
            config: cfg,
            onInterim: { text in },
            completion: { result in
                if !result.success, let err = result.error, err.contains("503") || err.contains("429") || err.contains("quota") || err.contains("exceeded") {
                    expectation.fulfill()
                    return
                }
                XCTAssertTrue(result.success)
                // Asla mükerrer cümle içermemeli
                let lower = result.text.lowercased()
                let countHarika = lower.components(separatedBy: "harika").count - 1
                XCTAssertLessThanOrEqual(countHarika, 1, "Cümle asla 2 kez yinelenmemeli!")
                expectation.fulfill()
            }
        ) else {
            XCTFail("Canlı oturum başlatılamadı.")
            return
        }

        // Parçaları 80ms aralıklarla gerçek konuşma hızında akıt
        DispatchQueue.global().async {
            let chunkSize = 3200
            var offset = 0
            while offset < pcmData.count {
                let end = min(offset + chunkSize, pcmData.count)
                let chunk = pcmData.subdata(in: offset..<end)
                session.sendAudioChunk(chunk)
                offset = end
                usleep(80_000)
            }
            session.finishAudio()
        }

        wait(for: [expectation], timeout: 20.0)
    }

    // =========================================================================
    // YENİ KULLANICI DENEYİMİ (UX) BİRİM TESTLERİ
    // =========================================================================

    func testTextPolisherFillerWordsRemoval() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = true

        // 1. Türkçe duraksama ve cümle başı dolgu temizliği
        let input1 = "Şey, bugün hava çok güzel ııı gerçekten."
        let result1 = polisher.polish(text: input1, config: config)
        XCTAssertEqual(result1, "Bugün hava çok güzel gerçekten.")

        // 2. Cümle ortası ve ses uzatmaları
        let input2 = "Yarın eee toplantı var hımm saat onda."
        let result2 = polisher.polish(text: input2, config: config)
        XCTAssertEqual(result2, "Yarın toplantı var saat onda.")

        // 3. İngilizce duraksama sesleri
        let input3 = "Um, this is uh a test ah really."
        let result3 = polisher.polish(text: input3, config: config)
        XCTAssertEqual(result3, "This is a test really.")

        // 4. Dolgu temizleme kapalıyken metin korunmalı
        config.remove_filler_words = false
        let result4 = polisher.polish(text: input1, config: config)
        XCTAssertTrue(result4.contains("Şey") || result4.contains("şey"))
    }

    func testTextPolisherCustomVocabulary() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = false
        config.custom_vocabulary = "Kubernetes, PostgreSQL, Next.js, SPM"

        let raw = "Projeyi kubernetes ve postgresql ile deploy edip next.js frontendi spm ile bağladık."
        let polished = polisher.polish(text: raw, config: config)

        XCTAssertTrue(polished.contains("Kubernetes"), "Özel sözlük terimi 'Kubernetes' doğru büyük harfle yazılmalı.")
        XCTAssertTrue(polished.contains("PostgreSQL"), "Özel sözlük terimi 'PostgreSQL' doğru yazılmalı.")
        XCTAssertTrue(polished.contains("Next.js"), "Özel sözlük terimi 'Next.js' doğru yazılmalı.")
        XCTAssertTrue(polished.contains("SPM"), "Özel sözlük terimi 'SPM' büyük harfle yazılmalı.")
    }

    func testTextPolisherNaturalPreservation() {
        let polisher = TextPolisher.shared
        let config = AppConfig.defaultConfig

        // Cihaz içi katı regex biçimlendirme kaldırıldı; kullanıcının orijinal ifadesi doğal tutulur
        let input = "toplantı saat üçe ertelendi lütfen belgeleri hazırlayın"
        let result = polisher.polish(text: input, config: config)
        XCTAssertEqual(result, "Toplantı saat üçe ertelendi lütfen belgeleri hazırlayın")

        // Boşluk ve temel noktalama temizliği
        let noisyInput = "  merhaba   dünya  !  "
        let noisyResult = polisher.polish(text: noisyInput, config: config)
        XCTAssertEqual(noisyResult, "Merhaba dünya!")
    }

    func testTextPolisherSemanticTranscribe() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = true

        // 1. Kekeleme eleme testi
        let stutterInput = "ben ben şey yarın yarın gidecektim"
        let stutterResult = polisher.polish(text: stutterInput, config: config)
        XCTAssertEqual(stutterResult, "Ben yarın gidecektim")

        // 2. Akıllı soru işareti testi
        let questionInput = "yarın toplantı saat kaçta acaba"
        let questionResult = polisher.polish(text: questionInput, config: config)
        XCTAssertEqual(questionResult, "Yarın toplantı saat kaçta acaba?")

        // 3. CLI ve kod komut tespiti
        let cliInput = "terminalde npm run test çalıştırır mısın"
        let cliResult = polisher.polish(text: cliInput, config: config)
        XCTAssertEqual(cliResult, "Terminalde `npm run test` çalıştırır mısın?")
    }

    func testTextPolisherPreservesMeaningfulWords() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = true
        config.enable_app_profiles = false

        // "şey" belirleyiciden sonra isimdir; silinmemeli
        XCTAssertEqual(polisher.polish(text: "Sana bir şey söyleyeceğim.", config: config), "Sana bir şey söyleyeceğim.")
        XCTAssertEqual(polisher.polish(text: "Her şey yolunda.", config: config), "Her şey yolunda.")
        XCTAssertEqual(polisher.polish(text: "Şeyi masaya koy.", config: config), "Şeyi masaya koy.")
        XCTAssertEqual(polisher.polish(text: "Bazı şeyler değişti.", config: config), "Bazı şeyler değişti.")

        // Türkçe ikilemeler kekeleme değildir
        XCTAssertEqual(polisher.polish(text: "Dosyaları tek tek kontrol et.", config: config), "Dosyaları tek tek kontrol et.")
        XCTAssertEqual(polisher.polish(text: "Yavaş yavaş öğreniyorum.", config: config), "Yavaş yavaş öğreniyorum.")
        XCTAssertEqual(polisher.polish(text: "Koşa koşa geldim.", config: config), "Koşa koşa geldim.")
        XCTAssertEqual(polisher.polish(text: "Bu çok çok güzel.", config: config), "Bu çok çok güzel.")

        // İngilizce gerçek kelimeler dolgu sayılmamalı
        XCTAssertEqual(polisher.polish(text: "I like this idea.", config: config), "I like this idea.")
        XCTAssertEqual(polisher.polish(text: "Well done, tell him.", config: config), "Well done, tell him.")
        XCTAssertEqual(polisher.polish(text: "Do you know the way?", config: config), "Do you know the way?")
        XCTAssertEqual(polisher.polish(text: "Er geç gelecek.", config: config), "Er geç gelecek.")
        XCTAssertEqual(polisher.polish(text: "Hani bana söz vermiştin.", config: config), "Hani bana söz vermiştin.")
    }

    func testTextPolisherQuestionHeuristic() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = false
        config.enable_app_profiles = false

        XCTAssertEqual(polisher.polish(text: "geliyor musun", config: config), "geliyor musun?")
        XCTAssertEqual(polisher.polish(text: "ne zaman gideceğiz", config: config), "ne zaman gideceğiz?")
        XCTAssertEqual(polisher.polish(text: "nasıl gidiyor", config: config), "nasıl gidiyor?")
        XCTAssertEqual(polisher.polish(text: "neden geldiğini biliyorum", config: config), "neden geldiğini biliyorum")
        XCTAssertEqual(polisher.polish(text: "kim olduğunu bilmiyorum", config: config), "kim olduğunu bilmiyorum")
        XCTAssertEqual(polisher.polish(text: "nasıl yapılacağını anlattım", config: config), "nasıl yapılacağını anlattım")
        // Yalnızca son cümle değerlendirilir
        XCTAssertEqual(polisher.polish(text: "Bu nasıl oldu? Sonra eve gittik", config: config), "Bu nasıl oldu? Sonra eve gittik")
    }

    func testGeminiSystemPromptConfiguration() {
        var config = AppConfig.defaultConfig
        XCTAssertFalse(config.gemini_system_prompt.isEmpty)
        XCTAssertEqual(config.gemini_system_prompt, AppConfig.defaultGeminiSystemPrompt)

        // Özel prompt atama ve doğrulama
        config.gemini_system_prompt = "Sen bir yazılımcısın. Deşifre edilen teknik terimleri aynen koru."
        let data = try? JSONEncoder().encode(config)
        XCTAssertNotNil(data)
        if let data = data {
            let decoded = try? JSONDecoder().decode(AppConfig.self, from: data)
            XCTAssertEqual(decoded?.gemini_system_prompt, "Sen bir yazılımcısın. Deşifre edilen teknik terimleri aynen koru.")
        }
    }

    func testDictationHistoryManager() {
        let manager = DictationHistoryManager.shared
        manager.clear()
        XCTAssertEqual(manager.getEntries().count, 0)

        // 1. Giriş ekleme
        manager.addEntry(text: "Test dikte metni 1", provider: "gemini", model: "gemini-3.5-transcribe-live")
        manager.addEntry(text: "Test dikte metni 2", provider: "groq", model: "whisper-large-v3")

        let entries = manager.getEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.text, "Test dikte metni 2")
        XCTAssertTrue(entries.first?.menuTitle.contains("Test dikte metni 2") ?? false)

        // 2. Maksimum 15 sınırlandırması testi
        for i in 3...20 {
            manager.addEntry(text: "Dikte no \(i)", provider: "gemini", model: "live")
        }
        let cappedEntries = manager.getEntries()
        XCTAssertEqual(cappedEntries.count, 15, "Geçmiş en fazla 15 girdi ile sınırlandırılmalıdır.")

        // 3. Panoya kopyalama testi
        if let first = cappedEntries.first {
            manager.copyToClipboard(entry: first)
            let pbString = NSPasteboard.general.string(forType: .string)
            XCTAssertEqual(pbString, first.text)
        }

        // 4. Temizleme
        manager.clear()
        XCTAssertEqual(manager.getEntries().count, 0)
    }

    func testNewConfigDefaultsAndPersistence() {
        var config = AppConfig.defaultConfig
        XCTAssertTrue(config.haptic_feedback)
        XCTAssertTrue(config.remove_filler_words)
        XCTAssertEqual(config.dictation_mode, "direct")
        XCTAssertTrue(config.save_history)
        XCTAssertEqual(config.custom_vocabulary, "")

        // Ayar güncelleme
        config.custom_vocabulary = "Swift, macOS, SwiftUI"
        config.dictation_mode = "formal"
        config.haptic_feedback = false
        config.remove_filler_words = false
        config.save_history = false

        let data = try? JSONEncoder().encode(config)
        XCTAssertNotNil(data)
        if let data = data {
            let decoded = try? JSONDecoder().decode(AppConfig.self, from: data)
            XCTAssertNotNil(decoded)
            XCTAssertEqual(decoded?.custom_vocabulary, "Swift, macOS, SwiftUI")
            XCTAssertEqual(decoded?.dictation_mode, "formal")
            XCTAssertFalse(decoded?.haptic_feedback ?? true)
            XCTAssertFalse(decoded?.remove_filler_words ?? true)
            XCTAssertFalse(decoded?.save_history ?? true)
        }
    }

    func testSupportsSystemPromptHelper() {
        XCTAssertFalse(ConfigManager.supportsSystemPrompt(model: "gemini-3.5-transcribe-live"))
        XCTAssertFalse(ConfigManager.supportsSystemPrompt(model: "gemini-3.5-transcribe"))
        XCTAssertFalse(ConfigManager.supportsSystemPrompt(model: "whisper-large-v3"))
        XCTAssertTrue(ConfigManager.supportsSystemPrompt(model: "gemini-3.6-flash"))
        XCTAssertTrue(ConfigManager.supportsSystemPrompt(model: "gemini-3.5-flash"))
        XCTAssertTrue(ConfigManager.supportsSystemPrompt(model: "gemini-3.5-flash-lite"))
    }

    func testTargetContextStructureAndEquality() {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? ProcessInfo.processInfo.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)

        let ctx1 = TargetContext(
            pid: pid,
            bundleIdentifier: "com.voicetyping.test",
            appName: "TestApp",
            runningApp: app,
            element: appEl,
            window: nil,
            role: "AXTextField"
        )

        let ctx2 = TargetContext(
            pid: pid,
            bundleIdentifier: "com.voicetyping.test",
            appName: "TestApp",
            runningApp: app,
            element: appEl,
            window: nil,
            role: "AXTextField"
        )

        XCTAssertEqual(ctx1, ctx2, "Aynı PID, bundleID ve elemente sahip TargetContext nesneleri eşit olmalıdır.")
        XCTAssertEqual(ctx1.pid, pid)
        XCTAssertEqual(ctx1.role, "AXTextField")
    }

    func testTargetInputManagerCaptureOrFallback() {
        let manager = TargetInputManager.shared
        // captureTargetContext çağrıldığında sistem genelinde veya fallback ile çökmeden bir sonuç veya nil dönmeli
        let context = manager.captureTargetContext()
        if let ctx = context {
            XCTAssertGreaterThan(ctx.pid, 0)
            XCTAssertFalse(ctx.role.isEmpty)
        }
    }

    func testConfigOnlyInTextFieldsPersistence() {
        let original = ConfigManager.shared.config.only_in_text_fields
        XCTAssertTrue(AppConfig.defaultConfig.only_in_text_fields, "Varsayılan olarak only_in_text_fields aktif olmalıdır.")

        // Güncelleme testi
        ConfigManager.shared.update { $0.only_in_text_fields = !original }
        XCTAssertEqual(ConfigManager.shared.config.only_in_text_fields, !original)

        // JSON Serialization / Deserialization
        let data = try? JSONEncoder().encode(ConfigManager.shared.config)
        XCTAssertNotNil(data)
        if let data = data {
            let decoded = try? JSONDecoder().decode(AppConfig.self, from: data)
            XCTAssertEqual(decoded?.only_in_text_fields, !original)
        }

        // Geri al
        ConfigManager.shared.update { $0.only_in_text_fields = original }
        XCTAssertEqual(ConfigManager.shared.config.only_in_text_fields, original)
    }

    func testTextInjectorWithTargetContext() {
        let injector = TextInjector.shared
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? ProcessInfo.processInfo.processIdentifier
        let appEl = AXUIElementCreateApplication(pid)

        let dummyContext = TargetContext(
            pid: pid,
            bundleIdentifier: app?.bundleIdentifier ?? "com.test",
            appName: app?.localizedName ?? "Test",
            runningApp: app,
            element: appEl,
            window: nil,
            role: "AXTextField"
        )

        // Hedef bağlam verildiğinde inject fonksiyonu sorunsuz çalışmalıdır
        let success = injector.inject(text: "Target Lock Test", targetContext: dummyContext, pasteDelayMs: 0)
        XCTAssertTrue(success)

        // Boş metin durumunda false dönmeli
        let emptyFail = injector.inject(text: "", targetContext: dummyContext, pasteDelayMs: 0)
        XCTAssertFalse(emptyFail)
    }

    func testMediaPlaybackManagerPlayingLifecycle() {
        let backend = FakeMediaPlaybackBackend(detectionResults: [true])
        let manager = backend.makeManager()

        manager.pauseForDictation()
        XCTAssertEqual(backend.commandCount, 1, "Çalan medya dikte başında bir kez duraklatılmalıdır.")
        XCTAssertEqual(backend.detectionTimeouts.count, 1)
        XCTAssertEqual(backend.detectionTimeouts[0], 0.12, accuracy: 0.001)

        manager.resumeAfterDictation()
        XCTAssertEqual(backend.commandCount, 2, "Dikte sonunda yalnızca daha önce duraklatılan medya sürdürülmelidir.")

        manager.resumeAfterDictation()
        XCTAssertEqual(backend.commandCount, 2, "İkinci resume yeni bir medya komutu göndermemelidir.")
    }

    func testMediaPlaybackManagerNotPlayingLifecycle() {
        let backend = FakeMediaPlaybackBackend(detectionResults: [false])
        let manager = backend.makeManager()

        manager.pauseForDictation()
        manager.resumeAfterDictation()
        manager.resetState()

        XCTAssertEqual(backend.detectionTimeouts.count, 1)
        XCTAssertEqual(backend.commandCount, 0, "Çalmayan medya için hiçbir play/pause komutu gönderilmemelidir.")
    }

    func testMediaPlaybackManagerDoesNotPauseTwice() {
        let backend = FakeMediaPlaybackBackend(detectionResults: [true])
        let manager = backend.makeManager()

        manager.pauseForDictation()
        manager.pauseForDictation()

        XCTAssertEqual(backend.detectionTimeouts.count, 1, "Aktif dikte oturumunda oynatma yeniden sorgulanmamalıdır.")
        XCTAssertEqual(backend.commandCount, 1, "Aktif dikte oturumunda ikinci pause komutu gönderilmemelidir.")
    }

    func testMediaPlaybackManagerResumeAndResetClearState() {
        let backend = FakeMediaPlaybackBackend(detectionResults: [true])
        let manager = backend.makeManager()

        manager.resumeAfterDictation()
        manager.resetState()
        XCTAssertEqual(backend.commandCount, 0, "Kaydedilmiş pause durumu yokken resume/reset işlem yapmamalıdır.")

        manager.pauseForDictation()
        manager.resetState()
        XCTAssertEqual(backend.commandCount, 2, "Reset, manager tarafından duraklatılan medyayı bir kez sürdürmelidir.")

        manager.resumeAfterDictation()
        manager.resetState()
        XCTAssertEqual(backend.commandCount, 2, "Reset sonrası durum temizlenmiş olmalıdır.")
    }

    func testMediaPlaybackManagerForwardsDetectorTimeout() {
        let backend = FakeMediaPlaybackBackend(detectionResults: [true])
        let manager = backend.makeManager()

        XCTAssertTrue(manager.isMediaActuallyPlaying(timeout: 0.37))
        XCTAssertEqual(backend.detectionTimeouts.count, 1)
        XCTAssertEqual(backend.detectionTimeouts[0], 0.37, accuracy: 0.001)
        XCTAssertEqual(backend.commandCount, 0, "Salt oynatma sorgusu medya komutu göndermemelidir.")
    }

    func testLiveAppleSpeechSessionProtocolAndLifecycle() {
        var config = ConfigManager.shared.config
        config.provider = "apple"
        config.language = "tr-TR"
        config.custom_vocabulary = "Antigravity, macOS"
        let exp = expectation(description: "Apple Speech Live Session")

        let session = Transcriber.shared.startLiveAppleSpeechSession(
            config: config,
            onInterim: { _ in },
            completion: { result in
                XCTAssertEqual(result.provider, "apple")
                exp.fulfill()
            }
        )

        let liveSession: (any LiveStreamSession)? = session
        XCTAssertNotNil(liveSession)

        // 16kHz 16-bit mono PCM dummy veri parçası gönder
        let dummyPCM = Data(repeating: 0, count: 3200) // 100ms sessizlik
        session?.sendAudioChunk(dummyPCM)

        // Bitirme çağrısı
        session?.finishAudio()

        wait(for: [exp], timeout: 2.0)
    }

    func testSmartSpacing() {
        // 1. Normal Türkçe / Latin kelimeler sona tek boşluk almalı
        XCTAssertEqual(TextPolisher.applySmartSpacing("Merhaba"), "Merhaba ")
        XCTAssertEqual(TextPolisher.applySmartSpacing("Nasılsın?"), "Nasılsın? ")
        XCTAssertEqual(TextPolisher.applySmartSpacing("Test 123."), "Test 123. ")

        // 2. Zaten boşluk veya yeni satır ile bitiyorsa ekleme yapılmamalı
        XCTAssertEqual(TextPolisher.applySmartSpacing("Merhaba "), "Merhaba ")
        XCTAssertEqual(TextPolisher.applySmartSpacing("Merhaba\n"), "Merhaba\n")
        XCTAssertEqual(TextPolisher.applySmartSpacing("Merhaba\t"), "Merhaba\t")

        // 3. Boş metin boş kalmalı
        XCTAssertEqual(TextPolisher.applySmartSpacing(""), "")

        // 4. CJK (Çince, Japonca vb.) tipografisi boşluk eklenmemeli
        XCTAssertEqual(TextPolisher.applySmartSpacing("你好"), "你好")
        XCTAssertEqual(TextPolisher.applySmartSpacing("ありがとう。"), "ありがとう。")
        XCTAssertEqual(TextPolisher.applySmartSpacing("世界"), "世界")
    }

    func testGlobeKeySuppressor() {
        let suppressor = GlobeKeySuppressor.shared

        // 63 harici bir tuş için bastırma yapmamalı
        suppressor.suppressIfNeeded(triggerKey: 54)

        // 63 (Fn/Globe) için çağrıldığında çökmemeli ve güvenle çalışmalı
        suppressor.suppressIfNeeded(triggerKey: 63)

        // Orijinal durumu geri yükleme
        suppressor.restoreOriginal()

        // KeyListener entegrasyonu
        KeyListener.shared.updateTriggerKeyConfiguration()
    }

    func testAudioRecorderWarmEngineAndTeardown() throws {
        try requireMicrophoneTest()
        let recorder = AudioRecorder.shared

        // 1. İlk başlatma
        let firstStart = recorder.start()
        XCTAssertTrue(firstStart)
        XCTAssertTrue(recorder.isRecording)

        // 2. Durdurma (motor çalışmaz, hazırlanmış graph ılık bekletilir)
        _ = recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertTrue(recorder.isWarm)

        // 3. İkinci başlatma (hazırlanmış graph yeniden kullanılır)
        let warmStart = recorder.start()
        XCTAssertTrue(warmStart, "Ilık moddaki motor hemen başlayabilmeli.")
        XCTAssertTrue(recorder.isRecording)

        _ = recorder.stop()
        XCTAssertFalse(recorder.isRecording)

        // 4. cleanTeardown testi (kaynakların serbest bırakılması)
        recorder.cleanTeardown()
        XCTAssertFalse(recorder.isRecording)
    }

    func testClipboardCollisionGuardLogic() {
        let injector = TextInjector.shared
        let original = injector.getClipboard()

        // Pano içeriğini bir teste ayarla
        let testText = "VoiceType Collision Test Metni"
        injector.setClipboard(testText)
        XCTAssertEqual(injector.getClipboard(), testText)

        // Eğer pano içeriği değişmemişse restore yapılması beklenir
        let snapshot = injector.captureClipboardSnapshot()
        XCTAssertFalse(snapshot.isEmpty)

        // Eski panoyu geri yükle
        injector.setClipboard(original)
    }

    // MARK: - Düşünme Modeli Temizleyici ve Bulanık Sözlük Testleri

    func testStripThinkingAndInvisibleChars() {
        // 1. Standart <think> bloğu temizliği
        let input1 = "<think>Bu bir akıl yürütme düşüncesidir. Model düşünüyor.</think>Merhaba dünya, nasılsın?"
        let cleaned1 = TextPolisher.stripThinkingAndInvisibleChars(input1)
        XCTAssertEqual(cleaned1, "Merhaba dünya, nasılsın?")

        // 2. Çok satırlı <think> bloğu ve başında/sonunda boşluklar
        let input2 = "   \n<think>\nAdım 1: Kullanıcı selam verdi.\nAdım 2: Yanıt hazırla.\n</think>\n\nHarika bir gün!"
        let cleaned2 = TextPolisher.stripThinkingAndInvisibleChars(input2)
        XCTAssertEqual(cleaned2, "Harika bir gün!")

        // 3. Kapanmamış (unclosed/truncated) <think> bloğu
        let input3 = "<think>Düşünce kesildi ve model kapanmadı..."
        let cleaned3 = TextPolisher.stripThinkingAndInvisibleChars(input3)
        XCTAssertEqual(cleaned3, "", "Kapanmamış düşünce bloğu boş metne dönüştürülmeli.")

        // 4. Görünmez (zero-width) Unicode karakterlerinin temizliği
        let input4 = "\u{200B}Gizli\u{200C} boşluklar\u{200D} ve\u{FEFF} bayt\u{00AD} işaretleri"
        let cleaned4 = TextPolisher.stripThinkingAndInvisibleChars(input4)
        XCTAssertEqual(cleaned4, "Gizli boşluklar ve bayt işaretleri")

        // 5. Cümle içinde normal İngilizce 'think' kelimesi korunmalı (etiket değilse)
        let input5 = "I think this is a great feature."
        let cleaned5 = TextPolisher.stripThinkingAndInvisibleChars(input5)
        XCTAssertEqual(cleaned5, "I think this is a great feature.")

        // 6. TextPolisher.polish entegrasyonu (yalnızca <think> içeren metin boş dönmeli)
        var config = AppConfig.defaultConfig
        config.remove_filler_words = false
        let emptyPolished = TextPolisher.shared.polish(text: "<think>sadece düşünce</think>", config: config)
        XCTAssertEqual(emptyPolished, "")

        let fullPolished = TextPolisher.shared.polish(text: "<think>akıl yürütme</think>Toplantı saat beşte.", config: config)
        XCTAssertEqual(fullPolished, "Toplantı saat beşte.")
    }

    func testLevenshteinDistanceCalculation() {
        // Tam eşleşme
        XCTAssertEqual(TextPolisher.levenshteinDistance("Antigravity", "Antigravity"), 0)

        // Tek harf hatası (i -> y)
        XCTAssertEqual(TextPolisher.levenshteinDistance("antigraviti", "antigravity"), 1)

        // İki harf hatası (f -> v, i -> y)
        XCTAssertEqual(TextPolisher.levenshteinDistance("antigrafiti", "antigravity"), 2)

        // Klasik Levenshtein örneği: kitten -> sitting (3)
        XCTAssertEqual(TextPolisher.levenshteinDistance("kitten", "sitting"), 3)

        // Boş metin kontrolleri
        XCTAssertEqual(TextPolisher.levenshteinDistance("", "test"), 4)
        XCTAssertEqual(TextPolisher.levenshteinDistance("test", ""), 4)
        XCTAssertEqual(TextPolisher.levenshteinDistance("", ""), 0)
    }

    func testExtractPunctuation() {
        let res1 = TextPolisher.extractPunctuation("antigraviti")
        XCTAssertEqual(res1.prefix, "")
        XCTAssertEqual(res1.core, "antigraviti")
        XCTAssertEqual(res1.suffix, "")

        let res2 = TextPolisher.extractPunctuation("(antigraviti).")
        XCTAssertEqual(res2.prefix, "(")
        XCTAssertEqual(res2.core, "antigraviti")
        XCTAssertEqual(res2.suffix, ").")

        let res3 = TextPolisher.extractPunctuation("...!!!")
        XCTAssertEqual(res3.core, "")
        XCTAssertEqual(res3.suffix, "...!!!")
    }

    func testFuzzyCustomVocabularyMatching() {
        let polisher = TextPolisher.shared
        var config = AppConfig.defaultConfig
        config.remove_filler_words = false
        config.custom_vocabulary = "Antigravity, Kadıköy, PostgreSQL, Next.js"

        // 1. "antigraviti" -> "Antigravity" (1 harf farkı)
        let text1 = "Bugün antigraviti ekibiyle toplantımız var."
        let res1 = polisher.polish(text: text1, config: config)
        XCTAssertTrue(res1.contains("Antigravity"), "antigraviti -> Antigravity olarak düzeltilmeli: \(res1)")

        // 2. "antigrafiti" -> "Antigravity" (2 harf farkı)
        let text2 = "Projeyi antigrafiti motoru ile geliştirdik."
        let res2 = polisher.polish(text: text2, config: config)
        XCTAssertTrue(res2.contains("Antigravity"), "antigrafiti -> Antigravity olarak düzeltilmeli: \(res2)")

        // 3. Noktalama işaretleri ile sarılı: "(antigrafiti)!" -> "(Antigravity)!"
        let text3 = "En sevdiğim araç (antigrafiti)!"
        let res3 = polisher.polish(text: text3, config: config)
        XCTAssertTrue(res3.contains("(Antigravity)!"), "Noktalama işaretleri korunmalı: \(res3)")

        // 4. Türkçe ek almış terim: "antigraviti'de" -> "Antigravity'de"
        let text4 = "antigraviti'de yeni bir özellik yayınlandı."
        let res4 = polisher.polish(text: text4, config: config)
        XCTAssertTrue(res4.contains("Antigravity'de"), "Türkçe apostroflu ek korunmalı: \(res4)")

        // 5. Türkçe karakter yumuşatma hatası: "kadikoy" -> "Kadıköy"
        let text5 = "Yarın kadikoy iskelesinde buluşuyoruz."
        let res5 = polisher.polish(text: text5, config: config)
        XCTAssertTrue(res5.contains("Kadıköy"), "kadikoy -> Kadıköy olarak düzeltilmeli: \(res5)")

        // 6. Türkçe ek almış: "kadikoy'e" -> "Kadıköy'e"
        let text6 = "Haftasonu kadikoy'e gideceğiz."
        let res6 = polisher.polish(text: text6, config: config)
        XCTAssertTrue(res6.contains("Kadıköy'e"), "kadikoy'e -> Kadıköy'e olarak düzeltilmeli: \(res6)")

        // 7. 2 kelimelik n-gram birleşimi: "anti gravity" -> "Antigravity"
        let text7 = "Yeni nesil anti gravity teknolojisi."
        let res7 = polisher.polish(text: text7, config: config)
        XCTAssertTrue(res7.contains("Antigravity"), "anti gravity -> Antigravity olarak birleştirilmeli: \(res7)")

        // 8. Normal ve ilgisiz kelimelerin bozulmadığının doğrulanması
        let text8 = "Ben bugün sen ve onunla bir araya geldim."
        let res8 = polisher.polish(text: text8, config: config)
        XCTAssertEqual(res8, "Ben bugün sen ve onunla bir araya geldim.")
    }

    // MARK: - TypeWhisper Aşama 1 & 2 Testleri

    private func generatedPCM16(seconds: Double, sample: (Int, Double) -> Float) -> Data {
        let sampleCount = Int(seconds * 16_000.0)
        var data = Data(count: sampleCount * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { buffer in
            guard let samples = buffer.bindMemory(to: Int16.self).baseAddress else { return }
            for index in 0..<sampleCount {
                let value = max(-1.0, min(1.0, sample(index, Double(index) / 16_000.0)))
                samples[index] = Int16(value * 32767.0)
            }
        }
        return data
    }

    private func speechLikePCM(seconds: Double, amplitude: Float = 0.014) -> Data {
        generatedPCM16(seconds: seconds) { _, time in
            let envelope = 0.62 + 0.23 * sin(2 * .pi * 3.1 * time) + 0.15 * sin(2 * .pi * 5.3 * time)
            let carrier = 0.52 * sin(2 * .pi * 210 * time)
                + 0.31 * sin(2 * .pi * 620 * time)
                + 0.17 * sin(2 * .pi * 1_080 * time)
            return amplitude * Float(envelope * carrier)
        }
    }

    private func stationaryTonePCM(seconds: Double, frequency: Double, amplitude: Float = 0.010) -> Data {
        generatedPCM16(seconds: seconds) { _, time in
            amplitude * Float(sin(2 * .pi * frequency * time))
        }
    }

    private func stationaryFanPCM(seconds: Double, amplitude: Float = 0.010) -> Data {
        generatedPCM16(seconds: seconds) { _, time in
            amplitude * Float(0.62 * sin(2 * .pi * 90 * time)
                + 0.24 * sin(2 * .pi * 200 * time)
                + 0.14 * sin(2 * .pi * 500 * time))
        }
    }

    private func seededColoredNoisePCM(seconds: Double, amplitude: Float = 0.025) -> Data {
        var state: UInt32 = 0xC0FFEE
        var filtered: Float = 0
        return generatedPCM16(seconds: seconds) { _, _ in
            state = 1_664_525 &* state &+ 1_013_904_223
            let white = Float(Int32(bitPattern: state)) / Float(Int32.max)
            filtered = filtered * 0.86 + white * 0.14
            return filtered * amplitude
        }
    }

    private func dampedKeyboardPCM(seconds: Double) -> Data {
        generatedPCM16(seconds: seconds) { index, time in
            let samplesPerStrike = 2_880 // 180 ms
            let strikeOffset = index % samplesPerStrike
            guard strikeOffset < 480 else { return 0 }
            let envelope = exp(-Double(strikeOffset) / 70.0)
            let impact = sin(2 * .pi * 1_700 * time) + 0.55 * sin(2 * .pi * 2_900 * time)
            return Float(0.08 * envelope * impact)
        }
    }

    private func pcmRMS(_ data: Data) -> Float {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        return data.withUnsafeBytes { buffer in
            let samples = buffer.bindMemory(to: Int16.self)
            var sum: Double = 0
            for index in 0..<sampleCount {
                let value = Double(samples[index]) / 32768.0
                sum += value * value
            }
            return Float(sqrt(sum / Double(sampleCount)))
        }
    }

    private func processPCMInChunks(_ data: Data, sampleChunkSizes: [Int], processor: MicrophoneBoostProcessor) -> Data {
        var output = Data()
        var byteOffset = 0
        var chunkIndex = 0
        while byteOffset < data.count {
            let requestedBytes = sampleChunkSizes[chunkIndex % sampleChunkSizes.count] * MemoryLayout<Int16>.size
            let byteCount = min(requestedBytes, data.count - byteOffset)
            let chunk = data.subdata(in: byteOffset..<(byteOffset + byteCount))
            output.append(processor.processPCM16Data(chunk))
            byteOffset += byteCount
            chunkIndex += 1
        }
        return output
    }

    func testMicrophoneBoostPreservesStartupAndSustainedQuietSpeech() {
        let processor = MicrophoneBoostProcessor()
        let speech = speechLikePCM(seconds: 5.0)
        let processed = processor.processPCM16Data(speech)
        let startupBytes = 3_200 * MemoryLayout<Int16>.size
        let finalSecondStart = 4 * 16_000 * MemoryLayout<Int16>.size

        XCTAssertEqual(processed.prefix(startupBytes), speech.prefix(startupBytes), "200 ms gözlem ilk kelime PCM'ini unity ve bit-exact korumalı.")
        let inputTail = speech.subdata(in: finalSecondStart..<speech.count)
        let outputTail = processed.subdata(in: finalSecondStart..<processed.count)
        XCTAssertGreaterThan(pcmRMS(outputTail), pcmRMS(inputTail) * 1.7, "Sürekli gerçekçi kısık konuşma 5 saniye sonra da anlamlı yükseltilmeli.")
    }

    func testMicrophoneBoostNeverBlastsStationaryTonesOrFanNoise() {
        for frequency in [90.0, 200.0, 500.0] {
            let tone = stationaryTonePCM(seconds: 3.0, frequency: frequency)
            let processed = processPCMInChunks(tone, sampleChunkSizes: [320], processor: MicrophoneBoostProcessor())
            XCTAssertEqual(processed, tone, "\(frequency) Hz sabit ton startup dahil hiçbir noktada yükseltilmemeli.")
        }

        let fan = stationaryFanPCM(seconds: 5.0)
        let processedFan = processPCMInChunks(fan, sampleChunkSizes: [113, 320, 997], processor: MicrophoneBoostProcessor())
        XCTAssertEqual(processedFan, fan, "Çok tonlu sabit fan gürültüsü tüm trajektori boyunca unity kalmalı.")
    }

    func testMicrophoneBoostNeverBlastsSeededStationaryNoiseOrKeyboardBursts() {
        let coloredNoise = seededColoredNoisePCM(seconds: 5.0)
        let processedNoise = processPCMInChunks(coloredNoise, sampleChunkSizes: [320], processor: MicrophoneBoostProcessor())
        XCTAssertEqual(processedNoise, coloredNoise, "Seeded broadband/colored sabit gürültü startup dahil yükseltilmemeli.")

        let keyboard = dampedKeyboardPCM(seconds: 3.0)
        let processedKeyboard = processPCMInChunks(keyboard, sampleChunkSizes: [320], processor: MicrophoneBoostProcessor())
        XCTAssertEqual(processedKeyboard, keyboard, "Gerçekçi sönümlü klavye darbeleri konuşma boost'unu açmamalı.")
    }

    func testMicrophoneBoostRebasesMidRecordingStationaryNoisePlateauAtUnity() {
        let silence = Data(count: 16_000 * MemoryLayout<Int16>.size)
        let onset = seededColoredNoisePCM(seconds: 3.0)
        var timeline = silence
        timeline.append(onset)
        let processed = processPCMInChunks(timeline, sampleChunkSizes: [1_600, 137, 509], processor: MicrophoneBoostProcessor())
        XCTAssertEqual(processed, timeline, "Kayıt ortasında başlayan sabit gürültü boost açmadan tabanı yeniden kurmalı.")
    }

    func testMicrophoneBoostExcludesSparseImpulsesFromSpeechEntry() {
        let impulses = generatedPCM16(seconds: 1.0) { index, _ in
            index % 640 == 0 ? 0.20 : 0.0
        }
        let processed = processPCMInChunks(impulses, sampleChunkSizes: [320], processor: MicrophoneBoostProcessor())
        XCTAssertEqual(processed, impulses, "Seyrek darbeler konuşma olarak AGC'yi açmamalı.")
    }

    func testMicrophoneBoostNoiseLimitIsActualGainBound() {
        let processor = MicrophoneBoostProcessor()
        _ = processor.processPCM16Data(stationaryFanPCM(seconds: 1.0))
        let speech = speechLikePCM(seconds: 2.0, amplitude: 0.020)
        let processed = processPCMInChunks(speech, sampleChunkSizes: [320], processor: processor)

        XCTAssertLessThanOrEqual(pcmRMS(processed), 0.0081, "Kurulan gürültü tabanı çıkışı tanımlı boosted-noise RMS tavanında sınırlamalı.")
    }

    func testMicrophoneBoostIsChunkPartitionInvariant() {
        let input = speechLikePCM(seconds: 2.0)
        let productionChunks = processPCMInChunks(input, sampleChunkSizes: [1_600], processor: MicrophoneBoostProcessor())
        let irregularChunks = processPCMInChunks(input, sampleChunkSizes: [113, 997, 41, 509, 2_003, 17], processor: MicrophoneBoostProcessor())
        let singleChunk = MicrophoneBoostProcessor().processPCM16Data(input)

        XCTAssertEqual(productionChunks, singleChunk)
        XCTAssertEqual(irregularChunks, singleChunk)
    }

    func testMicrophoneBoostReturnsTowardUnityDuringSustainedNearSilence() {
        let processor = MicrophoneBoostProcessor()
        _ = processor.processPCM16Data(speechLikePCM(seconds: 1.5))
        let nearSilence = generatedPCM16(seconds: 2.0) { _, time in
            0.00020 * Float(sin(2 * .pi * 120 * time))
        }
        let processed = processor.processPCM16Data(nearSilence)
        let tailStart = processed.count - 3_200
        let inputTail = nearSilence.subdata(in: tailStart..<nearSilence.count)
        let outputTail = processed.subdata(in: tailStart..<processed.count)

        XCTAssertLessThanOrEqual(pcmRMS(outputTail), pcmRMS(inputTail) * 1.05, "Sessizlik önceki yüksek kazancı tutmamalı.")
    }

    func testMicrophoneBoostPCMIntegrityLimiterAndDisabledReset() {
        let processor = MicrophoneBoostProcessor()
        var extremes = Data()
        var minimum = Int16.min
        var maximum = Int16.max
        extremes.append(Data(bytes: &minimum, count: 2))
        extremes.append(Data(bytes: &maximum, count: 2))
        extremes.append(0xAB)
        XCTAssertEqual(processor.processPCM16Data(extremes), extremes, "Unity yolu Int16 uçlarını ve trailing byte'ı bit-exact korumalı.")

        _ = processor.processPCM16Data(speechLikePCM(seconds: 1.0))
        let transient = processor.process(samples: [Float](repeating: 0.95, count: 320))
        XCTAssertEqual(transient.count, 320)
        XCTAssertLessThan(transient.map(abs).max() ?? 1.0, 0.98)

        let speech = speechLikePCM(seconds: 1.0)
        XCTAssertEqual(processor.processPCM16Data(speech, enabled: false), speech)
        let startupAfterReset = speech.prefix(6_400)
        XCTAssertEqual(processor.processPCM16Data(Data(startupAfterReset)), Data(startupAfterReset), "Disabled işlemci durumunu sıfırlamalı.")
    }

    func testMicrophoneFeedbackInitialSilenceAndWeakInputStates() {
        var tracker = MicrophoneFeedbackTracker()
        tracker.reset(at: 0)

        XCTAssertEqual(tracker.update(power: -90, at: 0.74), .hidden, "Geri bildirim grace süresi içinde görünmemeli.")
        XCTAssertEqual(tracker.update(power: -90, at: 0.75), .hidden)
        XCTAssertEqual(tracker.update(power: -90, at: 1.39), .hidden, "Bekleme dwell süresi tamamlanmalı.")
        XCTAssertEqual(tracker.update(power: -90, at: 1.41), .waitingForVoice)

        tracker.reset(at: 10)
        XCTAssertEqual(tracker.update(power: -60, at: 10.75), .hidden)
        XCTAssertEqual(tracker.update(power: -60, at: 11.39), .hidden)
        XCTAssertEqual(tracker.update(power: -60, at: 11.41), .lowLevel, "Zayıf fakat sıfır olmayan giriş düşük seviye olmalı.")
    }

    func testMicrophoneFeedbackRecognizedSpeechPauseLaterWeakAndRecovery() {
        var tracker = MicrophoneFeedbackTracker()
        tracker.reset(at: 0)
        _ = tracker.update(power: -90, at: 0.75)
        XCTAssertEqual(tracker.update(power: -90, at: 1.41), .waitingForVoice)

        tracker.markRecognizedSpeech()
        XCTAssertTrue(tracker.hasRecognizedSpeech)
        XCTAssertEqual(tracker.state, .hidden, "Interim bekleme geri bildirimini hemen temizlemeli.")
        XCTAssertEqual(tracker.update(power: -90, at: 4.50), .hidden, "Üç saniyeden uzun konuşma sonrası sessizlik normal duraklamadır.")
        XCTAssertEqual(tracker.update(power: -90, at: 8.00), .hidden)

        XCTAssertEqual(tracker.update(power: -60, at: 8.10), .hidden)
        XCTAssertEqual(tracker.update(power: -60, at: 8.75), .lowLevel, "Sonraki sürdürülen zayıf giriş yine bildirilmelidir.")
        XCTAssertEqual(tracker.update(power: -48, at: 9.0), .lowLevel, "Histerezis bandı durumu titreştirmemeli.")
        XCTAssertEqual(tracker.update(power: -43, at: 9.10), .lowLevel)
        XCTAssertEqual(tracker.update(power: -48, at: 9.30), .lowLevel, "Kısa toparlanma geri bildirimi kapatmamalı.")
        XCTAssertEqual(tracker.update(power: -43, at: 10.0), .lowLevel)
        XCTAssertEqual(tracker.update(power: -43, at: 10.34), .lowLevel)
        XCTAssertEqual(tracker.update(power: -43, at: 10.36), .hidden, "Sürdürülen toparlanma geri bildirimi kapatmalı.")
    }

    func testMicrophoneFeedbackAnnouncementsOnceAndRecordingPresentationUnchanged() {
        let hud = RecordingHUD.shared
        let originalAnnouncementHandler = hud.lowInputAnnouncementHandler
        var announcements: [String] = []
        hud.lowInputAnnouncementHandler = { announcements.append($0) }
        defer { hud.lowInputAnnouncementHandler = originalAnnouncementHandler }

        hud.dismiss(animated: false)
        hud.showRecording()
        hud.beginLowInputWarningSession(at: 0)
        let originalState = hud.currentState
        let originalText = hud.currentStatusText
        let meterWasActive = hud.isMeteringActive
        let pulseWasActive = hud.isPulseAnimationActive

        hud.updateLowInputWarning(power: -90, at: 0.75)
        hud.updateLowInputWarning(power: -90, at: 1.40)
        hud.updateLowInputWarning(power: -90, at: 2.0)
        XCTAssertEqual(hud.microphoneFeedbackState, .waitingForVoice)
        XCTAssertEqual(hud.currentLowInputWarningText, MicrophoneFeedbackTracker.waitingText)
        XCTAssertEqual(hud.isMicrophoneFeedbackAnimationActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        XCTAssertEqual(announcements, [MicrophoneFeedbackTracker.waitingAnnouncementText])

        hud.updateInterimText("Merhaba nasılsın")
        XCTAssertEqual(hud.microphoneFeedbackState, .hidden)
        XCTAssertFalse(hud.isLowInputWarningVisible)
        XCTAssertFalse(hud.isMicrophoneFeedbackAnimationActive)
        XCTAssertEqual(hud.currentStatusText, "Merhaba nasılsın")
        XCTAssertEqual(announcements.count, 1, "Gizlenirken duyuru yapılmamalı.")

        hud.updateLowInputWarning(power: -90, at: 5.0)
        hud.updateLowInputWarning(power: -90, at: 8.5)
        XCTAssertEqual(hud.microphoneFeedbackState, .hidden, "Konuşma sonrası uzun sessizlik gizli kalmalı.")
        hud.updateLowInputWarning(power: -60, at: 9.0)
        hud.updateLowInputWarning(power: -60, at: 9.65)
        hud.updateLowInputWarning(power: -60, at: 10.0)
        XCTAssertEqual(hud.microphoneFeedbackState, .lowLevel)
        XCTAssertEqual(hud.isMicrophoneFeedbackAnimationActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        XCTAssertEqual(announcements, [
            MicrophoneFeedbackTracker.waitingAnnouncementText,
            MicrophoneFeedbackTracker.lowLevelAnnouncementText
        ], "Her görünür durum geçişi yalnızca bir kez duyurulmalı.")

        XCTAssertEqual(hud.currentState, originalState)
        XCTAssertNotEqual(hud.currentStatusText, originalText, "Yalnızca açıkça gönderilen interim metin değişikliği korunmalı.")
        XCTAssertEqual(hud.currentStatusText, "Merhaba nasılsın")
        XCTAssertEqual(hud.isMeteringActive, meterWasActive)
        XCTAssertEqual(hud.isPulseAnimationActive, pulseWasActive)

        hud.showTranscribing()
        XCTAssertEqual(hud.microphoneFeedbackState, .hidden)
        XCTAssertFalse(hud.isMeteringActive)
        hud.dismiss(animated: false)
    }

    func testRecordingHUDCompactFeedbackLayoutAndRestoration() {
        let short = RecordingHUDLayout.calculate(statusTextWidth: 70, warningTextWidth: nil, availableScreenWidth: 1_000)
        XCTAssertEqual(short.panelWidth, 152)
        XCTAssertNil(short.warningFrame)

        let withBadge = RecordingHUDLayout.calculate(statusTextWidth: 70, warningTextWidth: 24, availableScreenWidth: 1_000)
        XCTAssertLessThanOrEqual(withBadge.panelWidth - short.panelWidth, 40)
        XCTAssertEqual(withBadge.warningFrame?.width, 24)
        XCTAssertLessThanOrEqual(withBadge.statusFrame.maxX, withBadge.warningFrame?.minX ?? 0)
        XCTAssertLessThanOrEqual(withBadge.warningFrame?.maxX ?? .greatestFiniteMagnitude, withBadge.panelWidth - 10)

        let long = RecordingHUDLayout.calculate(statusTextWidth: 900, warningTextWidth: 24, availableScreenWidth: 1_000)
        XCTAssertEqual(long.panelWidth, 968)
        XCTAssertLessThanOrEqual(long.statusFrame.maxX, long.warningFrame?.minX ?? 0)
        XCTAssertLessThanOrEqual(long.warningFrame?.maxX ?? .greatestFiniteMagnitude, long.panelWidth - 10)

        let narrow = RecordingHUDLayout.calculate(statusTextWidth: 500, warningTextWidth: 24, availableScreenWidth: 190)
        XCTAssertEqual(narrow.panelWidth, 158)
        XCTAssertGreaterThanOrEqual(narrow.statusFrame.width, 24)
        XCTAssertLessThanOrEqual(narrow.statusFrame.maxX, narrow.warningFrame?.minX ?? 0)
        XCTAssertLessThanOrEqual(narrow.warningFrame?.maxX ?? .greatestFiniteMagnitude, narrow.panelWidth - 10)

        let restored = RecordingHUDLayout.calculate(statusTextWidth: 70, warningTextWidth: nil, availableScreenWidth: 1_000)
        XCTAssertEqual(restored, short)
    }

    func testRecordingHUDFeedbackToTranscribingRestoresStatusOnlyWidth() {
        // Bu test kapsül (pill) yerleşiminin ölçülerini doğrular. Kullanıcının
        // gerçek config'i çentik modundaysa minimum genişlik 400pt olur ve
        // karşılaştırma anlamsızlaşır; bu yüzden mod açıkça sabitlenir.
        let originalStyle = ConfigManager.shared.config.hud_style
        ConfigManager.shared.update { $0.hud_style = "pill" }
        defer { ConfigManager.shared.update { $0.hud_style = originalStyle } }

        let hud = RecordingHUD.shared
        let originalAnnouncementHandler = hud.lowInputAnnouncementHandler
        hud.lowInputAnnouncementHandler = { _ in }
        defer { hud.lowInputAnnouncementHandler = originalAnnouncementHandler }

        hud.dismiss(animated: false)
        hud.showRecording()
        hud.updateInterimText("korunan ara metin")
        hud.beginLowInputWarningSession(at: 0)
        hud.updateLowInputWarning(power: -60, at: 0.75)
        hud.updateLowInputWarning(power: -60, at: 1.41)
        hud.finishPresentationTransitions()
        let feedbackWidth = hud.currentPanelWidth
        XCTAssertEqual(hud.microphoneFeedbackState, .lowLevel)

        hud.showTranscribing()
        XCTAssertEqual(hud.currentState, .transcribing)
        XCTAssertEqual(hud.currentStatusText, "korunan ara metin")
        XCTAssertEqual(hud.microphoneFeedbackState, .hidden)
        hud.finishPresentationTransitions()
        XCTAssertLessThan(hud.currentPanelWidth, feedbackWidth, "Transcribing geçişi kompakt badge genişliğini kaldırmalı.")
        hud.dismiss(animated: false)
    }

    func testClamshellStateProvider() {
        let provider = IOKitClamshellStateProvider.shared
        // Çökmeden ve takılmadan boolean durum dönmeli
        let isClosed = provider.isLidClosed()
        XCTAssertTrue(isClosed == true || isClosed == false)
    }

    func testAudioDuckingAndBackgroundAudioController() {
        let duckingService = AudioDuckingService.shared
        // Donanım durumunu kontrol et
        if let snapshot = duckingService.getCurrentOutputSnapshot() {
            XCTAssertGreaterThanOrEqual(snapshot.volume, 0.0)
            XCTAssertLessThanOrEqual(snapshot.volume, 1.0)
        }

        // BackgroundAudioController testi
        var config = AppConfig.defaultConfig
        config.background_audio_mode = "none"
        BackgroundAudioController.shared.handleDictationStarted(config: config)
        BackgroundAudioController.shared.handleDictationEnded(config: config)
        XCTAssertFalse(duckingService.isDucked)
    }

    func testSecureInputDiagnostics() {
        let status = SecureInputDiagnostics.checkStatus()
        XCTAssertFalse(status.description.isEmpty)
        let active = SecureInputDiagnostics.isSecureInputActive()
        XCTAssertEqual(active, status.isActive)
    }

    func testChromiumAccessibilityController() {
        let controller = ChromiumAccessibilityController.shared

        // 1. Chromium tarayıcıları doğru tanımalı
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.google.Chrome"))
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.brave.Browser"))
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "company.thebrowser.Browser"))
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.microsoft.edgemac"))

        // 2. Popüler Electron uygulamalarını doğru tanımalı
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.microsoft.VSCode"))
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.todesktop.230313mzl4w4u92")) // Cursor
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "com.tinyspeck.slackmacgap"))     // Slack
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "notion.id"))
        XCTAssertTrue(controller.isChromiumOrElectron(bundleIdentifier: "md.obsidian"))

        // 3. Normal native uygulamaları hariç tutmalı
        XCTAssertFalse(controller.isChromiumOrElectron(bundleIdentifier: "com.apple.Safari"))
        XCTAssertFalse(controller.isChromiumOrElectron(bundleIdentifier: "com.apple.TextEdit"))
        XCTAssertFalse(controller.isChromiumOrElectron(bundleIdentifier: "com.apple.calculator"))
    }

    func testDictationRecoveryAudioStore() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceTypingRecoveryTest_\(UUID().uuidString)")
        let store = DictationRecoveryAudioStore(customDirectoryURL: tempDir)

        // 1. Başlangıçta kayıt olmamalı
        XCTAssertFalse(store.hasFailedRecovery())
        XCTAssertNil(store.getLatestAudioData())

        // 2. Ses kaydı yazma
        let dummyWAV = "RIFF1234WAVEfmt test audio data".data(using: .utf8)!
        store.saveLastRecording(wavData: dummyWAV)
        XCTAssertEqual(store.getLatestAudioData(), dummyWAV)
        XCTAssertFalse(store.hasFailedRecovery(), "Hata verilmediği sürece henüz failed sayılmamalı.")

        // 3. Deşifre başarısız oldu işareti
        store.markFailed(error: "503 Service Unavailable")
        XCTAssertTrue(store.hasFailedRecovery())

        // 4. Temizleme
        store.clear()
        XCTAssertFalse(store.hasFailedRecovery())
        XCTAssertNil(store.getLatestAudioData())

        // Test dizinini temizle
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testConfigBackgroundAudioModes() {
        let config = AppConfig.defaultConfig
        XCTAssertEqual(config.background_audio_mode, "ducking", "Varsayılan arka plan ses modu 'ducking' olmalı.")
        XCTAssertTrue(config.enable_microphone_boost, "Varsayılan mikrofon kazancı açık olmalı.")

        // JSON serileştirme ve geri yükleme testi
        let data = try! JSONEncoder().encode(config)
        let decoded = try! JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(decoded.background_audio_mode, "ducking")
        XCTAssertTrue(decoded.enable_microphone_boost)
    }

    func testAutoSubmitKeyTrigger() {
        let injector = TextInjector.shared
        // Tuş simülasyonları çökme veya exception fırlatmamalı
        injector.triggerAutoSubmit(key: "return")
        injector.triggerAutoSubmit(key: "cmd_return")
        injector.triggerAutoSubmit(key: "shift_return")
        injector.triggerAutoSubmit(key: "tab")

        // Default Config değerleri
        let cfg = AppConfig.defaultConfig
        XCTAssertFalse(cfg.enable_auto_submit, "Varsayılan olarak auto_submit kapalı olmalı.")
        XCTAssertEqual(cfg.auto_submit_key, "return")
    }

    func testNoSpeechMessagesAreNotTechnicalErrors() {
        XCTAssertTrue(Transcriber.isNoSpeechMessage("No speech detected"))
        XCTAssertTrue(Transcriber.isNoSpeechMessage("Ses algılanmadı"))
        XCTAssertTrue(Transcriber.isNoSpeechMessage("blank_audio"))
        XCTAssertFalse(Transcriber.isNoSpeechMessage("Ağ bağlantısı zaman aşımına uğradı"))

        let appleSilenceError = NSError(domain: "kAFAssistantErrorDomain", code: 203)
        XCTAssertTrue(Transcriber.isNoSpeechError(appleSilenceError))

        let providerError = NSError(domain: "VoiceTyping", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sunucuya bağlanılamadı"])
        XCTAssertFalse(Transcriber.isNoSpeechError(providerError))
    }

    func testAppProfileFormatterCategories() {
        let formatter = AppProfileFormatter.shared

        // Terminal tespiti
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.apple.Terminal", appName: "Terminal"), .terminal)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.googlecode.iterm2", appName: "iTerm2"), .terminal)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "dev.warp.Warp", appName: "Warp"), .terminal)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.mitchellh.ghostty", appName: "Ghostty"), .terminal)

        // Code Editor tespiti
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.microsoft.VSCode", appName: "Code"), .codeEditor)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.todesktop.230313mzl4w4u92", appName: "Cursor"), .codeEditor)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.apple.dt.Xcode", appName: "Xcode"), .codeEditor)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "dev.zed.Zed", appName: "Zed"), .codeEditor)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.panic.Nova", appName: "Nova"), .codeEditor)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.example.editor", appName: "Windsurf"), .codeEditor)

        // Messaging tespiti
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.tinyspeck.slackmacgap", appName: "Slack"), .messaging)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.facebook.archon", appName: "WhatsApp"), .messaging)

        // Document tespiti
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.apple.mail", appName: "Mail"), .document)
        XCTAssertEqual(formatter.detectCategory(bundleIdentifier: "com.microsoft.Word", appName: "Word"), .document)
    }

    func testAppProfileFormattingRules() {
        let formatter = AppProfileFormatter.shared

        // Terminal kuralları: küçük harf, noktasız, tire bayrakları
        let termRes1 = formatter.format(text: "Git status.", category: .terminal)
        XCTAssertEqual(termRes1, "git status", "Terminalde komut küçük harfe çevrilmeli ve nokta kaldırılmalı.")

        let termRes2 = formatter.format(text: "docker compose up tire tire build.", category: .terminal)
        XCTAssertEqual(termRes2, "docker compose up --build", "'tire tire' bayrağı '--' haline gelmeli ve nokta kalkmalı.")

        // Messaging kuralları: kısa tek cümlelik sohbette yapay noktanın kaldırılması
        let msgRes = formatter.format(text: "Tamamdır geliyorum.", category: .messaging)
        XCTAssertEqual(msgRes, "Tamamdır geliyorum")

        // Document kuralları: resmi büyük harf ve nokta garantisi
        let docRes = formatter.format(text: "toplantı yarın saat onda yapılacak", category: .document)
        XCTAssertEqual(docRes, "Toplantı yarın saat onda yapılacak.")
    }

    func testVoiceSnippetExpansion() {
        let expander = VoiceSnippetExpander.shared
        let snippets: [String: String] = [
            "kısayol mail": "ornek@sirket.com",
            "kısayol iban": "TR33 0006 1005 1234 5678 90",
            "kısayol imza": "İyi çalışmalar,\nÖmer"
        ]

        // 1. Tam eşleşme testi
        let exactMatch = expander.expand(text: "kısayol mail", snippets: snippets)
        XCTAssertEqual(exactMatch, "ornek@sirket.com")

        // 1.1. Apple Speech ve Türkçe büyük harf "Kısa yol IBAN" testi (Kullanıcının gerçek çıktısı)
        let appleSpeechMatch = expander.expand(text: "Kısa yol IBAN", snippets: snippets)
        XCTAssertEqual(appleSpeechMatch, "TR33 0006 1005 1234 5678 90", "Apple Speech 'Kısa yol IBAN' şeklinde iki kelime ve büyük harfle yazsa bile eşleşmeli.")

        let appleSpeechDotMatch = expander.expand(text: "Kısa yol IBAN.", snippets: snippets)
        XCTAssertEqual(appleSpeechDotMatch, "TR33 0006 1005 1234 5678 90")

        // 1.2. Ek toleransı ve bulanık eşleme testi
        let suffixMatch = expander.expand(text: "kısa yol ibanı", snippets: snippets)
        XCTAssertEqual(suffixMatch, "TR33 0006 1005 1234 5678 90")

        let fuzzyMatch = expander.expand(text: "kisayol ibn", snippets: snippets)
        XCTAssertEqual(fuzzyMatch, "TR33 0006 1005 1234 5678 90", "Küçük yazım/telaffuz hatasında fuzzy eşleşme çalışmalı.")

        // 2. Cümle içi eşleşme testi
        let sentenceMatch = expander.expand(text: "Lütfen teklifi kısayol mail adresime iletin", snippets: snippets)
        XCTAssertEqual(sentenceMatch, "Lütfen teklifi ornek@sirket.com adresime iletin")

        let sentenceAppleMatch = expander.expand(text: "Lütfen ücreti Kısa yol IBAN hesabıma yollayın", snippets: snippets)
        XCTAssertEqual(sentenceAppleMatch, "Lütfen ücreti TR33 0006 1005 1234 5678 90 hesabıma yollayın")

        // 3. Eşleşmeyen metin bozulmamalı
        let noMatch = expander.expand(text: "Bugün hava çok güzel.", snippets: snippets)
        XCTAssertEqual(noMatch, "Bugün hava çok güzel.")
    }

    func testVoiceSnippetsParsingAndFormatting() {
        let rawText = """
        # Açıklama satırı
        kısayol mail = test@domain.com
        kısayol iban = TR12 3456 7890
        // Başka bir yorum
        """

        let parsed = AppConfig.parseVoiceSnippets(from: rawText)
        XCTAssertEqual(parsed["kısayol mail"], "test@domain.com")
        XCTAssertEqual(parsed["kısayol iban"], "TR12 3456 7890")
        XCTAssertNil(parsed["# Açıklama satırı"])

        let formatted = AppConfig.formatVoiceSnippets(parsed)
        XCTAssertTrue(formatted.contains("kısayol mail = test@domain.com"))
        XCTAssertTrue(formatted.contains("kısayol iban = TR12 3456 7890"))
    }

    func testSoundThemeSynthesizerAndConfig() {
        let sound = SoundManager.shared
        sound.isEnabled = true

        // 4 temanın da hatasız çalması
        let themes = ["modern", "subtle", "tactile", "chimes"]
        for theme in themes {
            sound.play("dictation-start", customTheme: theme, customVolume: 0.5)
            sound.play("paste", customTheme: theme, customVolume: 0.5)
            sound.play("dictation-stop", customTheme: theme, customVolume: 0.5)
            sound.play("cancel", customTheme: theme, customVolume: 0.5)
        }

        // Test Sound fonksiyonu
        sound.testSound(theme: "chimes", volume: 0.7)

        // Config serileştirme kontrolü
        var cfg = AppConfig.defaultConfig
        cfg.sound_theme = "chimes"
        cfg.sound_volume = 0.65
        cfg.enable_app_profiles = true
        cfg.voice_snippets = ["kısayol test": "başarılı"]

        let data = try! JSONEncoder().encode(cfg)
        let decoded = try! JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(decoded.sound_theme, "chimes")
        XCTAssertEqual(decoded.sound_volume, 0.65)
        XCTAssertTrue(decoded.enable_app_profiles)
        XCTAssertEqual(decoded.voice_snippets["kısayol test"], "başarılı")
    }

    func testAppleSpeechLocaleMappingAndANEDetection() {
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "tr"), "tr-TR")
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "nl"), "nl-NL")
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "nl-BE"), "nl-BE")
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "en-GB"), "en-GB")
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "en"), "en-US")
        XCTAssertEqual(appleSpeechLocaleIdentifier(for: "de"), "de-DE")
        XCTAssertEqual(AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS, true)
    }
}


