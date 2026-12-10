import Foundation

/// Canlı WebSocket oturumları için ortak `URLSession` havuzu ve kapanış yönlendiricisi.
///
/// Her diktede sıfırdan `URLSession` yaratıp kapatmak TLS 1.3 oturum biletlerini,
/// DNS önbelleğini ve CFNetwork bağlantı havuzunu boşa atar. Ortak havuz her
/// sağlayıcı için tek sıcak `URLSession` tutar ve görev bazlı kapanış olaylarını
/// ilgili oturuma kilit dışında yönlendirir.
final class LiveWebSocketPool: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    static let gemini = LiveWebSocketPool()
    static let assemblyAI = LiveWebSocketPool()

    private let lock = NSLock()
    private var closeHandlers: [Int: (URLSessionWebSocketTask.CloseCode, Data?) -> Void] = [:]
    private var lastWarmAt: TimeInterval = 0
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300.0
        config.timeoutIntervalForResource = 900.0
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func makeWebSocketTask(
        with url: URL,
        onClose: @escaping (URLSessionWebSocketTask.CloseCode, Data?) -> Void
    ) -> URLSessionWebSocketTask {
        let task = session.webSocketTask(with: url)
        register(task: task, onClose: onClose)
        return task
    }

    func makeWebSocketTask(
        with request: URLRequest,
        onClose: @escaping (URLSessionWebSocketTask.CloseCode, Data?) -> Void
    ) -> URLSessionWebSocketTask {
        let task = session.webSocketTask(with: request)
        register(task: task, onClose: onClose)
        return task
    }

    private func register(
        task: URLSessionWebSocketTask,
        onClose: @escaping (URLSessionWebSocketTask.CloseCode, Data?) -> Void
    ) {
        lock.lock()
        closeHandlers[task.taskIdentifier] = onClose
        lock.unlock()
    }

    func unregister(task: URLSessionWebSocketTask?) {
        guard let task else { return }
        lock.lock()
        closeHandlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }

    /// Aynı `URLSession` içinde DNS + TCP + TLS 1.3 oturum biletini ısıtır (en sık 25 sn'de bir).
    func warmTLS(url: URL) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard now - lastWarmAt >= 25.0 else {
            lock.unlock()
            return
        }
        lastWarmAt = now
        lock.unlock()

        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4.0
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        lock.lock()
        let handler = closeHandlers.removeValue(forKey: webSocketTask.taskIdentifier)
        lock.unlock()
        handler?(closeCode, reason)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        closeHandlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }
}
