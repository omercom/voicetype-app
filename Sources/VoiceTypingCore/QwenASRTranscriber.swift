import CoreML
import Foundation

public enum QwenASRTranscriberError: LocalizedError {
    case unsupportedOS
    case notInstalled(String)
    case cancelled
    case inferenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "Qwen3-ASR 1.7B ANE için macOS 15.0+ gereklidir."
        case .notInstalled(let detail):
            return detail
        case .cancelled:
            return "Kayıt iptal edildi."
        case .inferenceFailed(let detail):
            return "Qwen3-ASR 1.7B ANE hatası: \(detail)"
        }
    }
}

/// Qwen3-ASR ANE motorunun yükleme durumu. İlk açılışta ANE derlemesi ~1 dk sürebilir; UI (menü / HUD /
/// ayarlar) bu durumu sessiz takılma yerine açık bir "hazırlanıyor" bilgisi olarak gösterebilsin.
public enum QwenASREngineState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case failed(String)
}

public final class QwenASRTranscriber {
    public static let defaultModelID = "local/qwen3-asr-1.7b-ane-tr"
    public static let fastModelID = "local/qwen3-asr-0.6b-ane-tr"
    public static let defaultModel = defaultModelID

    private let stateQueue = DispatchQueue(label: "voicetyping.qwen3.ane.state", qos: .userInitiated)
    private var cachedEngine: AnyObject?
    private var cachedModelDir: URL?
    private var cancelRequested = false

    private let stateLock = NSLock()
    private var _engineState: QwenASREngineState = .idle
    private var _activeTargetDir: URL?
    private var _onEngineStateChanged: ((QwenASREngineState) -> Void)?

    public init() {}

    /// Motorun anlık yükleme durumu (herhangi bir thread'den okunabilir).
    public var engineState: QwenASREngineState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _engineState
    }

    /// Durum her değiştiğinde ana thread'de çağrılır.
    public var onEngineStateChanged: ((QwenASREngineState) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onEngineStateChanged
        }
        set {
            stateLock.lock()
            _onEngineStateChanged = newValue
            stateLock.unlock()
        }
    }

    private func setEngineState(_ next: QwenASREngineState) {
        stateLock.lock()
        let changed = (_engineState != next)
        _engineState = next
        let observer = _onEngineStateChanged
        stateLock.unlock()
        guard changed, let observer else { return }
        DispatchQueue.main.async { observer(next) }
    }

    public static func modelDirectory(model: String = defaultModelID, baseDirectory: URL? = nil) -> URL {
        if let baseDirectory {
            return baseDirectory
        }
        let resolved = effectiveModelID(model)
        let folder = (resolved == fastModelID) ? "qwen3-asr-0.6b-ane" : "qwen3-asr-1.7b-ane"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".voice_typing/stt/\(folder)")
    }

    public static func displayName(for model: String) -> String {
        effectiveModelID(model) == fastModelID ? "Qwen3-ASR 0.6B (ANE)" : "Qwen3-ASR 1.7B (ANE)"
    }

    public static func effectiveModelID(_ configured: String) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == fastModelID || trimmed == "qwen3-asr-0.6b-ane" || trimmed == "Qwen/Qwen3-ASR-0.6B" {
            return fastModelID
        }
        if trimmed.isEmpty ||
            trimmed.hasPrefix("mlx-community/") ||
            trimmed.hasPrefix("aufklarer/") ||
            trimmed == "qwen3-asr-1.7b-ane" {
            return defaultModelID
        }
        return trimmed
    }

    public static func effectiveModel(_ configured: String) -> String {
        effectiveModelID(configured)
    }

    public static func isInstalled(model: String) -> Bool {
        isInstalled(modelDirectory: modelDirectory(model: model))
    }

    public static func isInstalled(modelDirectory customDir: URL? = nil) -> Bool {
        let dir = modelDirectory(baseDirectory: customDir)
        let fm = FileManager.default
        let required = [
            "AudioEncoder8s.mlmodelc",
            "Qwen3DecoderPart0of2.mlmodelc",
            "Qwen3DecoderPart1of2.mlmodelc",
            "qwen3-embed.bin",
            "vocab.json",
            "merges.txt",
            "ready.json",
        ]
        return required.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    public static func readinessMessage(model: String = defaultModelID, modelDirectory customDir: URL? = nil) -> String? {
        guard #available(macOS 15.0, *) else {
            return "Qwen3-ASR ANE için macOS 15.0+ gereklidir."
        }
        let dir = modelDirectory(model: model, baseDirectory: customDir)
        if isInstalled(modelDirectory: dir) {
            return nil
        }
        let resolved = effectiveModelID(model)
        if resolved == fastModelID {
            return "Qwen3-ASR 0.6B ANE kurulu değil. ./scripts/setup-qwen-asr-0.6b-ane.sh çalıştırın."
        }
        return "Qwen3-ASR 1.7B ANE kurulu değil. ./scripts/setup-qwen-asr-ane.sh çalıştırın."
    }

    public func warm(model: String = defaultModelID) {
        guard #available(macOS 15.0, *) else { return }
        let resolved = Self.effectiveModelID(model)
        let dir = Self.modelDirectory(model: resolved)
        guard Self.isInstalled(modelDirectory: dir) else { return }

        // Aynı model zaten hazır/yükleniyorsa tekrar kuyruğa alma; farklı modele (0.6B <-> 1.7B) geçildiyse yükle.
        stateLock.lock()
        if (_engineState == .ready || _engineState == .loading), _activeTargetDir == dir {
            stateLock.unlock()
            return
        }
        _activeTargetDir = dir
        _engineState = .loading
        let observer = _onEngineStateChanged
        stateLock.unlock()
        if let observer {
            DispatchQueue.main.async { observer(.loading) }
        }

        stateQueue.async { [weak self] in
            guard let self else { return }
            if self.cachedEngine != nil && self.cachedModelDir == dir {
                self.setEngineState(.ready)
                return
            }
            do {
                let engine = try self.loadOrReuseEngine(directory: dir)
                try engine.warmUp()
                self.setEngineState(.ready)
                print("[\(engine.modelTag)] Model ANE üzerinde ısıtıldı (\(resolved)).")
                fflush(stdout)
            } catch {
                self.setEngineState(.failed(error.localizedDescription))
                print("[Qwen3-ANE] Ön ısıtma hatası: \(error.localizedDescription)")
                fflush(stdout)
            }
        }
    }

    public func cancel() {
        stateQueue.sync {
            cancelRequested = true
        }
    }

    public func stopWorker() {
        // Eşzamanlı sıfırla: hemen ardından gelen warm() boşta durumunu görüp yüklemeyi yeniden başlatabilsin.
        stateLock.lock()
        _activeTargetDir = nil
        stateLock.unlock()
        setEngineState(.idle)
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.cancelRequested = true
            self.cachedEngine = nil
            self.cachedModelDir = nil
            // Sürmekte olan bir yükleme stopWorker'dan sonra bittiyse durum bayat 'hazır' kalmasın.
            if self.engineState == .ready {
                self.setEngineState(.idle)
            }
        }
    }

    public func transcribe(
        audioData: Data,
        model: String = defaultModelID,
        language: String = "tr",
        customVocabulary: String = "",
        modelDirectory customDir: URL? = nil,
        completion: @escaping (TranscriptionResult) -> Void
    ) {
        let start = CFAbsoluteTimeGetCurrent()
        let resolvedModel = Self.effectiveModelID(model)

        guard #available(macOS 15.0, *) else {
            DispatchQueue.main.async {
                completion(TranscriptionResult(
                    success: false,
                    text: "",
                    latency: 0,
                    error: QwenASRTranscriberError.unsupportedOS.localizedDescription,
                    provider: "qwen_asr",
                    model: resolvedModel
                ))
            }
            return
        }

        let dir = Self.modelDirectory(model: resolvedModel, baseDirectory: customDir)
        if let msg = Self.readinessMessage(model: resolvedModel, modelDirectory: dir) {
            DispatchQueue.main.async {
                completion(TranscriptionResult(
                    success: false,
                    text: "",
                    latency: 0,
                    error: msg,
                    provider: "qwen_asr",
                    model: resolvedModel
                ))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self else { return }
            self.cancelRequested = false
            do {
                let engine = try self.loadOrReuseEngine(directory: dir)
                let text = try engine.transcribeWAV(
                    wavData: audioData,
                    language: language,
                    customVocabulary: customVocabulary,
                    isCancelled: { [weak self] in
                        self?.cancelRequested ?? true
                    }
                )
                let elapsed = CFAbsoluteTimeGetCurrent() - start
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: true,
                        text: text,
                        latency: elapsed,
                        error: nil,
                        provider: "qwen_asr",
                        model: resolvedModel
                    ))
                }
            } catch is CancellationError {
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: false,
                        text: "",
                        latency: CFAbsoluteTimeGetCurrent() - start,
                        error: QwenASRTranscriberError.cancelled.localizedDescription,
                        provider: "qwen_asr",
                        model: resolvedModel
                    ))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: false,
                        text: "",
                        latency: CFAbsoluteTimeGetCurrent() - start,
                        error: error.localizedDescription,
                        provider: "qwen_asr",
                        model: resolvedModel
                    ))
                }
            }
        }
    }

    public func transcribe(
        audioURL: URL,
        model: String = defaultModelID,
        language: String = "tr",
        customVocabulary: String = "",
        modelDirectory customDir: URL? = nil,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let wavData = try? Data(contentsOf: audioURL) else {
            DispatchQueue.main.async {
                completion(.failure(QwenASRTranscriberError.inferenceFailed("Ses dosyası okunamadı: \(audioURL.lastPathComponent)")))
            }
            return
        }
        transcribe(
            audioData: wavData,
            model: model,
            language: language,
            customVocabulary: customVocabulary,
            modelDirectory: customDir
        ) { result in
            if result.success {
                completion(.success(result.text))
            } else {
                completion(.failure(QwenASRTranscriberError.inferenceFailed(result.error ?? "Bilinmeyen hata")))
            }
        }
    }

    public func startLive(
        model: String = defaultModelID,
        language: String = "tr",
        customVocabulary: String = "",
        modelDirectory customDir: URL? = nil,
        onInterim: ((String) -> Void)?,
        completion: @escaping (TranscriptionResult) -> Void
    ) -> any LiveStreamSession {
        let resolvedModel = Self.effectiveModelID(model)
        guard #available(macOS 15.0, *) else {
            return UnsupportedQwenLiveSession(
                model: resolvedModel,
                error: QwenASRTranscriberError.unsupportedOS.localizedDescription,
                completion: completion
            )
        }
        return LiveQwenASRStreamSession(
            transcriber: self,
            model: resolvedModel,
            language: language,
            customVocabulary: customVocabulary,
            modelDirectory: customDir,
            onInterim: onInterim,
            completion: completion
        )
    }

    @available(macOS 15.0, *)
    func enqueueEngineWork(
        model: String = defaultModelID,
        modelDirectory customDir: URL? = nil,
        _ work: @escaping (Result<Qwen3ASR17BANEEngine, Error>) -> Void
    ) {
        let resolved = Self.effectiveModelID(model)
        let dir = Self.modelDirectory(model: resolved, baseDirectory: customDir)
        stateQueue.async { [weak self] in
            guard let self else { return }
            if let msg = Self.readinessMessage(model: resolved, modelDirectory: dir) {
                work(.failure(QwenASRTranscriberError.notInstalled(msg)))
                return
            }
            do {
                let engine = try self.loadOrReuseEngine(directory: dir)
                work(.success(engine))
            } catch {
                work(.failure(error))
            }
        }
    }

    @available(macOS 15.0, *)
    private func loadOrReuseEngine(directory: URL) throws -> Qwen3ASR17BANEEngine {
        if let cached = cachedEngine as? Qwen3ASR17BANEEngine, cachedModelDir == directory {
            stateLock.lock()
            _activeTargetDir = directory
            stateLock.unlock()
            setEngineState(.ready)
            return cached
        }
        stateLock.lock()
        _activeTargetDir = directory
        stateLock.unlock()
        setEngineState(.loading)
        do {
            // Eski modeli bellekten düşür ki 0.6B <-> 1.7B geçişinde RAM zirvesi büyümesin.
            cachedEngine = nil
            cachedModelDir = nil
            let engine = try Qwen3ASR17BANEEngine(directory: directory, computeUnits: .cpuAndNeuralEngine)
            cachedEngine = engine
            cachedModelDir = directory
            setEngineState(.ready)
            return engine
        } catch {
            setEngineState(.failed(error.localizedDescription))
            throw error
        }
    }
}

private final class UnsupportedQwenLiveSession: LiveStreamSession, @unchecked Sendable {
    private let model: String
    private let error: String
    private let completion: (TranscriptionResult) -> Void
    private var cancelled = false
    private var completed = false

    init(model: String, error: String, completion: @escaping (TranscriptionResult) -> Void) {
        self.model = model
        self.error = error
        self.completion = completion
    }

    func sendAudioChunk(_ chunk: Data) {}

    func finishAudio() {
        guard !cancelled, !completed else { return }
        completed = true
        DispatchQueue.main.async {
            self.completion(TranscriptionResult(
                success: false,
                text: "",
                latency: 0,
                error: self.error,
                provider: "qwen_asr",
                model: self.model
            ))
        }
    }

    func cancel() {
        cancelled = true
    }
}
