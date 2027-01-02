import Accelerate
import CTinyASR
import CTinyASRBridge
import Darwin
import Foundation

// MARK: - Hata & Durum Tipleri

public enum TinyASRTranscriberError: LocalizedError {
    case notInstalled(String)
    case cancelled
    case loadFailed(String)
    case inferenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let detail):
            return detail
        case .cancelled:
            return "Kayıt iptal edildi."
        case .loadFailed(let detail):
            return "TinyASR model yükleme hatası: \(detail)"
        case .inferenceFailed(let detail):
            return "TinyASR deşifre hatası: \(detail)"
        }
    }
}

public enum TinyASREngineState: Equatable, Sendable {
    case idle
    case loading
    case downloading(progress: Double, label: String)
    case ready(packID: String)
    case failed(String)
}

// MARK: - Dil Paketi Katalogu (TelegramMessenger/TinyASR · HuggingFace)

public struct TinyASRModelPack: Identifiable, Hashable, Sendable {
    public let id: String
    public let filename: String
    public let displayName: String
    public let languages: [String]
    public let sizeMiB: Double

    public init(id: String, filename: String, displayName: String, languages: [String], sizeMiB: Double) {
        self.id = id
        self.filename = filename
        self.displayName = displayName
        self.languages = languages
        self.sizeMiB = sizeMiB
    }

    public var downloadURL: URL {
        URL(string: "\(TinyASRTranscriber.huggingFaceModelsBaseURL)/\(filename).gz")!
    }
}

// MARK: - Kelime & Olay Ayrıştırıcı (tinyasr.h JSON ABI)

public struct TinyASRWord: Decodable, Equatable, Sendable {
    public let text: String
    public let start: Double?
    public let end: Double?
    public let join: Bool?

    public init(text: String, start: Double? = nil, end: Double? = nil, join: Bool? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }
}

public struct TinyASREvent: Decodable, Equatable, Sendable {
    public let type: String
    public let words: [TinyASRWord]?
    public let open: [TinyASRWord]?
    public let tail: [TinyASRWord]?
    public let at: Double?
    public let p: Double?
}

public struct TinyASRTranscriptAccumulator: Sendable {
    public private(set) var committedWords: [TinyASRWord] = []
    public private(set) var partialWords: [TinyASRWord] = []
    public private(set) var lastEOUProbability: Double?

    public init() {}

    /// `tinyasr_session_push` veya `tinyasr_session_finish` JSON olay dizisini işler.
    @discardableResult
    public mutating func applyEventsJSON(_ jsonString: String) -> Bool {
        guard !jsonString.isEmpty, jsonString != "[]" else { return false }
        guard let data = jsonString.data(using: .utf8),
              let events = try? JSONDecoder().decode([TinyASREvent].self, from: data),
              !events.isEmpty else {
            return false
        }

        var changed = false
        for event in events {
            switch event.type {
            case "commit":
                if let words = event.words, !words.isEmpty {
                    committedWords.append(contentsOf: words)
                    partialWords.removeAll(keepingCapacity: true)
                    changed = true
                }
            case "replace":
                if let words = event.words {
                    committedWords = words
                    partialWords.removeAll(keepingCapacity: true)
                    changed = true
                }
            case "partial":
                let combined = (event.open ?? []) + (event.tail ?? [])
                if combined != partialWords {
                    partialWords = combined
                    changed = true
                }
            case "eou":
                lastEOUProbability = event.p
            default:
                break
            }
        }
        return changed
    }

    public mutating func clearPartial() {
        partialWords.removeAll(keepingCapacity: true)
    }

    public var currentInterimText: String {
        Self.render(words: committedWords + partialWords, stripTrailingEllipsis: false)
    }

    public var finalCommittedText: String {
        let base = committedWords.isEmpty ? partialWords : committedWords
        return Self.render(words: base, stripTrailingEllipsis: true)
    }

    /// TinyASR kelimelerini `join: true` ve paragraf (`\n`, `\n\n`) kurallarına göre birleştirir.
    public static func render(words: [TinyASRWord], stripTrailingEllipsis: Bool) -> String {
        var result = ""
        result.reserveCapacity(words.count * 7)

        for (index, word) in words.enumerated() {
            var token = word.text
            if token.isEmpty { continue }

            // `tinyasr_session_finish` sırasında açık kalan cümleler son kelimede "..." taşıyabilir;
            // dikte tesliminde (özellikle kısa push-to-talk ifadelerinde) bu artefaktı temizle.
            if stripTrailingEllipsis, index == words.count - 1, token.hasSuffix("..."), token.count > 3 {
                token = String(token.dropLast(3))
            }

            if token == "\n" || token == "\n\n" {
                result.append(token)
            } else if result.isEmpty || result.hasSuffix("\n") || (word.join == true) {
                result.append(token)
            } else {
                result.append(" ")
                result.append(token)
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Yerel C Handle Sarmalayıcıları

final class TinyASRLoadedModel: @unchecked Sendable {
    let packID: String
    let pointer: OpaquePointer
    let supportedLanguages: [String]
    let chunkMs: UInt32
    let hasParagraphModel: Bool

    init(packID: String, asrPath: String, vadPath: String, paraPath: String?) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let ptr = asrPath.withCString({ asrC in
            vadPath.withCString { vadC in
                tinyasr_load_file(asrC, vadC, &errBuf, errBuf.count)
            }
        }) else {
            let reason = String(cString: errBuf)
            throw TinyASRTranscriberError.loadFailed(reason.isEmpty ? "Model dosyası okunamadı." : reason)
        }

        // Apple Silicon performans çekirdeklerinde GCD (dispatch_apply_f) paralelliği
        tinyasr_enable_gcd_parallel(ptr, 0)

        var paraLoaded = false
        if let paraPath, FileManager.default.fileExists(atPath: paraPath) {
            var paraErr = [CChar](repeating: 0, count: 256)
            let ok = paraPath.withCString { paraC in
                tinyasr_set_para_file(ptr, paraC, &paraErr, paraErr.count)
            }
            paraLoaded = (ok == 1)
        }

        let count = tinyasr_lang_count(ptr)
        var langs: [String] = []
        langs.reserveCapacity(Int(count))
        for i in 0..<count {
            if let cStr = tinyasr_lang(ptr, i) {
                langs.append(String(cString: cStr))
            }
        }

        self.packID = packID
        self.pointer = ptr
        self.supportedLanguages = langs
        self.chunkMs = tinyasr_chunk_ms(ptr)
        self.hasParagraphModel = paraLoaded
    }

    func matchingLanguageCode(for requested: String) -> String? {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        if !trimmed.isEmpty, let exactRaw = supportedLanguages.first(where: { $0.lowercased() == trimmed }) {
            return exactRaw
        }
        let normalized = TinyASRTranscriber.normalizeLanguageCode(requested)
        if let exact = supportedLanguages.first(where: { $0.lowercased() == normalized }) {
            return exact
        }
        let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if let byBase = supportedLanguages.first(where: {
            $0.lowercased() == base || $0.lowercased().hasPrefix("\(base)-")
        }) {
            return byBase
        }
        return nil
    }

    deinit {
        tinyasr_free(pointer)
    }
}

final class TinyLIDLoadedModel: @unchecked Sendable {
    let pointer: OpaquePointer

    init?(lidPath: String, vadPath: String?) {
        guard let lidData = try? Data(contentsOf: URL(fileURLWithPath: lidPath)), !lidData.isEmpty else {
            return nil
        }
        guard let ptr = lidData.withUnsafeBytes({ raw -> OpaquePointer? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(base, lidData.count)
        }) else {
            return nil
        }

        tinylid_enable_gcd_parallel(ptr, 0)

        if let vadPath, let vadData = try? Data(contentsOf: URL(fileURLWithPath: vadPath)), !vadData.isEmpty {
            _ = vadData.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return tinylid_set_vad(ptr, base, vadData.count)
            }
        }

        self.pointer = ptr
    }

    func detectLanguage(in samples: [Float], allowedLanguages: [String]) -> (code: String, probability: Float)? {
        guard !samples.isEmpty, !allowedLanguages.isEmpty else { return nil }
        let joined = allowedLanguages.joined(separator: ",")
        var outBuf = [CChar](repeating: 0, count: 64)
        var prob: Float = 0

        let status: Int32 = samples.withUnsafeBufferPointer { pcmBuf in
            guard let pcmBase = pcmBuf.baseAddress else { return -1 }
            return joined.withCString { langsC in
                tinylid_detect(pointer, pcmBase, pcmBuf.count, langsC, &outBuf, outBuf.count, &prob)
            }
        }
        guard status == 1 else { return nil }
        let code = String(cString: outBuf)
        guard !code.isEmpty else { return nil }
        return (code, prob)
    }

    deinit {
        tinylid_free(pointer)
    }
}

// MARK: - TinyASR Transcriber

public final class TinyASRTranscriber: @unchecked Sendable {
    public static let sampleRate: Int = 16_000
    public static let huggingFaceRepoURL = "https://huggingface.co/TelegramMessenger/TinyASR"
    public static let huggingFaceModelsBaseURL = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"
    public static let vadFilename = "silero_vad.onnx"
    public static let paraFilename = "tinypar.tpar"
    public static let lidFilename = "tinylid.bin"
    public static let defaultPackID = "tr-az"

    /// TelegramMessenger/TinyASR deposundaki tüm dil paketleri (39 paket · 75 dil).
    /// Öncelikli paketler (TR, EN v11 dedicated, ES/IT/PT, DE/FR, RU, AR, NL/Nordic, PL/CS, ZH, JA, KO) üstte sıralanır.
    public static let allPacks: [TinyASRModelPack] = [
        TinyASRModelPack(id: "tr-az", filename: "tr-az.tzf", displayName: "Türkçe · Azerbaycanca (29.9 MiB)", languages: ["tr", "az"], sizeMiB: 29.9),
        TinyASRModelPack(id: "en", filename: "en.tzf", displayName: "İngilizce · Özel TZF8 (33.7 MiB · En Yüksek Doğruluk)", languages: ["en"], sizeMiB: 33.7),
        TinyASRModelPack(id: "en-es-it-pt", filename: "en-es-it-pt.tzf", displayName: "İngilizce · İspanyolca · İtalyanca · Portekizce (30.7 MiB)", languages: ["en", "es", "it", "pt"], sizeMiB: 30.7),
        TinyASRModelPack(id: "fr-de", filename: "fr-de.tzf", displayName: "Almanca · Fransızca (30.8 MiB)", languages: ["fr", "de"], sizeMiB: 30.8),
        TinyASRModelPack(id: "en-ru-uk", filename: "en-ru-uk.tzf", displayName: "İngilizce · Rusça · Ukraynaca (31.9 MiB)", languages: ["en", "ru", "uk"], sizeMiB: 31.9),
        TinyASRModelPack(id: "nl-sv-no-da-is-af", filename: "nl-sv-no-da-is-af.tzf", displayName: "Felemenkçe · İsveççe · Norveççe · Danca (36.5 MiB)", languages: ["nl", "sv", "nb", "nn", "no", "da", "is", "af"], sizeMiB: 36.5),
        TinyASRModelPack(id: "pl-cs-sk", filename: "pl-cs-sk.tzf", displayName: "Lehçe · Çekçe · Slovakça (30.3 MiB)", languages: ["pl", "cs", "sk"], sizeMiB: 30.3),
        TinyASRModelPack(id: "ar", filename: "ar.tzf", displayName: "Arapça (29.8 MiB)", languages: ["ar"], sizeMiB: 29.8),
        TinyASRModelPack(id: "zh", filename: "zh.tzf", displayName: "Çince · Mandarin (35.5 MiB)", languages: ["zh"], sizeMiB: 35.5),
        TinyASRModelPack(id: "ja", filename: "ja.tzf", displayName: "Japonca (37.0 MiB)", languages: ["ja"], sizeMiB: 37.0),
        TinyASRModelPack(id: "ko", filename: "ko.tzf", displayName: "Korece (36.0 MiB)", languages: ["ko"], sizeMiB: 36.0),
        TinyASRModelPack(id: "bg-sr-hr-bs-sl-mk", filename: "bg-sr-hr-bs-sl-mk.tzf", displayName: "Bulgarca · Sırpça · Hırvatça · Boşnakça · Slovence (35.1 MiB)", languages: ["bg", "sr", "hr", "bs", "sl", "mk"], sizeMiB: 35.1),
        TinyASRModelPack(id: "el", filename: "el.tzf", displayName: "Yunanca (34.2 MiB)", languages: ["el"], sizeMiB: 34.2),
        TinyASRModelPack(id: "fa", filename: "fa.tzf", displayName: "Farsça (34.2 MiB)", languages: ["fa"], sizeMiB: 34.2),
        TinyASRModelPack(id: "he", filename: "he.tzf", displayName: "İbranice (36.0 MiB)", languages: ["he"], sizeMiB: 36.0),
        TinyASRModelPack(id: "hi-mr-ur", filename: "hi-mr-ur.tzf", displayName: "Hintçe · Marathi · Urduca (30.4 MiB)", languages: ["hi", "mr", "ur"], sizeMiB: 30.4),
        TinyASRModelPack(id: "hu-fi-et", filename: "hu-fi-et.tzf", displayName: "Macarca · Fince · Estonca (36.0 MiB)", languages: ["hu", "fi", "et"], sizeMiB: 36.0),
        TinyASRModelPack(id: "id-ms", filename: "id-ms.tzf", displayName: "Endonezce · Malayca (29.9 MiB)", languages: ["id", "ms"], sizeMiB: 29.9),
        TinyASRModelPack(id: "ro-sq", filename: "ro-sq.tzf", displayName: "Rumence · Arnavutça (35.1 MiB)", languages: ["ro", "sq"], sizeMiB: 35.1),
        TinyASRModelPack(id: "vi", filename: "vi.tzf", displayName: "Vietnamca (35.1 MiB)", languages: ["vi"], sizeMiB: 35.1),
        TinyASRModelPack(id: "th-lo", filename: "th-lo.tzf", displayName: "Tayca · Laoca (35.1 MiB)", languages: ["th", "lo"], sizeMiB: 35.1),
        TinyASRModelPack(id: "ka-hy", filename: "ka-hy.tzf", displayName: "Gürcüce · Ermenice (35.1 MiB)", languages: ["ka", "hy"], sizeMiB: 35.1),
        TinyASRModelPack(id: "kk-ky", filename: "kk-ky.tzf", displayName: "Kazakça · Kırgızca (36.0 MiB)", languages: ["kk", "ky"], sizeMiB: 36.0),
        TinyASRModelPack(id: "uz", filename: "uz.tzf", displayName: "Özbekçe (32.6 MiB)", languages: ["uz"], sizeMiB: 32.6),
        TinyASRModelPack(id: "tk", filename: "tk.tzf", displayName: "Türkmence (35.1 MiB)", languages: ["tk"], sizeMiB: 35.1),
        TinyASRModelPack(id: "tt-ba", filename: "tt-ba.tzf", displayName: "Tatarca · Başkurtça (36.0 MiB)", languages: ["tt", "ba"], sizeMiB: 36.0),
        TinyASRModelPack(id: "ku", filename: "ku.tzf", displayName: "Kürtçe · Kurmanji & Sorani (35.1 MiB)", languages: ["ku", "ku-kurmanji", "ku-sorani"], sizeMiB: 35.1),
        TinyASRModelPack(id: "lt-lv", filename: "lt-lv.tzf", displayName: "Litvanca · Letonca (35.1 MiB)", languages: ["lt", "lv"], sizeMiB: 35.1),
        TinyASRModelPack(id: "be", filename: "be.tzf", displayName: "Belarusça (35.1 MiB)", languages: ["be"], sizeMiB: 35.1),
        TinyASRModelPack(id: "bn", filename: "bn.tzf", displayName: "Bengalce (34.2 MiB)", languages: ["bn"], sizeMiB: 34.2),
        TinyASRModelPack(id: "gu-bn-pa-si-or-as", filename: "gu-bn-pa-si-or-as.tzf", displayName: "Guceratça · Pencapça · Sinhalaca (36.5 MiB)", languages: ["gu", "pa", "si", "or", "as"], sizeMiB: 36.5),
        TinyASRModelPack(id: "ta-te-kn-ml", filename: "ta-te-kn-ml.tzf", displayName: "Tamilce · Telugu · Kannada · Malayalam (37.0 MiB)", languages: ["ta", "te", "kn", "ml"], sizeMiB: 37.0),
        TinyASRModelPack(id: "am", filename: "am.tzf", displayName: "Amharca (35.0 MiB)", languages: ["am"], sizeMiB: 35.0),
        TinyASRModelPack(id: "mn", filename: "mn.tzf", displayName: "Moğolca (35.0 MiB)", languages: ["mn"], sizeMiB: 35.0),
        TinyASRModelPack(id: "my", filename: "my.tzf", displayName: "Burmaca (34.2 MiB)", languages: ["my"], sizeMiB: 34.2),
        TinyASRModelPack(id: "tg", filename: "tg.tzf", displayName: "Tacikçe (35.0 MiB)", languages: ["tg"], sizeMiB: 35.0),
        TinyASRModelPack(id: "yue", filename: "yue.tzf", displayName: "Kantonca (37.9 MiB)", languages: ["yue"], sizeMiB: 37.9),
        TinyASRModelPack(id: "en-fa", filename: "en-fa.tzf", displayName: "İngilizce · Farsça (28.7 MiB)", languages: ["en", "fa"], sizeMiB: 28.7),
        TinyASRModelPack(id: "en-km", filename: "en-km.tzf", displayName: "İngilizce · Kmerce (28.7 MiB)", languages: ["en", "km"], sizeMiB: 28.7),
    ]

    public static var libraryVersion: UInt32 {
        tinyasr_version()
    }

    private let stateQueue = DispatchQueue(label: "voicetyping.tinyasr.state", qos: .userInitiated)
    private var cachedModels: [String: TinyASRLoadedModel] = [:]
    private var cachedLID: TinyLIDLoadedModel?
    private var cachedLIDDirectory: URL?
    private var idleUnloadWorkItem: DispatchWorkItem?
    public static let idleUnloadInterval: TimeInterval = 180 // 3 dk boşta kalınca RAM'i iade et (~45 ms yeniden yükleme)

    /// Serbest bırakılan Rust/CoreML heap sayfalarını macOS'a anında geri verir (canlı modellere dokunmaz).
    public static func reclaimFreedMemory() {
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    private let stateLock = NSLock()
    private var _engineState: TinyASREngineState = .idle
    private var _onEngineStateChanged: ((TinyASREngineState) -> Void)?
    private var _activeDownloadTask: URLSessionDownloadTask?

    public init() {}

    public var engineState: TinyASREngineState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _engineState
    }

    public var onEngineStateChanged: ((TinyASREngineState) -> Void)? {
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

    private func setEngineState(_ next: TinyASREngineState) {
        stateLock.lock()
        let changed = (_engineState != next)
        _engineState = next
        let observer = _onEngineStateChanged
        stateLock.unlock()
        guard changed, let observer else { return }
        DispatchQueue.main.async { observer(next) }
    }

    // MARK: - Model Dizinleri & Kurulum Durumu

    public static func defaultModelDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".voice_typing/stt/tinyasr", isDirectory: true)
    }

    public static func modelDirectory(baseDirectory: URL? = nil) -> URL {
        baseDirectory ?? defaultModelDirectory()
    }

    public static func normalizeLanguageCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" { return "auto" }
        let replaced = trimmed.replacingOccurrences(of: "_", with: "-")
        if replaced == "no" { return "nb" }
        if replaced.hasPrefix("ku-") { return replaced }
        if let first = replaced.split(separator: "-").first {
            let base = String(first)
            if base == "no" { return "nb" }
            return base
        }
        return replaced
    }

    public static func pack(forID id: String) -> TinyASRModelPack? {
        allPacks.first { $0.id == id }
    }

    public static func installedPacks(in customDir: URL? = nil) -> [TinyASRModelPack] {
        let dir = modelDirectory(baseDirectory: customDir)
        let fm = FileManager.default
        return allPacks.filter { pack in
            fm.fileExists(atPath: dir.appendingPathComponent(pack.filename).path)
        }
    }

    public static func isVADInstalled(in customDir: URL? = nil) -> Bool {
        let dir = modelDirectory(baseDirectory: customDir)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(vadFilename).path)
    }

    public static func isLIDInstalled(in customDir: URL? = nil) -> Bool {
        let dir = modelDirectory(baseDirectory: customDir)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(lidFilename).path)
    }

    /// İstenen dil için en uygun TinyASR paketini seçer.
    /// Kurulu paket varsa onu tercih eder; yoksa katalogdaki varsayılan paketi döndürür.
    public static func preferredPack(for language: String, in customDir: URL? = nil) -> TinyASRModelPack {
        let norm = normalizeLanguageCode(language)
        let installed = installedPacks(in: customDir)

        if norm == "auto" {
            if let trPack = installed.first(where: { $0.id == defaultPackID }) {
                return trPack
            }
            if let firstInstalled = installed.first {
                return firstInstalled
            }
            return allPacks[0]
        }

        if let installedMatch = installed.first(where: { $0.languages.contains(norm) }) {
            return installedMatch
        }
        if let catalogMatch = allPacks.first(where: { $0.languages.contains(norm) }) {
            return catalogMatch
        }
        return installed.first ?? allPacks[0]
    }

    public static func isInstalled(language: String = "tr", in customDir: URL? = nil) -> Bool {
        guard isVADInstalled(in: customDir) else { return false }
        let norm = normalizeLanguageCode(language)
        let installed = installedPacks(in: customDir)
        if norm == "auto" {
            return !installed.isEmpty
        }
        return installed.contains { $0.languages.contains(norm) }
    }

    public static func isPackInstalled(_ packID: String, in customDir: URL? = nil) -> Bool {
        guard isVADInstalled(in: customDir), let pack = pack(forID: packID) else { return false }
        let dir = modelDirectory(baseDirectory: customDir)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(pack.filename).path)
    }

    public static func readinessMessage(language: String = "tr", in customDir: URL? = nil) -> String? {
        let norm = normalizeLanguageCode(language)
        if isInstalled(language: norm, in: customDir) {
            return nil
        }
        if !isVADInstalled(in: customDir) {
            return "TinyASR modeli kurulu değil. Ayarlar > Sağlayıcılar'dan tek tıkla indirin veya ./scripts/setup-tinyasr.sh çalıştırın."
        }
        let targetPack = preferredPack(for: norm, in: customDir)
        return "TinyASR '\(targetPack.id)' dil paketi kurulu değil. Ayarlar > Sağlayıcılar'dan indirin."
    }

    public static func displayName(for language: String = "tr", in customDir: URL? = nil) -> String {
        let norm = normalizeLanguageCode(language)
        if norm == "auto" {
            let count = installedPacks(in: customDir).count
            return count > 1 ? "TinyASR (Oto · \(count) Paket)" : "TinyASR (Çevrimdışı)"
        }
        let pack = preferredPack(for: norm, in: customDir)
        return "TinyASR (\(pack.id))"
    }

    // MARK: - Model Önbelleği & Isıtma

    public func warm(language: String = "tr", in customDir: URL? = nil) {
        let dir = Self.modelDirectory(baseDirectory: customDir)
        let norm = Self.normalizeLanguageCode(language)
        guard Self.isInstalled(language: norm, in: dir) else { return }

        let targetPack = Self.preferredPack(for: norm, in: dir)
        if case .ready(let loadedID) = engineState, loadedID == targetPack.id {
            return
        }
        if case .downloading = engineState {
            return
        }

        setEngineState(.loading)
        stateQueue.async { [weak self] in
            guard let self else { return }
            do {
                let model = try self.loadOrReuseModelLocked(pack: targetPack, directory: dir)
                // TinyLID yalnızca language == "auto" ve 2+ dil paketi kuruluysa belleğe alınır (~15-20 MB tasarruf).
                if norm == "auto", Self.installedPacks(in: dir).count > 1, Self.isLIDInstalled(in: dir) {
                    _ = self.loadOrReuseLIDLocked(directory: dir)
                } else {
                    self.cachedLID = nil
                    self.cachedLIDDirectory = nil
                }
                self.scheduleIdleUnloadLocked()
                Self.reclaimFreedMemory()
                self.setEngineState(.ready(packID: model.packID))
                print("[TinyASR] Model hazır: \(model.packID) (diller=\(model.supportedLanguages.joined(separator: ",")), chunk=\(model.chunkMs)ms, para=\(model.hasParagraphModel))")
                fflush(stdout)
            } catch {
                self.setEngineState(.failed(error.localizedDescription))
                print("[TinyASR] Ön ısıtma hatası: \(error.localizedDescription)")
                fflush(stdout)
            }
        }
    }

    public func stopWorker() {
        setEngineState(.idle)
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.idleUnloadWorkItem?.cancel()
            self.idleUnloadWorkItem = nil
            self.cachedModels.removeAll()
            self.cachedLID = nil
            self.cachedLIDDirectory = nil
            Self.reclaimFreedMemory()
        }
    }

    /// Aktif dikte tamamlandığında boşta bellek boşaltma sayacını sıfırlar ve serbest sayfaları iade eder.
    func noteSessionFinished() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.scheduleIdleUnloadLocked()
            Self.reclaimFreedMemory()
        }
    }

    private func scheduleIdleUnloadLocked() {
        idleUnloadWorkItem?.cancel()
        guard !cachedModels.isEmpty || cachedLID != nil else {
            idleUnloadWorkItem = nil
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.cachedModels.isEmpty || self.cachedLID != nil else { return }
            self.cachedModels.removeAll()
            self.cachedLID = nil
            self.cachedLIDDirectory = nil
            self.idleUnloadWorkItem = nil
            Self.reclaimFreedMemory()
            self.setEngineState(.idle)
            print("[TinyASR] 💤 Boşta kalma süresi doldu, model belleği macOS'a iade edildi (sonraki diktede ~50 ms'de yüklenir).")
            fflush(stdout)
        }
        idleUnloadWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + Self.idleUnloadInterval, execute: item)
    }

    func loadOrReuseModel(for language: String, in customDir: URL? = nil) throws -> (model: TinyASRLoadedModel, resolvedLang: String) {
        try stateQueue.sync {
            let dir = Self.modelDirectory(baseDirectory: customDir)
            let pack = Self.preferredPack(for: language, in: dir)
            let model = try loadOrReuseModelLocked(pack: pack, directory: dir)
            let norm = Self.normalizeLanguageCode(language)
            let lang: String
            if norm == "auto" {
                lang = model.supportedLanguages.first ?? "tr"
            } else {
                lang = model.matchingLanguageCode(for: norm) ?? model.supportedLanguages.first ?? norm
            }
            return (model, lang)
        }
    }

    func loadOrReuseModel(packID: String, in customDir: URL? = nil) throws -> TinyASRLoadedModel {
        try stateQueue.sync {
            let dir = Self.modelDirectory(baseDirectory: customDir)
            guard let pack = Self.pack(forID: packID) else {
                throw TinyASRTranscriberError.notInstalled("Bilinmeyen TinyASR paketi: \(packID)")
            }
            return try loadOrReuseModelLocked(pack: pack, directory: dir)
        }
    }

    func detectInstalledLanguage(in samples: [Float], in customDir: URL? = nil) -> (pack: TinyASRModelPack, lang: String, probability: Float)? {
        stateQueue.sync {
            let dir = Self.modelDirectory(baseDirectory: customDir)
            let installed = Self.installedPacks(in: dir)
            guard !installed.isEmpty else { return nil }

            // Tüm kurulu paketlerin dillerini topla (sırayı ve benzersizliği koru)
            var candidateLangs: [String] = []
            var langToPack: [String: TinyASRModelPack] = [:]
            for pack in installed {
                for code in pack.languages where langToPack[code] == nil {
                    langToPack[code] = pack
                    candidateLangs.append(code)
                }
            }

            if candidateLangs.count == 1, let only = candidateLangs.first, let pack = langToPack[only] {
                return (pack, only, 1.0)
            }

            guard let lid = loadOrReuseLIDLocked(directory: dir),
                  let detected = lid.detectLanguage(in: samples, allowedLanguages: candidateLangs) else {
                return nil
            }
            let norm = Self.normalizeLanguageCode(detected.code)
            if let pack = langToPack[detected.code] ?? langToPack[norm] {
                return (pack, detected.code, detected.probability)
            }
            return nil
        }
    }

    private func loadOrReuseModelLocked(pack: TinyASRModelPack, directory: URL) throws -> TinyASRLoadedModel {
        let cacheKey = "\(directory.path)::\(pack.id)"
        if let existing = cachedModels[cacheKey] {
            scheduleIdleUnloadLocked()
            return existing
        }

        // Yeni paketi yüklemeden önce eskisini boşalt ki tepe RAM 2× katlanmasın (max 1 aktif paket).
        if !cachedModels.isEmpty {
            cachedModels.removeAll(keepingCapacity: false)
            Self.reclaimFreedMemory()
        }

        let asrURL = directory.appendingPathComponent(pack.filename)
        let vadURL = directory.appendingPathComponent(Self.vadFilename)
        let paraURL = directory.appendingPathComponent(Self.paraFilename)

        guard FileManager.default.fileExists(atPath: vadURL.path) else {
            throw TinyASRTranscriberError.notInstalled("TinyASR VAD dosyası (\(Self.vadFilename)) bulunamadı.")
        }
        guard FileManager.default.fileExists(atPath: asrURL.path) else {
            throw TinyASRTranscriberError.notInstalled("TinyASR dil paketi (\(pack.filename)) kurulu değil.")
        }

        let loaded = try TinyASRLoadedModel(
            packID: pack.id,
            asrPath: asrURL.path,
            vadPath: vadURL.path,
            paraPath: FileManager.default.fileExists(atPath: paraURL.path) ? paraURL.path : nil
        )
        cachedModels[cacheKey] = loaded
        scheduleIdleUnloadLocked()
        return loaded
    }

    private func loadOrReuseLIDLocked(directory: URL) -> TinyLIDLoadedModel? {
        if let existing = cachedLID, cachedLIDDirectory == directory {
            return existing
        }
        let lidURL = directory.appendingPathComponent(Self.lidFilename)
        guard FileManager.default.fileExists(atPath: lidURL.path) else { return nil }
        let vadURL = directory.appendingPathComponent(Self.vadFilename)
        let loaded = TinyLIDLoadedModel(
            lidPath: lidURL.path,
            vadPath: FileManager.default.fileExists(atPath: vadURL.path) ? vadURL.path : nil
        )
        cachedLID = loaded
        cachedLIDDirectory = directory
        return loaded
    }

    // MARK: - Bağlam Önyargısı (Context Biasing)

    static func buildContextBiasText(customVocabulary: String, targetContext: TargetContext?) -> (title: String?, description: String?) {
        let terms = CustomVocabularyParser.terms(from: customVocabulary)
        let title = terms.isEmpty ? nil : terms.joined(separator: ", ")

        var descParts: [String] = []
        if let app = targetContext?.appName, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            descParts.append(app)
        }
        if let urlStr = targetContext?.pageURL,
           let host = URL(string: urlStr)?.host,
           !host.isEmpty {
            descParts.append(host)
        }
        let description = descParts.isEmpty ? nil : descParts.joined(separator: " - ")
        return (title, description)
    }

    // MARK: - Canlı Akış Oturumu (Streaming + 2. Geçiş Beam=4)

    public func startLiveSession(
        language: String = "tr",
        customVocabulary: String = "",
        targetContext: TargetContext? = nil,
        modelDirectory customDir: URL? = nil,
        onInterim: ((String) -> Void)?,
        completion: @escaping (TranscriptionResult) -> Void
    ) -> LiveStreamSession {
        LiveTinyASRStreamSession(
            transcriber: self,
            language: language,
            customVocabulary: customVocabulary,
            targetContext: targetContext,
            modelDirectory: customDir,
            onInterim: onInterim,
            completion: completion
        )
    }

    // MARK: - Toplu (Dosya/Tampon) Deşifre

    public func transcribe(
        audioData: Data,
        language: String = "tr",
        customVocabulary: String = "",
        targetContext: TargetContext? = nil,
        modelDirectory customDir: URL? = nil,
        completion: @escaping (TranscriptionResult) -> Void
    ) {
        let start = CFAbsoluteTimeGetCurrent()
        let dir = Self.modelDirectory(baseDirectory: customDir)
        let normLang = Self.normalizeLanguageCode(language)

        if let readiness = Self.readinessMessage(language: normLang, in: dir) {
            DispatchQueue.main.async {
                completion(TranscriptionResult(
                    success: false,
                    text: "",
                    latency: 0,
                    error: readiness,
                    provider: "tinyasr",
                    model: Self.preferredPack(for: normLang, in: dir).id
                ))
            }
            return
        }

        stateQueue.async { [weak self] in
            guard let self else { return }
            let samples = Self.pcmFloatSamples(fromAudioData: audioData)
            guard !samples.isEmpty else {
                let latency = CFAbsoluteTimeGetCurrent() - start
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: true,
                        text: "",
                        latency: latency,
                        provider: "tinyasr",
                        model: Self.preferredPack(for: normLang, in: dir).id
                    ))
                }
                return
            }

            do {
                let loadedModel: TinyASRLoadedModel
                let resolvedLang: String

                if normLang == "auto",
                   let detected = self.detectInstalledLanguageLocked(in: samples, directory: dir) {
                    loadedModel = try self.loadOrReuseModelLocked(pack: detected.pack, directory: dir)
                    resolvedLang = loadedModel.matchingLanguageCode(for: detected.lang)
                        ?? loadedModel.supportedLanguages.first
                        ?? detected.lang
                } else {
                    let pack = Self.preferredPack(for: normLang, in: dir)
                    loadedModel = try self.loadOrReuseModelLocked(pack: pack, directory: dir)
                    resolvedLang = (normLang == "auto")
                        ? (loadedModel.supportedLanguages.first ?? "tr")
                        : (loadedModel.matchingLanguageCode(for: normLang) ?? loadedModel.supportedLanguages.first ?? normLang)
                }

                self.setEngineState(.ready(packID: loadedModel.packID))

                let text = try Self.transcribeFile(
                    model: loadedModel,
                    language: resolvedLang,
                    samples: samples,
                    customVocabulary: customVocabulary,
                    targetContext: targetContext
                )

                let latency = CFAbsoluteTimeGetCurrent() - start
                self.scheduleIdleUnloadLocked()
                Self.reclaimFreedMemory()
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: true,
                        text: text,
                        latency: latency,
                        provider: "tinyasr",
                        model: "tinyasr/\(loadedModel.packID):\(resolvedLang)"
                    ))
                }
            } catch {
                let latency = CFAbsoluteTimeGetCurrent() - start
                DispatchQueue.main.async {
                    completion(TranscriptionResult(
                        success: false,
                        text: "",
                        latency: latency,
                        error: error.localizedDescription,
                        provider: "tinyasr",
                        model: Self.preferredPack(for: normLang, in: dir).id
                    ))
                }
            }
        }
    }

    private func detectInstalledLanguageLocked(in samples: [Float], directory: URL) -> (pack: TinyASRModelPack, lang: String, probability: Float)? {
        let installed = Self.installedPacks(in: directory)
        guard !installed.isEmpty else { return nil }
        var candidateLangs: [String] = []
        var langToPack: [String: TinyASRModelPack] = [:]
        for pack in installed {
            for code in pack.languages where langToPack[code] == nil {
                langToPack[code] = pack
                candidateLangs.append(code)
            }
        }
        if candidateLangs.count == 1, let only = candidateLangs.first, let pack = langToPack[only] {
            return (pack, only, 1.0)
        }
        guard let lid = loadOrReuseLIDLocked(directory: directory),
              let detected = lid.detectLanguage(in: samples, allowedLanguages: candidateLangs) else {
            return nil
        }
        let norm = Self.normalizeLanguageCode(detected.code)
        if let pack = langToPack[detected.code] ?? langToPack[norm] {
            return (pack, detected.code, detected.probability)
        }
        return nil
    }

    static func transcribeFile(
        model: TinyASRLoadedModel,
        language: String,
        samples: [Float],
        customVocabulary: String,
        targetContext: TargetContext?
    ) throws -> String {
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let file = language.withCString({ langC in
            tinyasr_file_new(model.pointer, langC, 0, &errBuf, errBuf.count)
        }) else {
            let reason = String(cString: errBuf)
            throw TinyASRTranscriberError.inferenceFailed(reason.isEmpty ? "Dosya oturumu açılamadı." : reason)
        }
        defer { tinyasr_file_free(file) }

        let bias = buildContextBiasText(customVocabulary: customVocabulary, targetContext: targetContext)
        if bias.title != nil || bias.description != nil {
            withOptionalCString(bias.title) { titleC in
                withOptionalCString(bias.description) { descC in
                    tinyasr_file_set_context(file, titleC, descC, nil, 0)
                }
            }
        }

        // Parçalar halinde it ve hazır cümleleri anında çek (sabit ~2-3 MiB RAM)
        var collectedWords: [TinyASRWord] = []
        let decoder = JSONDecoder()
        let chunkSize = 16_000 * 4 // 4 saniye
        var offset = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            while offset < buf.count {
                let n = min(chunkSize, buf.count - offset)
                tinyasr_file_push(file, base.advanced(by: offset), n)
                offset += n
                while let cJson = tinyasr_file_next(file) {
                    if let data = String(cString: cJson).data(using: .utf8),
                       let piece = try? decoder.decode([TinyASRWord].self, from: data) {
                        collectedWords.append(contentsOf: piece)
                    }
                }
            }
        }

        tinyasr_file_finish(file)
        while let cJson = tinyasr_file_next(file) {
            if let data = String(cString: cJson).data(using: .utf8),
               let piece = try? decoder.decode([TinyASRWord].self, from: data) {
                collectedWords.append(contentsOf: piece)
            }
        }

        return TinyASRTranscriptAccumulator.render(words: collectedWords, stripTrailingEllipsis: true)
    }

    // MARK: - PCM16 -> Float32 Dönüşümü (Accelerate SIMD)

    /// WAV (44 bayt RIFF başlığı) veya ham 16 kHz mono Int16 PCM verisini [-1, 1] Float32 dizisine çevirir.
    public static func pcmFloatSamples(fromAudioData audioData: Data) -> [Float] {
        let pcm: Data
        if audioData.count > 44, String(data: audioData.prefix(4), encoding: .ascii) == "RIFF" {
            // "data" chunk başlığını bul (standart 44 bayt dışı başlıkları da destekler)
            if let dataMarker = "data".data(using: .ascii),
               let range = audioData.range(of: dataMarker, in: 12..<min(audioData.count, 256)),
               range.upperBound + 4 <= audioData.count {
                pcm = audioData.subdata(in: (range.upperBound + 4)..<audioData.count)
            } else {
                pcm = audioData.subdata(in: 44..<audioData.count)
            }
        } else {
            pcm = audioData
        }
        return pcm16ToFloat32(pcm)
    }

    public static func pcm16ToFloat32(_ pcmData: Data) -> [Float] {
        var out: [Float] = []
        pcm16ToFloat32(pcmData, into: &out)
        return out
    }

    /// 16 kHz mono Int16 PCM verisini mevcut `[Float]` scratch tamponuna sıfır ek
    /// tahsisle (`vDSP_vflt16` + `vDSP_vsmul`) dönüştürür.
    public static func pcm16ToFloat32(_ pcmData: Data, into out: inout [Float]) {
        let count = pcmData.count / MemoryLayout<Int16>.size
        guard count > 0 else {
            out.removeAll(keepingCapacity: true)
            return
        }
        if out.count != count {
            out = [Float](repeating: 0, count: count)
        }
        var scale: Float = 1.0 / 32768.0
        pcmData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let aligned = Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0
            if aligned {
                let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                vDSP_vflt16(int16Ptr, 1, &out, 1, vDSP_Length(count))
                vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(count))
            } else {
                for i in 0..<count {
                    let sample = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self).littleEndian
                    out[i] = Float(sample) * scale
                }
            }
        }
    }

    // MARK: - Uygulama İçi Model İndirici (HuggingFace -> ~/.voice_typing/stt/tinyasr)

    public func downloadPack(
        packID: String,
        includeSupportFiles: Bool = true,
        in customDir: URL? = nil,
        onProgress: ((Double, String) -> Void)? = nil,
        completion: @escaping (Result<TinyASRModelPack, Error>) -> Void
    ) {
        guard let pack = Self.pack(forID: packID) else {
            completion(.failure(TinyASRTranscriberError.notInstalled("Geçersiz paket: \(packID)")))
            return
        }

        let dir = Self.modelDirectory(baseDirectory: customDir)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

                var filesToFetch: [(filename: String, label: String)] = []
                if includeSupportFiles {
                    if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.vadFilename).path) {
                        filesToFetch.append((Self.vadFilename, "Silero VAD"))
                    }
                    if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.paraFilename).path) {
                        filesToFetch.append((Self.paraFilename, "Paragraf Modeli"))
                    }
                    if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.lidFilename).path) {
                        filesToFetch.append((Self.lidFilename, "Dil Algılama (TinyLID)"))
                    }
                }
                if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(pack.filename).path) {
                    filesToFetch.append((pack.filename, pack.id))
                }

                let totalFiles = max(1, filesToFetch.count)
                for (index, item) in filesToFetch.enumerated() {
                    let baseProgress = Double(index) / Double(totalFiles)
                    let span = 1.0 / Double(totalFiles)
                    let label = "İndiriliyor: \(item.label)"
                    self.setEngineState(.downloading(progress: baseProgress, label: label))
                    if let onProgress {
                        DispatchQueue.main.async { onProgress(baseProgress, label) }
                    }

                    let remoteURL = URL(string: "\(Self.huggingFaceModelsBaseURL)/\(item.filename).gz")!
                    let destURL = dir.appendingPathComponent(item.filename)
                    try self.downloadAndGunzip(from: remoteURL, to: destURL) { fileFraction in
                        let overall = baseProgress + fileFraction * span
                        let pct = Int((overall * 100).rounded())
                        let msg = "\(label) (%\(pct))"
                        self.setEngineState(.downloading(progress: overall, label: msg))
                        if let onProgress {
                            DispatchQueue.main.async { onProgress(overall, msg) }
                        }
                    }
                }

                // İndirme bitti -> modeli ısıt ve hazır olarak işaretle
                self.setEngineState(.loading)
                let loaded = try self.loadOrReuseModel(packID: pack.id, in: dir)
                self.setEngineState(.ready(packID: loaded.packID))
                DispatchQueue.main.async {
                    onProgress?(1.0, "Hazır")
                    completion(.success(pack))
                }
            } catch {
                self.setEngineState(.failed(error.localizedDescription))
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private func downloadAndGunzip(from url: URL, to destinationURL: URL, onProgress: @escaping (Double) -> Void) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var downloadedTempURL: URL?
        var downloadError: Error?

        let delegate = TinyASRDownloadDelegate(onProgress: onProgress) { result in
            switch result {
            case .success(let tmp):
                downloadedTempURL = tmp
            case .failure(let err):
                downloadError = err
            }
            semaphore.signal()
        }

        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: url)
        stateLock.lock()
        _activeDownloadTask = task
        stateLock.unlock()
        task.resume()
        semaphore.wait()

        stateLock.lock()
        if _activeDownloadTask === task { _activeDownloadTask = nil }
        stateLock.unlock()

        if let downloadError {
            throw downloadError
        }
        guard let tmpGzURL = downloadedTempURL else {
            throw TinyASRTranscriberError.loadFailed("İndirme tamamlanamadı: \(url.lastPathComponent)")
        }
        defer { try? FileManager.default.removeItem(at: tmpGzURL) }

        let partOutURL = destinationURL.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partOutURL)
        defer { try? FileManager.default.removeItem(at: partOutURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-c", tmpGzURL.path]

        FileManager.default.createFile(atPath: partOutURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: partOutURL)
        let errPipe = Pipe()
        process.standardOutput = outHandle
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()
        try outHandle.close()

        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw TinyASRTranscriberError.loadFailed("Arşiv açılamadı (\(destinationURL.lastPathComponent)): \(errText)")
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: partOutURL)
        } else {
            try FileManager.default.moveItem(at: partOutURL, to: destinationURL)
        }
    }
}

private final class TinyASRDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    private let onComplete: (Result<URL, Error>) -> Void
    private var finished = false

    init(onProgress: @escaping (Double) -> Void, onComplete: @escaping (Result<URL, Error>) -> Void) {
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(TinyASRTranscriberError.loadFailed("HTTP \(http.statusCode) indirme hatası.")))
            return
        }
        let copyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-\(UUID().uuidString).gz")
        do {
            try FileManager.default.moveItem(at: location, to: copyURL)
            finish(.success(copyURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        onComplete(result)
    }
}

func withOptionalCString<Result>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> Result) -> Result {
    guard let string, !string.isEmpty else {
        return body(nil)
    }
    return string.withCString { body($0) }
}
