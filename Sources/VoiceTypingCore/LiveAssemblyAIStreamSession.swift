import Foundation

/// AssemblyAI v3 Universal-Streaming (`assemblyai-stt-3-7-realtime`) WebSocket oturumu.
/// 16 kHz 16-bit mono PCM ses parçalarını ham ikili çerçevelerle gönderir ve
/// `Turn` / `Termination` JSON olaylarından canlı ve nihai metni toplar.
public final class LiveAssemblyAIStreamSession: NSObject, URLSessionWebSocketDelegate, LiveStreamSession, @unchecked Sendable {
    public static let endpointBase = "wss://streaming.assemblyai.com/v3/ws"
    /// AssemblyAI v3 streaming her binary çerçevede 50 ms - 1000 ms arası PCM ister.
    /// 16 kHz 16-bit mono = 32.000 bayt/sn -> 100 ms = 3.200 bayt.
    private static let minFrameBytes = 3200
    private static let trailingSilenceFrame = Data(count: 3200)
    private static let trailingSilenceFrameCount = 4

    public let apiKey: String
    public let model: String
    public let language: String

    public var onInterim: ((String) -> Void)?
    public var onCompletion: ((TranscriptionResult) -> Void)?

    private var webSocketTask: URLSessionWebSocketTask?
    private let lock = NSLock()
    private let streamQueue = DispatchQueue(label: "com.voicetyping.assemblyai.stream", qos: .userInteractive)

    private var isCompleted = false
    private var isCancelled = false
    private var isReady = false
    private var isAudioFinished = false
    private var hasSentTerminate = false
    private var startTime: CFAbsoluteTime = 0
    private var pcmBuffer = Data()
    private var pendingFrames: [Data] = []
    private var turnsByOrder: [Int: String] = [:]
    private var finalizationTimer: DispatchSourceTimer?
    private var serverCloseReason: String?
    private var serverCloseCode: URLSessionWebSocketTask.CloseCode?

    public init(
        apiKey: String,
        model: String = ConfigManager.defaultAssemblyAIModel,
        language: String = "tr"
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? ConfigManager.defaultAssemblyAIModel : trimmedModel
        self.language = language
    }

    static func makeRequest(apiKey: String, model: String) -> URLRequest? {
        var components = URLComponents(string: endpointBase)
        components?.queryItems = [
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "speech_model", value: model),
            URLQueryItem(name: "format_turns", value: "true"),
            URLQueryItem(name: "language_detection", value: "true")
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 300.0
        return request
    }

    public func start() {
        lock.lock()
        guard webSocketTask == nil, !isCancelled, !isCompleted else {
            lock.unlock()
            return
        }
        startTime = CFAbsoluteTimeGetCurrent()
        guard let request = Self.makeRequest(apiKey: apiKey, model: model) else {
            lock.unlock()
            notifyCompletion(success: false, text: "", error: "Geçersiz AssemblyAI Realtime WebSocket URL'i.")
            return
        }

        let ws = LiveWebSocketPool.assemblyAI.makeWebSocketTask(with: request) { [weak self] closeCode, reason in
            self?.recordServerClose(code: closeCode, reason: reason)
        }
        self.webSocketTask = ws
        lock.unlock()

        ws.resume()
        receiveNextMessage()
    }

    public func sendAudioChunk(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        streamQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard !self.isCompleted, !self.isCancelled, !self.isAudioFinished else {
                self.lock.unlock()
                return
            }
            self.pcmBuffer.append(chunk)
            var framesToSend: [Data] = []
            while self.pcmBuffer.count >= Self.minFrameBytes {
                let frame = self.pcmBuffer.prefix(Self.minFrameBytes)
                framesToSend.append(Data(frame))
                self.pcmBuffer.removeFirst(Self.minFrameBytes)
            }

            if self.isReady, let ws = self.webSocketTask {
                self.lock.unlock()
                for frame in framesToSend {
                    self.sendBinaryFrame(frame, ws: ws)
                }
            } else {
                self.pendingFrames.append(contentsOf: framesToSend)
                self.lock.unlock()
            }
        }
    }

    public func finishAudio() {
        streamQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard !self.isCompleted, !self.isCancelled else {
                self.lock.unlock()
                return
            }
            self.isAudioFinished = true

            // Kalan kuyruk baytları 50 ms (1600 bayt) altındaysa sessizlikle 1600 bayta tamamla
            if !self.pcmBuffer.isEmpty {
                if self.pcmBuffer.count < 1600 {
                    self.pcmBuffer.append(Data(count: 1600 - self.pcmBuffer.count))
                }
                self.pendingFrames.append(self.pcmBuffer)
                self.pcmBuffer.removeAll(keepingCapacity: false)
            }
            // Son kelimenin Terminate öncesi boşaltılması için 400 ms anlık sessizlik ekle
            for _ in 0..<Self.trailingSilenceFrameCount {
                self.pendingFrames.append(Self.trailingSilenceFrame)
            }

            let ready = self.isReady
            let ws = self.webSocketTask
            let queued = ready ? self.pendingFrames : []
            if ready {
                self.pendingFrames.removeAll()
            }
            let shouldTerminate = ready && !self.hasSentTerminate
            if shouldTerminate {
                self.hasSentTerminate = true
            }
            self.lock.unlock()

            self.startFinalizationTimer()

            if ready, let ws {
                for frame in queued {
                    self.sendBinaryFrame(frame, ws: ws)
                }
                if shouldTerminate {
                    self.sendTerminate(ws: ws)
                }
            }
        }
    }

    public func cancel() {
        lock.lock()
        guard !isCancelled && !isCompleted else {
            lock.unlock()
            return
        }
        isCancelled = true
        let ws = webSocketTask
        webSocketTask = nil
        finalizationTimer?.cancel()
        finalizationTimer = nil
        lock.unlock()

        LiveWebSocketPool.assemblyAI.unregister(task: ws)
        ws?.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - WebSocket I/O

    private func sendBinaryFrame(_ data: Data, ws: URLSessionWebSocketTask) {
        ws.send(.data(data)) { error in
            if let error {
                print("[AssemblyAIRealtime] Ses parçası gönderme hatası: \(error.localizedDescription)")
            }
        }
    }

    private func sendTerminate(ws: URLSessionWebSocketTask) {
        ws.send(.string("{\"type\":\"Terminate\"}")) { error in
            if let error {
                print("[AssemblyAIRealtime] Terminate gönderme hatası: \(error.localizedDescription)")
            }
        }
    }

    private func receiveNextMessage() {
        lock.lock()
        guard let ws = webSocketTask, !isCancelled, !isCompleted else {
            lock.unlock()
            return
        }
        lock.unlock()

        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.lock.lock()
                let cancelled = self.isCancelled
                let completed = self.isCompleted
                let finished = self.isAudioFinished
                let text = self.assembledTranscriptLocked()
                let reason = self.serverCloseReason ?? error.localizedDescription
                let code = self.serverCloseCode
                self.lock.unlock()

                if cancelled || completed { return }

                if finished && !text.isEmpty {
                    self.notifyCompletion(success: true, text: text, error: nil)
                } else if finished && (code == .normalClosure || reason.lowercased().contains("session ended")) {
                    self.notifyCompletion(success: true, text: text, error: nil)
                } else {
                    self.notifyCompletion(success: false, text: "", error: "AssemblyAI Realtime bağlantı hatası: \(reason)")
                }

            case .success(let message):
                let data: Data?
                switch message {
                case .data(let d): data = d
                case .string(let s): data = s.data(using: .utf8)
                @unknown default: data = nil
                }
                if let data {
                    self.handleIncomingData(data)
                }
                self.receiveNextMessage()
            }
        }
    }

    func handleIncomingData(_ data: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        if let errorMsg = json["error"] as? String, !errorMsg.isEmpty {
            notifyCompletion(success: false, text: "", error: "AssemblyAI Realtime Hatası: \(errorMsg)")
            return
        }

        let type = (json["type"] as? String) ?? ""
        switch type {
        case "Begin":
            streamQueue.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                guard !self.isCompleted, !self.isCancelled else {
                    self.lock.unlock()
                    return
                }
                self.isReady = true
                let queued = self.pendingFrames
                self.pendingFrames.removeAll()
                let shouldTerminate = self.isAudioFinished && !self.hasSentTerminate
                if shouldTerminate {
                    self.hasSentTerminate = true
                }
                let ws = self.webSocketTask
                self.lock.unlock()

                guard let ws else { return }
                for frame in queued {
                    self.sendBinaryFrame(frame, ws: ws)
                }
                if shouldTerminate {
                    self.sendTerminate(ws: ws)
                }
            }

        case "Turn":
            let turnOrder = (json["turn_order"] as? Int) ?? 0
            let transcript = ((json["transcript"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return }

            lock.lock()
            turnsByOrder[turnOrder] = transcript
            let fullText = assembledTranscriptLocked()
            let interimHandler = onInterim
            lock.unlock()

            if !fullText.isEmpty {
                interimHandler?(fullText)
            }

        case "Termination":
            lock.lock()
            let fullText = assembledTranscriptLocked()
            lock.unlock()
            notifyCompletion(success: true, text: fullText, error: nil)

        default:
            break
        }
    }

    private func assembledTranscriptLocked() -> String {
        turnsByOrder.keys
            .sorted()
            .compactMap { turnsByOrder[$0] }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startFinalizationTimer() {
        lock.lock()
        finalizationTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 2.2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let text = self.assembledTranscriptLocked()
            self.lock.unlock()
            self.notifyCompletion(success: true, text: text, error: nil)
        }
        finalizationTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func notifyCompletion(success: Bool, text: String, error: String?) {
        lock.lock()
        guard !isCompleted, !isCancelled else {
            lock.unlock()
            return
        }
        isCompleted = true
        let latency = CFAbsoluteTimeGetCurrent() - startTime
        let handler = onCompletion
        let ws = webSocketTask
        webSocketTask = nil
        finalizationTimer?.cancel()
        finalizationTimer = nil
        lock.unlock()

        LiveWebSocketPool.assemblyAI.unregister(task: ws)
        ws?.cancel(with: .normalClosure, reason: nil)

        handler?(TranscriptionResult(
            success: success,
            text: text,
            latency: latency,
            error: error,
            provider: "AssemblyAI",
            model: model
        ))
    }

    private func recordServerClose(code closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        serverCloseCode = closeCode
        if let reason, let reasonStr = String(data: reason, encoding: .utf8), !reasonStr.isEmpty {
            serverCloseReason = reasonStr
        }
        lock.unlock()
    }

    // MARK: - URLSessionWebSocketDelegate

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        recordServerClose(code: closeCode, reason: reason)
    }
}
