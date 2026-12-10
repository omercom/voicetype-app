import Accelerate
import Foundation

/// Apple GASR (`compute-ahead` + `utt-detect` cümle kilitleme) yaklaşımından
/// esinlenen, saf Swift CoreML ANE üzerinde canlı akan Qwen3-ASR 1.7B oturumu.
///
/// Kullanıcı daha konuşurken:
///  1. Gelen 40 ms / 100 ms 16 kHz PCM16 paketlerini tamponlar, konuşma enerjisini 40 ms adımlarla izler,
///  2. ~0.60 sn yeni konuşma adımlarında ANE'de önizleme çalıştırıp her tokende
///     HUD'a titreşimsiz canlı metin akıtır,
///  3. LocalAgreement-2: art arda iki önizlemenin uzlaştığı token önekini (son 3 token
///     hariç) kilitler ve bir sonraki geçişte paralel `prefill` ile işler; böylece
///     önizleme ve tuş-bırakma kuyruğu özyinelemeli decode yerine yalnızca yeni
///     konuşulan kısmı üretir,
///  4. Gerçek duraklamada (>= 0.80 sn doğrulanmış sessizlik, GASR `utt-detect`) cümleyi
///     DOĞRUDAN sessizliğin içinden keserek kilitler: son önizleme tüm konuşmayı kapsıyorsa
///     0 ms'de (ANE'ye hiç gitmeden), kapsamıyorsa tek geçişte; böylece uzun diktelerde
///     tuş bırakıldığında yalnızca son cümle çözülür,
///  5. Duraklamasız >= 11.5 sn konuşmada 6-11 sn penceresindeki en uzun sessizlik koşusunun
///     ortasından böler (kelime ortasına, ör. "Post|greSQL", asla düşmez),
///  6. Tuş bırakıldığında (`finishAudio`) son önizlemenin üstüne <=50 ms yeni konuşma
///     eklenmemişse doğrudan önbellekten (0 ms) final sonucu teslim eder.
@available(macOS 15.0, *)
public final class LiveQwenASRStreamSession: LiveStreamSession, @unchecked Sendable {
    private static let sampleRate = Qwen3ASR17BANEEngine.sampleRate
    private static let minPreviewSamples = 8_800           // 0.55 sn (daha erken ilk HUD yansıması)
    private static let minSpeechSamplesForPreview = 3_200  // 0.20 sn gerçek konuşma enerjisi (sessizlikte/yankıda tetikleme)
    private static let previewStrideSamples = 7_200        // Her >=0.45 sn yeni konuşmada akıcı HUD ve erken LocalAgreement kilidi
    private static let longClauseSamples = 184_000         // 11.50 sn duraklamasız konuşmada böl (12 sn tek geçiş sınırının altı)
    private static let longClauseSearchStart = 96_000      // 6.00 sn
    private static let longClauseSearchEnd = 176_000       // 11.00 sn
    private static let pauseCommitMinSamples = 32_000      // 2.00 sn'den kısa tamponlarda duraklama kilidi yok
    private static let pauseCommitMinSpeechSamples = 8_000 // 0.50 sn gerçek konuşma enerjisi şart
    private static let pauseSilenceSamples = 12_800        // >=0.80 sn kesintisiz sessizlikte cümle kilitle
    private static let pauseCommitTailPadSamples = 2_400   // Son konuşma karesinin 0.15 sn ötesinden kes (hece sönümü korunur)
    private static let pureSilenceKeepSamples = 8_000      // Tuş basılı ama konuşma yoksa 0.50 sn sessizlik tut
    private static let cacheHitToleranceSamples = 800      // <=50 ms farkta 0 ms önbellek isabeti
    private static let rmsFrameSamples = 640               // 40 ms
    private static let speechRMSThreshold: Float = 0.004   // Sessiz MacBook Air hece sonlarını korur
    private static let prefixSafetyMarginTokens = 3        // Türkçe ek/ekleme esnekliği için son 3 token kilitlenmez
    private static let finalExtraMarginTokens = 2          // Final geçişte ek güvenlik (doğruluk > 44 ms)
    private static let maxForcedTailSamples = 192_000      // 12 sn tek geçiş sınırı
    private static let partialEmitMinInterval: TimeInterval = 0.04

    public let modelID: String
    public let language: String
    public let customVocabulary: String

    private weak var transcriber: QwenASRTranscriber?
    private let modelDirectory: URL?
    private let onInterim: ((String) -> Void)?
    private let completion: (TranscriptionResult) -> Void

    private let lock = NSLock()
    private var activeSamples: [Float] = []
    private var committedText = ""
    private var lastPreviewText = ""
    private var lastDecodedSampleCount = 0
    private var lastSpeechEndSampleCount = 0
    private var activeSpeechSampleCount = 0
    private var previousPreviewTokens: [Int32] = []
    private var agreedPrefixTokens: [Int32] = []
    private var emittedActiveLen = 0
    private var lastEmittedText = ""
    private var lastPartialEmitUptime: TimeInterval = 0
    private var previewInFlight = false
    private var finishRequested = false
    private var cancelled = false
    private var terminal = false
    private var finishTime: TimeInterval?
    private let startTime = ProcessInfo.processInfo.systemUptime

    init(
        transcriber: QwenASRTranscriber,
        model: String,
        language: String,
        customVocabulary: String,
        modelDirectory: URL? = nil,
        onInterim: ((String) -> Void)?,
        completion: @escaping (TranscriptionResult) -> Void
    ) {
        self.transcriber = transcriber
        self.modelID = QwenASRTranscriber.effectiveModelID(model)
        self.language = language
        self.customVocabulary = customVocabulary
        self.modelDirectory = modelDirectory
        self.onInterim = onInterim
        self.completion = completion
        self.activeSamples.reserveCapacity(196_000)
    }

    public func sendAudioChunk(_ chunk: Data) {
        guard !chunk.isEmpty else { return }

        let newFrameCount = chunk.count / MemoryLayout<Int16>.size
        guard newFrameCount > 0 else { return }

        var incomingFloats = [Float](repeating: 0, count: newFrameCount)
        let scale: Float = 1.0 / 32768.0
        chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<newFrameCount {
                let s = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian
                incomingFloats[i] = Float(s) * scale
            }
        }

        lock.lock()
        guard !finishRequested, !cancelled, !terminal else {
            lock.unlock()
            return
        }

        let prevCount = activeSamples.count
        activeSamples.append(contentsOf: incomingFloats)
        let totalCount = activeSamples.count

        // Yeni gelen sesi 40 ms adımlarla tara: konuşma sınırını ve konuşma enerjisini izle.
        var scanIdx = max(0, prevCount - (prevCount % Self.rmsFrameSamples))
        while scanIdx + Self.rmsFrameSamples <= totalCount {
            let rms = Qwen3ASR17BANEEngine.computeRMS(activeSamples[scanIdx..<(scanIdx + Self.rmsFrameSamples)])
            if rms >= Self.speechRMSThreshold {
                lastSpeechEndSampleCount = scanIdx + Self.rmsFrameSamples
                activeSpeechSampleCount += Self.rmsFrameSamples
            }
            scanIdx += Self.rmsFrameSamples
        }
        if totalCount - scanIdx >= 160 {
            let rms = Qwen3ASR17BANEEngine.computeRMS(activeSamples[scanIdx..<totalCount])
            if rms >= Self.speechRMSThreshold {
                lastSpeechEndSampleCount = totalCount
            }
        }

        // Saf sessizlik: tuş basılı ama konuşma yok -> tamponu sınırlı tut (konuşma başlayınca bağlam taşmasın).
        if !previewInFlight,
           activeSamples.count >= Self.longClauseSamples,
           activeSpeechSampleCount < Self.minSpeechSamplesForPreview {
            let trim = activeSamples.count - Self.pureSilenceKeepSamples
            if trim > 0 {
                activeSamples.removeFirst(trim)
                lastDecodedSampleCount = 0
                lastSpeechEndSampleCount = max(0, lastSpeechEndSampleCount - trim)
                activeSpeechSampleCount = Self.countSpeechSamples(in: activeSamples)
                lastPreviewText = ""
                previousPreviewTokens = []
                agreedPrefixTokens = []
                emittedActiveLen = 0
            }
        }

        // Anında (0 ms) duraklama kilidi: son önizleme tüm konuşmayı kapsıyorsa ANE'ye hiç gitmeden kilitle.
        var instantCommitToEmit: String?
        if !previewInFlight,
           isPauseCommitReadyLocked(),
           lastDecodedSampleCount > 0,
           !lastPreviewText.isEmpty,
           lastSpeechEndSampleCount <= lastDecodedSampleCount + Self.cacheHitToleranceSamples {
            let cutPoint = min(activeSamples.count, lastSpeechEndSampleCount + Self.pauseCommitTailPadSamples)
            instantCommitToEmit = commitActiveClauseLocked(cleanedText: lastPreviewText, cutPoint: cutPoint)
        }

        let shouldSchedule = shouldSchedulePreviewLocked()
        if shouldSchedule {
            previewInFlight = true
        }
        lock.unlock()

        if let instantCommitToEmit {
            emitInterim(instantCommitToEmit)
        }
        if shouldSchedule {
            dispatchPreviewPass()
        }
    }

    public func finishAudio() {
        lock.lock()
        if finishTime == nil {
            finishTime = ProcessInfo.processInfo.systemUptime
        }
        guard !terminal, !cancelled else {
            lock.unlock()
            return
        }
        let alreadyRequested = finishRequested
        finishRequested = true
        lock.unlock()

        guard !alreadyRequested else { return }

        guard let transcriber else {
            completeWithResult(text: "", error: "Deşifre motoru kullanılamıyor.")
            return
        }

        transcriber.enqueueEngineWork(model: modelID, modelDirectory: modelDirectory) { [weak self] engineResult in
            guard let self else { return }
            self.runFinalization(engineResult: engineResult)
        }
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        finishRequested = true
        terminal = true
        activeSamples.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    // MARK: - Preview & Clause Commitment Loop

    /// Kilit altında çağrılır: konuşma bitti ve >= 0.80 sn kesintisiz sessizlik doğrulandı mı?
    private func isPauseCommitReadyLocked() -> Bool {
        let total = activeSamples.count
        return total >= Self.pauseCommitMinSamples &&
            activeSpeechSampleCount >= Self.pauseCommitMinSpeechSamples &&
            lastSpeechEndSampleCount > 0 &&
            total - lastSpeechEndSampleCount >= Self.pauseSilenceSamples
    }

    /// Kilit altında çağrılır: cümleyi kilitler, `[0..<cutPoint]` sesini tampondan düşer ve cümle
    /// durumunu (LocalAgreement önekleri dahil) sıfırlar. Dönen değer HUD'a yayınlanacak kilitli metindir.
    private func commitActiveClauseLocked(cleanedText: String, cutPoint: Int) -> String? {
        if !cleanedText.isEmpty {
            committedText = Self.joinText(committedText, cleanedText)
        }
        let removeCount = min(max(0, cutPoint), activeSamples.count)
        if removeCount > 0 {
            activeSamples.removeFirst(removeCount)
        }
        lastDecodedSampleCount = 0
        lastSpeechEndSampleCount = max(0, lastSpeechEndSampleCount - removeCount)
        activeSpeechSampleCount = Self.countSpeechSamples(in: activeSamples)
        lastPreviewText = ""
        previousPreviewTokens = []
        agreedPrefixTokens = []
        emittedActiveLen = 0
        return committedText.isEmpty ? nil : committedText
    }

    private func shouldSchedulePreviewLocked() -> Bool {
        guard !previewInFlight, !finishRequested, !cancelled, !terminal else { return false }
        let total = activeSamples.count
        if total >= Self.longClauseSamples, activeSpeechSampleCount >= Self.minSpeechSamplesForPreview {
            return true
        }
        if isPauseCommitReadyLocked() {
            return true
        }
        guard total >= Self.minPreviewSamples,
              activeSpeechSampleCount >= Self.minSpeechSamplesForPreview else { return false }
        guard total - lastDecodedSampleCount >= Self.previewStrideSamples else { return false }
        return lastSpeechEndSampleCount > lastDecodedSampleCount
    }

    private func dispatchPreviewPass() {
        guard let transcriber else {
            markPreviewFinished(reschedule: false)
            return
        }

        transcriber.enqueueEngineWork(model: modelID, modelDirectory: modelDirectory) { [weak self] engineResult in
            guard let self else { return }

            switch engineResult {
            case .failure:
                self.markPreviewFinished(reschedule: false)
            case .success(let engine):
                self.executePreviewPass(with: engine)
            }
        }
    }

    /// Üç kipten biri çalışır:
    ///  1. Duraklama kilidi (utt-detect): konuşma bitti, >= 0.80 sn sessizlik doğrulandı.
    ///  2. Duraklamasız uzun konuşma: >= 11.5 sn -> en uzun sessizlik koşusunun ortasından böl.
    ///  3. Normal canlı önizleme (LocalAgreement-2 + HUD akışı).
    private func executePreviewPass(with engine: Qwen3ASR17BANEEngine) {
        lock.lock()
        guard !finishRequested, !cancelled, !terminal else {
            previewInFlight = false
            lock.unlock()
            return
        }

        // Kip 1 — Duraklama kilidi
        if isPauseCommitReadyLocked() {
            let cutIdx = min(activeSamples.count, lastSpeechEndSampleCount + Self.pauseCommitTailPadSamples)

            if lastDecodedSampleCount > 0,
               !lastPreviewText.isEmpty,
               lastSpeechEndSampleCount <= lastDecodedSampleCount + Self.cacheHitToleranceSamples {
                // Son önizleme tüm konuşmayı kapsıyor: ANE'ye gitmeden 0 ms'de kilitle.
                let toEmit = commitActiveClauseLocked(cleanedText: lastPreviewText, cutPoint: cutIdx)
                let resched = shouldSchedulePreviewLocked()
                previewInFlight = resched
                lock.unlock()
                if let toEmit {
                    emitInterim(toEmit)
                }
                if resched {
                    dispatchPreviewPass()
                }
                return
            }

            if cutIdx <= Self.maxForcedTailSamples {
                // Kesim noktası tüm konuşmayı kapsadığından uzlaşılmış önek güvenle zorlanabilir.
                let forced: [Int32] = (agreedPrefixTokens.count > Self.finalExtraMarginTokens && lastDecodedSampleCount <= cutIdx)
                    ? Array(agreedPrefixTokens.dropLast(Self.finalExtraMarginTokens))
                    : []
                let slice = Array(activeSamples[0..<cutIdx])
                let committedPrefix = committedText
                lock.unlock()
                commitClause(
                    engine: engine,
                    samples: slice,
                    cutIdx: cutIdx,
                    forcedPrefix: forced,
                    committedPrefix: committedPrefix,
                    streamPartials: true
                )
                return
            }
            // cutIdx tek geçiş sınırını aşıyorsa aşağıdaki uzun konuşma kipine düşer.
        }

        // Kip 2 — Duraklamasız uzun konuşma: kelime ortasına düşmeyen sessizlikte böl.
        if activeSamples.count >= Self.longClauseSamples {
            let cutIdx = Qwen3ASR17BANEEngine.bestSilenceCutIndex(
                in: activeSamples,
                searchStart: Self.longClauseSearchStart,
                searchEnd: Self.longClauseSearchEnd,
                silenceThreshold: Self.speechRMSThreshold
            )
            let slice = Array(activeSamples[0..<cutIdx])
            let committedPrefix = committedText
            lock.unlock()
            // Kilitli önek burada kullanılmaz: önek kesim noktasını aşan kelimeler içerebilir ve
            // kalan ses bir sonraki cümlede yeniden çözüleceği için kelime tekrarı oluşturur.
            commitClause(
                engine: engine,
                samples: slice,
                cutIdx: cutIdx,
                forcedPrefix: [],
                committedPrefix: committedPrefix,
                streamPartials: false
            )
            return
        }

        // Kip 3 — Normal canlı önizleme
        let snapshotCount = activeSamples.count
        let snapshotSlice = activeSamples
        let committedPrefix = committedText
        let forcedPrefix = agreedPrefixTokens
        lock.unlock()

        do {
            let result = try engine.transcribeSingleSegmentWithTokens(
                snapshotSlice,
                language: language,
                customVocabulary: customVocabulary,
                forcedPrefixTokens: forcedPrefix,
                maxNewTokens: 160,
                logMetrics: false,
                isCancelled: { [weak self] in
                    self?.shouldAbortPreview() ?? true
                },
                onPartialText: { [weak self] partial in
                    self?.handleIncrementalPartial(partial, committedPrefix: committedPrefix)
                }
            )

            let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isListEcho = Self.looksLikeVocabularyListEcho(cleaned, vocabulary: customVocabulary)
            let isLooseEcho = Self.looksLikeVocabularyEcho(cleaned, vocabulary: customVocabulary)
            var textToEmit: String? = nil

            lock.lock()
            guard !finishRequested, !cancelled, !terminal else {
                previewInFlight = false
                lock.unlock()
                return
            }

            lastDecodedSampleCount = snapshotCount

            if cleaned.isEmpty || isListEcho {
                // Sessizlikte/yankıda modelin sözlüğü tekrar etmesi: önbelleğe veya uzlaşmaya alma.
                lastPreviewText = ""
                previousPreviewTokens = []
                agreedPrefixTokens = []
            } else {
                lastPreviewText = cleaned

                // LocalAgreement-2: iki ardışık önizlemenin ortak token önekini (son N token hariç) kilitle.
                let lcp = Self.longestCommonPrefix(previousPreviewTokens, result.tokens)
                let lockLen = max(agreedPrefixTokens.count, max(0, lcp - Self.prefixSafetyMarginTokens))
                agreedPrefixTokens = Array(result.tokens.prefix(lockLen))
                previousPreviewTokens = result.tokens
            }

            if isPauseCommitReadyLocked(),
               !cleaned.isEmpty,
               !isListEcho,
               lastSpeechEndSampleCount <= snapshotCount + Self.cacheHitToleranceSamples {
                // Önizleme tüm konuşmayı kapsadı ve ardından >= 0.80 sn sessizlik var: cümleyi kilitle.
                let cutIdx = min(activeSamples.count, lastSpeechEndSampleCount + Self.pauseCommitTailPadSamples)
                textToEmit = commitActiveClauseLocked(cleanedText: cleaned, cutPoint: cutIdx)
            } else if !cleaned.isEmpty, !isLooseEcho {
                emittedActiveLen = cleaned.count
                textToEmit = Self.joinText(committedText, cleaned)
            }

            let resched = shouldSchedulePreviewLocked()
            previewInFlight = resched
            lock.unlock()

            if let textToEmit {
                emitInterim(textToEmit)
            }
            if resched {
                dispatchPreviewPass()
            }
        } catch {
            markPreviewFinished(reschedule: false)
        }
    }

    /// Kip 1/2 ortak gövdesi: `samples` tek geçişte çözülür, cümle kilitlenir ve `cutIdx`'e kadar olan
    /// ses tampondan düşülür; sonrasında gelen konuşma bir sonraki cümlenin başı olarak korunur.
    private func commitClause(
        engine: Qwen3ASR17BANEEngine,
        samples: [Float],
        cutIdx: Int,
        forcedPrefix: [Int32],
        committedPrefix: String,
        streamPartials: Bool
    ) {
        do {
            var partialCallback: ((String) -> Void)?
            if streamPartials {
                partialCallback = { [weak self] partial in
                    self?.handleIncrementalPartial(partial, committedPrefix: committedPrefix)
                }
            }
            let result = try engine.transcribeSingleSegmentWithTokens(
                samples,
                language: language,
                customVocabulary: customVocabulary,
                forcedPrefixTokens: forcedPrefix,
                maxNewTokens: 160,
                logMetrics: false,
                isCancelled: { [weak self] in
                    self?.shouldAbortPreview() ?? true
                },
                onPartialText: partialCallback
            )

            var cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.looksLikeVocabularyListEcho(cleaned, vocabulary: customVocabulary) {
                cleaned = ""
            }

            lock.lock()
            guard !finishRequested, !cancelled, !terminal else {
                previewInFlight = false
                lock.unlock()
                return
            }
            let toEmit = commitActiveClauseLocked(cleanedText: cleaned, cutPoint: cutIdx)
            let resched = shouldSchedulePreviewLocked()
            previewInFlight = resched
            lock.unlock()

            if let toEmit {
                emitInterim(toEmit)
            }
            if resched {
                dispatchPreviewPass()
            }
        } catch {
            markPreviewFinished(reschedule: false)
        }
    }

    private func handleIncrementalPartial(_ partial: String, committedPrefix: String, ignoreAbort: Bool = false) {
        let cleaned = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !Self.looksLikeVocabularyEcho(cleaned, vocabulary: customVocabulary) else { return }

        lock.lock()
        guard ignoreAbort || (!finishRequested && !cancelled && !terminal) else {
            lock.unlock()
            return
        }
        guard !cancelled && !terminal else {
            lock.unlock()
            return
        }
        // Büyüyen kayan tamponu veya kuyruk geçişini yeniden çözerken görsel küçülme/titremeyi önle.
        guard cleaned.count >= max(1, emittedActiveLen) else {
            lock.unlock()
            return
        }
        // HUD'u ana iş parçacığında 50 Hz'de boğmamak için yayınları ~40 ms ile sınırla.
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPartialEmitUptime >= Self.partialEmitMinInterval else {
            lock.unlock()
            return
        }
        lastPartialEmitUptime = now
        emittedActiveLen = max(emittedActiveLen, cleaned.count)
        let fullText = Self.joinText(committedPrefix, cleaned)
        lock.unlock()

        emitInterim(fullText)
    }

    private func shouldAbortPreview() -> Bool {
        lock.lock()
        let abort = finishRequested || cancelled || terminal
        lock.unlock()
        return abort
    }

    private func markPreviewFinished(reschedule: Bool) {
        lock.lock()
        let resched = reschedule ? shouldSchedulePreviewLocked() : false
        previewInFlight = resched
        lock.unlock()
        if resched {
            dispatchPreviewPass()
        }
    }

    // MARK: - Finalization

    private func runFinalization(engineResult: Result<Qwen3ASR17BANEEngine, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        let samples = activeSamples
        let committed = committedText
        let cachedPreview = lastPreviewText
        let decodedCount = lastDecodedSampleCount
        let speechEnd = lastSpeechEndSampleCount
        let speechCount = activeSpeechSampleCount
        let agreed = agreedPrefixTokens
        lock.unlock()

        // Son tamamlanan önizlemenin ardından yalnızca sessizlik / <=50 ms konuşma kaldıysa sıfır gecikmeli isabet
        if decodedCount > 0,
           !cachedPreview.isEmpty,
           speechEnd <= decodedCount + Self.cacheHitToleranceSamples {
            let finalText = Self.joinText(committed, cachedPreview)
            print("[Qwen3-ANE] ⚡ Canlı önbellek isabeti (0 ms kuyruk deşifresi, uzunluk=\(finalText.count)).")
            completeWithResult(text: finalText, error: nil)
            return
        }

        // Kalan kuyrukta konuşma yoksa (veya duraklama kilidinden sonra yalnızca tuş tıkı kaldıysa)
        // kilitli cümleleri hemen teslim et.
        if speechEnd <= 0 || samples.count < 1600 || (!committed.isEmpty && speechCount < 1_280) {
            completeWithResult(text: committed, error: nil)
            return
        }

        switch engineResult {
        case .failure(let error):
            completeWithResult(text: "", error: error.localizedDescription)
        case .success(let engine):
            do {
                var tailText: String
                if samples.count <= Self.maxForcedTailSamples, agreed.count > Self.finalExtraMarginTokens {
                    // Hızlı kuyruk: uzlaşılmış önek paralel prefill ile işlenir, yalnızca yeni konuşma decode edilir.
                    let forced = Array(agreed.dropLast(Self.finalExtraMarginTokens))
                    tailText = try engine.transcribeSingleSegmentWithTokens(
                        samples,
                        language: language,
                        customVocabulary: customVocabulary,
                        forcedPrefixTokens: forced,
                        maxNewTokens: 160,
                        logMetrics: true,
                        isCancelled: { [weak self] in
                            self?.isCancelled() ?? true
                        },
                        onPartialText: { [weak self] partial in
                            self?.handleIncrementalPartial(partial, committedPrefix: committed, ignoreAbort: true)
                        }
                    ).text
                } else {
                    tailText = try engine.transcribeSamples(
                        samples,
                        language: language,
                        customVocabulary: customVocabulary,
                        isCancelled: { [weak self] in
                            self?.isCancelled() ?? true
                        },
                        onPartialText: { [weak self] partial in
                            self?.handleIncrementalPartial(partial, committedPrefix: committed, ignoreAbort: true)
                        }
                    )
                }
                if Self.looksLikeVocabularyListEcho(tailText, vocabulary: customVocabulary) {
                    tailText = ""
                }
                let finalText = Self.joinText(committed, tailText)
                completeWithResult(text: finalText, error: nil)
            } catch is CancellationError {
                completeWithResult(text: "", error: QwenASRTranscriberError.cancelled.localizedDescription)
            } catch {
                completeWithResult(text: "", error: error.localizedDescription)
            }
        }
    }

    private func isCancelled() -> Bool {
        lock.lock()
        let c = cancelled
        lock.unlock()
        return c
    }

    private func emitInterim(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        let duplicate = (trimmed == lastEmittedText)
        if !duplicate {
            lastEmittedText = trimmed
        }
        lock.unlock()
        guard !duplicate else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCancelled() else { return }
            self.onInterim?(trimmed)
        }
    }

    private func completeWithResult(text: String, error: String?) {
        lock.lock()
        guard !terminal else {
            lock.unlock()
            return
        }
        terminal = true
        let wasCancelled = cancelled
        let fTime = finishTime ?? startTime
        activeSamples.removeAll(keepingCapacity: false)
        lock.unlock()

        guard !wasCancelled else { return }
        let latency = max(0, ProcessInfo.processInfo.systemUptime - fTime)
        let result = TranscriptionResult(
            success: error == nil,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            latency: latency,
            error: error,
            provider: "qwen_asr",
            model: modelID
        )
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCancelled() else { return }
            self.completion(result)
        }
    }

    // MARK: - Helpers

    private static func joinText(_ a: String, _ b: String) -> String {
        Qwen3ASR17BANEEngine.joinTranscriptSegments(a, b)
    }

    private static func longestCommonPrefix(_ a: [Int32], _ b: [Int32]) -> Int {
        let n = min(a.count, b.count)
        var i = 0
        while i < n, a[i] == b[i] {
            i += 1
        }
        return i
    }

    private static func countSpeechSamples(in samples: [Float]) -> Int {
        var count = 0
        var idx = 0
        while idx + rmsFrameSamples <= samples.count {
            if Qwen3ASR17BANEEngine.computeRMS(samples[idx..<(idx + rmsFrameSamples)]) >= speechRMSThreshold {
                count += rmsFrameSamples
            }
            idx += rmsFrameSamples
        }
        return count
    }

    private static func normalizedVocabulary(_ vocabulary: String) -> String {
        vocabulary
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
            .lowercased()
    }

    /// HUD yarım metni için gevşek eşleşme: sözlüğün başlangıcını (tek terim dahil) gizler.
    private static func looksLikeVocabularyEcho(_ text: String, vocabulary: String) -> Bool {
        let vocab = normalizedVocabulary(vocabulary)
        guard !vocab.isEmpty else { return false }
        let normText = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normText.isEmpty else { return false }
        return vocab.hasPrefix(normText) || normText.hasPrefix(vocab)
    }

    /// Final/önbellek/kilit için sıkı eşleşme: yalnızca virgüllü sözlük LİSTESİ yankısı sayılır;
    /// kullanıcının tek bir sözlük terimini dikte etmesi (ör. "Docker") asla bastırılmaz.
    private static func looksLikeVocabularyListEcho(_ text: String, vocabulary: String) -> Bool {
        let vocab = normalizedVocabulary(vocabulary)
        guard !vocab.isEmpty else { return false }
        let normText = text
            .trimmingCharacters(in: CharacterSet(charactersIn: " \n\t.;:"))
            .lowercased()
        guard normText.contains(",") else { return false }
        return vocab.hasPrefix(normText) || normText.hasPrefix(vocab)
    }
}
