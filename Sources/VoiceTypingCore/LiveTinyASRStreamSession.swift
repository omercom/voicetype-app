import CTinyASR
import Foundation

/// TinyASR (`TelegramMessenger/TinyASR`) canlı akış + ikinci geçiş (`beam=4`) dikte oturumu.
///
/// Çalışma akışı:
/// 1. `AudioRecorder`'dan gelen 16 kHz Int16 PCM paketlerini Accelerate SIMD ile `[-1, 1]`
///    Float32'ye çevirir ve yüksek öncelikli tek seri kuyrukta `tinyasr_session_push` çağırır.
/// 2. Açık cümledeki canlı kısmi kelimeleri (`partial`) ve kilitlenen cümleleri (`commit`)
///    HUD'a anında yansıtır; Özel Sözlük (`custom_vocabulary`) + aktif pencere bağlamı
///    `tinyasr_session_set_context` ile BPE seviyesinde önyargılanır.
/// 3. `language == "auto"` ve birden fazla dil paketi kuruluysa ilk ~1.0 sn konuşmada
///    `tinylid_detect` ile dili otomatik belirler, eşleşen paketin akışını açar ve tamponu
///    anında oynatır.
/// 4. Tuş bırakıldığında (`finishAudio`) `tinyasr_session_finish` çağrılır; TinyASR tam
///    bağlamlı `beam=4` ikinci geçişi (ve varsa `tinypar` paragraflamasını) tamamlayıp
///    kesin metni teslim eder.
public final class LiveTinyASRStreamSession: LiveStreamSession, @unchecked Sendable {
    private static let autoDetectMinSamples = 16_000        // 1.0 sn (auto dil algılama için)
    private static let autoDetectMaxSamples = 40_000        // 2.5 sn üst sınır
    private static let partialEmitMinInterval: TimeInterval = 0.03

    private weak var transcriber: TinyASRTranscriber?
    private let requestedLanguage: String
    private let customVocabulary: String
    private let targetContext: TargetContext?
    private let modelDirectory: URL?
    private let onInterim: ((String) -> Void)?
    private let completion: (TranscriptionResult) -> Void

    private let sessionQueue = DispatchQueue(label: "voicetyping.tinyasr.live", qos: .userInitiated)

    // Yalnızca `sessionQueue` üzerinden erişilen oturum durumu
    private var loadedModel: TinyASRLoadedModel?
    private var sessionPtr: OpaquePointer?
    private var resolvedLanguage: String = "tr"
    private var accumulator = TinyASRTranscriptAccumulator()
    private var pendingAutoSamples: [Float] = []
    private var scratchSamples: [Float] = []
    private var lastEmittedInterim: String = ""
    private var lastEmitUptime: TimeInterval = 0
    private var finishRequested = false
    private var cancelled = false
    private var completed = false
    private let startUptime = ProcessInfo.processInfo.systemUptime
    private var finishUptime: TimeInterval?

    private var needsAutoDetect: Bool {
        guard TinyASRTranscriber.normalizeLanguageCode(requestedLanguage) == "auto" else { return false }
        let installed = TinyASRTranscriber.installedPacks(in: modelDirectory)
        let totalLangs = Set(installed.flatMap(\.languages))
        return totalLangs.count > 1 && TinyASRTranscriber.isLIDInstalled(in: modelDirectory)
    }

    init(
        transcriber: TinyASRTranscriber,
        language: String,
        customVocabulary: String,
        targetContext: TargetContext?,
        modelDirectory: URL?,
        onInterim: ((String) -> Void)?,
        completion: @escaping (TranscriptionResult) -> Void
    ) {
        self.transcriber = transcriber
        self.requestedLanguage = language
        self.customVocabulary = customVocabulary
        self.targetContext = targetContext
        self.modelDirectory = modelDirectory
        self.onInterim = onInterim
        self.completion = completion
        self.scratchSamples.reserveCapacity(4_096)

        // Sabit dil seçiliyse ilk ses gelmeden hemen oturumu aç (0 ms ilk paket gecikmesi).
        if !needsAutoDetect {
            sessionQueue.async { [weak self] in
                guard let self, !self.cancelled, !self.completed else { return }
                do {
                    try self.openSessionLocked(language: self.requestedLanguage, forcedPackID: nil)
                } catch {
                    self.completeLocked(TranscriptionResult(
                        success: false,
                        text: "",
                        latency: 0,
                        error: error.localizedDescription,
                        provider: "tinyasr",
                        model: TinyASRTranscriber.preferredPack(for: self.requestedLanguage, in: self.modelDirectory).id
                    ))
                }
            }
        }
    }

    public func sendAudioChunk(_ chunk: Data) {
        guard !chunk.isEmpty else { return }

        sessionQueue.async { [weak self] in
            guard let self, !self.cancelled, !self.finishRequested, !self.completed else { return }

            // Sıcak yolda sıfır ek tahsis: PCM16 -> Float32 doğrudan scratch tampona yazılır.
            TinyASRTranscriber.pcm16ToFloat32(chunk, into: &self.scratchSamples)
            guard !self.scratchSamples.isEmpty else { return }

            if self.sessionPtr == nil {
                if self.needsAutoDetect {
                    self.pendingAutoSamples.append(contentsOf: self.scratchSamples)
                    if self.pendingAutoSamples.count >= Self.autoDetectMinSamples {
                        self.resolveAutoSessionLocked(forceFallback: self.pendingAutoSamples.count >= Self.autoDetectMaxSamples)
                    }
                    return
                }
                do {
                    try self.openSessionLocked(language: self.requestedLanguage, forcedPackID: nil)
                } catch {
                    self.completeLocked(TranscriptionResult(
                        success: false,
                        text: "",
                        latency: 0,
                        error: error.localizedDescription,
                        provider: "tinyasr",
                        model: TinyASRTranscriber.preferredPack(for: self.requestedLanguage, in: self.modelDirectory).id
                    ))
                    return
                }
            }

            self.pushSamplesLocked(self.scratchSamples)
        }
    }

    public func finishAudio() {
        let now = ProcessInfo.processInfo.systemUptime
        sessionQueue.async { [weak self] in
            guard let self, !self.cancelled, !self.finishRequested, !self.completed else { return }
            self.finishRequested = true
            self.finishUptime = now

            // Oto-algılama henüz tetiklenmeden tuş bırakıldıysa eldeki tamponla algıla ve çalıştır.
            if self.sessionPtr == nil {
                if !self.pendingAutoSamples.isEmpty {
                    self.resolveAutoSessionLocked(forceFallback: true)
                } else {
                    self.completeLocked(TranscriptionResult(
                        success: true,
                        text: "",
                        latency: 0,
                        provider: "tinyasr",
                        model: self.modelTagLocked()
                    ))
                    return
                }
            }

            guard let session = self.sessionPtr else {
                // resolveAutoSessionLocked zaten hata ile tamamlamış olabilir
                if !self.completed {
                    self.completeLocked(TranscriptionResult(
                        success: true,
                        text: "",
                        latency: 0,
                        provider: "tinyasr",
                        model: self.modelTagLocked()
                    ))
                }
                return
            }

            if let cJson = tinyasr_session_finish(session) {
                let json = String(cString: cJson)
                _ = self.accumulator.applyEventsJSON(json)
            }

            let finalText = self.accumulator.finalCommittedText
            let latency = max(0, ProcessInfo.processInfo.systemUptime - (self.finishUptime ?? self.startUptime))
            let modelTag = self.modelTagLocked()
            self.freeSessionLocked()
            self.completeLocked(TranscriptionResult(
                success: true,
                text: finalText,
                latency: latency,
                provider: "tinyasr",
                model: modelTag
            ))
            self.transcriber?.noteSessionFinished()
        }
    }

    public func cancel() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            self.pendingAutoSamples.removeAll(keepingCapacity: false)
            self.freeSessionLocked()
            self.completed = true
            self.transcriber?.noteSessionFinished()
        }
    }

    // MARK: - İç Yardımcılar (`sessionQueue` üzerinde)

    private func resolveAutoSessionLocked(forceFallback: Bool) {
        guard let transcriber else { return }
        if let detected = transcriber.detectInstalledLanguage(in: pendingAutoSamples, in: modelDirectory) {
            do {
                try openSessionLocked(language: detected.lang, forcedPackID: detected.pack.id)
                let buffered = pendingAutoSamples
                pendingAutoSamples.removeAll(keepingCapacity: false)
                pushSamplesLocked(buffered)
            } catch {
                completeLocked(TranscriptionResult(
                    success: false,
                    text: "",
                    latency: 0,
                    error: error.localizedDescription,
                    provider: "tinyasr",
                    model: detected.pack.id
                ))
            }
        } else if forceFallback {
            do {
                try openSessionLocked(language: "auto", forcedPackID: nil)
                let buffered = pendingAutoSamples
                pendingAutoSamples.removeAll(keepingCapacity: false)
                pushSamplesLocked(buffered)
            } catch {
                completeLocked(TranscriptionResult(
                    success: false,
                    text: "",
                    latency: 0,
                    error: error.localizedDescription,
                    provider: "tinyasr",
                    model: TinyASRTranscriber.defaultPackID
                ))
            }
        }
    }

    private func openSessionLocked(language: String, forcedPackID: String?) throws {
        guard let transcriber else {
            throw TinyASRTranscriberError.cancelled
        }

        let model: TinyASRLoadedModel
        let lang: String
        if let forcedPackID {
            model = try transcriber.loadOrReuseModel(packID: forcedPackID, in: modelDirectory)
            lang = model.matchingLanguageCode(for: language) ?? model.supportedLanguages.first ?? language
        } else {
            let loaded = try transcriber.loadOrReuseModel(for: language, in: modelDirectory)
            model = loaded.model
            lang = loaded.resolvedLang
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        // beam=0 -> varsayılan beam=4 ikinci geçiş, low_cpu=0 -> tam doğruluk
        guard let ptr = lang.withCString({ langC in
            tinyasr_session_new(model.pointer, langC, nil, 0, 0, &errBuf, errBuf.count)
        }) else {
            let reason = String(cString: errBuf)
            throw TinyASRTranscriberError.inferenceFailed(reason.isEmpty ? "Akış oturumu başlatılamadı." : reason)
        }

        let bias = TinyASRTranscriber.buildContextBiasText(
            customVocabulary: customVocabulary,
            targetContext: targetContext
        )
        if bias.title != nil || bias.description != nil {
            withOptionalCString(bias.title) { titleC in
                withOptionalCString(bias.description) { descC in
                    tinyasr_session_set_context(ptr, titleC, descC, nil, 0)
                }
            }
        }

        self.loadedModel = model
        self.sessionPtr = ptr
        if let cLang = tinyasr_session_lang(ptr) {
            self.resolvedLanguage = String(cString: cLang)
        } else {
            self.resolvedLanguage = lang
        }
    }

    private func pushSamplesLocked(_ samples: [Float]) {
        guard let session = sessionPtr, !samples.isEmpty else { return }
        let jsonString: String? = samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            guard let cJson = tinyasr_session_push(session, base, buf.count) else { return nil }
            return String(cString: cJson)
        }

        guard let jsonString, accumulator.applyEventsJSON(jsonString) else { return }
        let interim = accumulator.currentInterimText
        guard !interim.isEmpty, interim != lastEmittedInterim else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEmitUptime >= Self.partialEmitMinInterval || lastEmittedInterim.isEmpty {
            lastEmittedInterim = interim
            lastEmitUptime = now
            if let onInterim {
                DispatchQueue.main.async { onInterim(interim) }
            }
        }
    }

    private func modelTagLocked() -> String {
        if let loadedModel {
            return "tinyasr/\(loadedModel.packID):\(resolvedLanguage)"
        }
        return "tinyasr/\(TinyASRTranscriber.preferredPack(for: requestedLanguage, in: modelDirectory).id)"
    }

    private func freeSessionLocked() {
        if let ptr = sessionPtr {
            tinyasr_session_free(ptr)
            sessionPtr = nil
        }
        loadedModel = nil
        scratchSamples.removeAll(keepingCapacity: false)
        pendingAutoSamples.removeAll(keepingCapacity: false)
    }

    private func completeLocked(_ result: TranscriptionResult) {
        guard !completed else { return }
        completed = true
        let callback = completion
        DispatchQueue.main.async {
            callback(result)
        }
    }

    deinit {
        if let ptr = sessionPtr {
            tinyasr_session_free(ptr)
        }
    }
}
