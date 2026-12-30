import Foundation
import AppKit

private struct DictationPermissionSnapshot {
    let accessibilityGranted: Bool
    let microphoneStatus: PermissionStatus
    let speechStatus: PermissionStatus

    func readinessMessage(for config: AppConfig) -> String? {
        guard accessibilityGranted else {
            return "Erişilebilirlik izni gerekli"
        }

        switch microphoneStatus {
        case .authorized:
            break
        case .restricted:
            return "Mikrofon erişimi kısıtlı"
        default:
            return "Mikrofon izni gerekli"
        }

        // Sağlayıcı gereksinimleri kayıt defterindeki yeteneklerden türetilir:
        // Apple Speech Konuşma Tanıma izni ister, bulut
        // sağlayıcıları ise API anahtarı. Kullanıcıya gösterilen metinler
        // önceki sürümle birebir aynı tutulmuştur.
        let descriptor = TranscriptionProviderRegistry.descriptor(for: config.provider)

        if descriptor.capabilities.contains(.requiresSpeechPermission) {
            guard speechStatus == .authorized else {
                return speechStatus == .restricted
                    ? "Apple Speech erişimi kısıtlı"
                    : "Apple Speech izni gerekli"
            }
        } else if descriptor.isMissingAPIKey(in: config) {
            return "\(descriptor.readinessShortName) API anahtarı gerekli"
        }

        if descriptor.id == "tinyasr" {
            return TinyASRTranscriber.readinessMessage(language: config.language)
        }
        if descriptor.id == "seda" {
            return SedaTranscriber.readinessMessage(language: config.language)
        }
        if descriptor.id == "qwen_asr" {
            return QwenASRTranscriber.readinessMessage(model: config.qwen_model)
        }

        return nil
    }
}

public class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem?
    private var toggleRecordMenuItem: NSMenuItem?
    private var tinyASRMenuItem: NSMenuItem!
    private var appleMenuItem: NSMenuItem!
    private var qwenASRMenuItem: NSMenuItem!
    private var groqMenuItem: NSMenuItem!
    private var geminiMenuItem: NSMenuItem!
    private var assemblyAIMenuItem: NSMenuItem!
    private var sedaMenuItem: NSMenuItem!
    private var holdModeMenuItem: NSMenuItem!
    private var smartModeMenuItem: NSMenuItem!
    private var toggleModeMenuItem: NSMenuItem!
    private var soundEffectsMenuItem: NSMenuItem!
    private var restoreClipboardMenuItem: NSMenuItem?
    private var muteAudioMenuItem: NSMenuItem!
    private var pauseMediaMenuItem: NSMenuItem!
    private var launchAtLoginMenuItem: NSMenuItem!
    private var triggerKeyMenuItems: [NSMenuItem] = []

    // Geçmiş & Gelişmiş Özellikler
    private var historyParentMenuItem: NSMenuItem!
    private var historyMenu: NSMenu!
    private var hapticMenuItem: NSMenuItem!
    private var fillerWordsMenuItem: NSMenuItem!
    private var saveHistoryMenuItem: NSMenuItem!
    private var onlyInTextFieldsMenuItem: NSMenuItem!
    private var inputMethodMenuItem: NSMenuItem!
    private var providerParentMenuItem: NSMenuItem!

    private var isTranscribing: Bool = false
    private var isFinishingRecord: Bool = false
    private var activeTargetContext: TargetContext?
    private var activeDictationConfig: AppConfig?
    private var activeAccessibilityLease: TargetAppAccessibilityLease?
    private var activeRecoveryID: UUID?
    private var activeDelivery: PendingDictationDelivery?
    private var pendingDeliveries: [UInt64: PendingDictationDelivery] = [:]
    private var recoverAudioMenuItem: NSMenuItem?
    private var retranscribeRecoveryMenuItem: NSMenuItem?
    private var repasteLastMenuItem: NSMenuItem?
    private var postRollWorkItem: DispatchWorkItem?
    private var postRollGeneration: UInt64 = 0
    private var currentLiveSession: (any LiveStreamSession)?
    private var liveTranslation: LiveTranslationCoordinator?
    private var hasLiveTranslationPreview: Bool = false
    private var lastRecordedAudioData: Data?
    private var revertStatusTimer: Timer?
    private var isExplicitQuit: Bool = false
    private let recordingStartCoordinator = RecordingStartCoordinator()
    private var activeStartLatencyTrace: RecordingStartLatencyTrace?
    private var activeStopLatencyTrace: RecordingStopLatencyTrace?
    private var isPreparingRecord = false
    private var pendingRecordStartGeneration: UInt64 = 0
    private var deliveryGate = DictationDeliveryGate()
    private var permissionSnapshot: DictationPermissionSnapshot?

    public override init() {
        super.init()
    }

    private var readyMenuText: String {
        let config = ConfigManager.shared.config
        let keyName = TriggerKeyOption.shortName(for: config.trigger_key)
        if config.enable_translation {
            return config.trigger_key == 61
                ? "Hazır (Sağ Option: Çeviri · Normal dikte için başka tuş seçin)"
                : "Hazır (\(keyName): Dikte · Sağ Option: Çeviri)"
        }
        return "Durum: Hazır (\(keyName) Tuşuna Basın)"
    }

    static func updateStatusButtonAccessibility(_ button: NSStatusBarButton, config: AppConfig) {
        let keyName = TriggerKeyOption.shortName(for: config.trigger_key)
        let help: String
        if config.enable_translation {
            help = config.trigger_key == 61
                ? "Sağ Option: Çeviri · Normal dikte için başka tuş seçin"
                : "\(keyName): Dikte · Sağ Option: Çeviri"
        } else {
            help = "\(keyName) ile Sesle Yazma"
        }
        // AppKit'in menü çubuğu açıklama balonu ekranda kalabildiğinden,
        // kısayolu yalnızca erişilebilirlik yardımı ve menüde gösteriyoruz.
        button.toolTip = nil
        button.setAccessibilityLabel("Voice Typing")
        button.setAccessibilityHelp(help)
    }

    /// Recorder tamamlanan her oturum için WAV döndürür; ağ/yerel deşifreye
    /// yalnızca gerçek PCM içeren ve dijital sessizlik olmayan kayıt gönderilir.
    static func shouldSubmitRecording(_ data: Data?) -> Bool {
        guard let data = data, data.count > 44 else { return false }
        return !AudioRecorder.isAudioSilent(data: data)
    }

    /// Canlı oturumda sessizlik dahil her PCM bloğu süre ve sıra korunarak iletilir.
    static func livePCMChunkForForwarding(_ data: Data) -> Data {
        data
    }

    /// A recorder callback must keep forwarding to its own session, even if a
    /// later recording has already replaced currentLiveSession.
    static func liveAudioForwarder(
        for session: (any LiveStreamSession)?,
        onAudio: @escaping () -> Void
    ) -> (Data) -> Void {
        { chunk in
            guard let session else { return }
            onAudio()
            session.sendAudioChunk(livePCMChunkForForwarding(chunk))
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Sistem kapanışı / oturum kapatma durumunda temiz çıkışa izin ver
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isExplicitQuit = true
        }


        // Menu Bar Status Item Oluştur (Sabit premium ses dalgası ikonu)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = getWaveformIcon()
            button.imagePosition = .imageOnly
            button.title = ""
            Self.updateStatusButtonAccessibility(button, config: ConfigManager.shared.config)
        }

        buildMenu()

        // First-use AppKit layer creation and procedural sound synthesis must not
        // sit on the dictation keydown path. This does not open the microphone.
        RecordingHUD.shared.warm()
        _ = SoundManager.shared
        _ = AudioRecorder.shared
        if ConfigManager.shared.config.enable_translation {
            TranslationService.shared.warmConnection(for: ConfigManager.shared.config)
        }

        // Ayarlar güncellendiğinde menüyü yenile (SettingsWindowController açılana kadar belleğe yüklenmez)
        SettingsWindowController.sharedConfigUpdatedHandler = { [weak self] in
            KeyListener.shared.updateTriggerKeyConfiguration()
            self?.refreshPermissionSnapshot()
            if TranscriptionProviderRegistry.supports(.requiresSpeechPermission, providerID: ConfigManager.shared.config.provider),
               self?.permissionSnapshot?.speechStatus == .authorized {
                Transcriber.shared.warmAppleSpeech(language: ConfigManager.shared.config.language)
            } else if TranscriptionProviderRegistry.normalize(ConfigManager.shared.config.provider) == "tinyasr" {
                Transcriber.shared.warmTinyASR(language: ConfigManager.shared.config.language)
            } else if TranscriptionProviderRegistry.normalize(ConfigManager.shared.config.provider) == "qwen_asr" {
                Transcriber.shared.warmQwenASR(config: ConfigManager.shared.config)
            }
            if ConfigManager.shared.config.enable_translation {
                TranslationService.shared.warmConnection(for: ConfigManager.shared.config)
            }
            self?.refreshHistoryMenu()
            self?.refreshMenuStates()
        }

        // Dikte geçmişi güncellendiğinde menüyü yenile
        DictationHistoryManager.shared.onHistoryUpdated = { [weak self] in
            self?.refreshHistoryMenu()
        }

        // Qwen3 ANE ve TinyASR durum değişimlerinde menüyü güncelle
        Transcriber.shared.setQwenASREngineStateObserver { [weak self] _ in
            self?.refreshMenuStates()
        }
        Transcriber.shared.setTinyASREngineStateObserver { [weak self] _ in
            self?.refreshMenuStates()
        }

        // İzinleri başlat ve hazır olduğunda ses ve tuş dinleyicisini aktive et
        startPermissionsFlow()
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        // Kullanıcı Sistem Ayarları'ndan döndüğünde izin cache'i güncellenir.
        // Kayıt hot path'i bu sayede TCC IPC'si çalıştırmadan karar verebilir.
        refreshPermissionSnapshot()
        refreshMenuStates()
    }

    private func startPermissionsFlow() {
        // Mikrofon her sağlayıcı için gereklidir. Apple Speech izni ise yalnızca
        // Apple sağlayıcısı seçiliyken istenir; bulut sağlayıcı kullanan kişiye
        // gereksiz bir sistem izin penceresi göstermeyiz.
        PermissionManager.shared.requestMicrophonePermission { [weak self] micGranted in
            let provider = TranscriptionProviderRegistry.normalize(ConfigManager.shared.config.provider)
            let needsSpeechPermission = TranscriptionProviderRegistry.supports(.requiresSpeechPermission, providerID: provider)
            print("[AppDelegate] Mikrofon izni durumu: \(micGranted)")
            if micGranted {
                AudioRecorder.shared.warm()
            }
            Transcriber.shared.warmLiveWebSocket(provider: provider)

            guard needsSpeechPermission, micGranted else {
                if !needsSpeechPermission {
                    print("[AppDelegate] Apple Speech izni atlandı (aktif sağlayıcı: \(provider)).")
                }
                if micGranted && provider == "tinyasr" {
                    Transcriber.shared.warmTinyASR(language: ConfigManager.shared.config.language)
                } else if micGranted && provider == "qwen_asr" {
                    Transcriber.shared.warmQwenASR(config: ConfigManager.shared.config)
                }
                DispatchQueue.main.async {
                    self?.checkAccessibilityAndActivate()
                }
                return
            }

            PermissionManager.shared.requestSpeechRecognitionPermission { speechGranted in
                print("[AppDelegate] Konuşma tanıma izni durumu: \(speechGranted)")
                if speechGranted {
                    Transcriber.shared.warmAppleSpeech(language: ConfigManager.shared.config.language)
                }
                DispatchQueue.main.async {
                    self?.checkAccessibilityAndActivate()
                }
            }
        }
    }

    private func checkAccessibilityAndActivate() {
        refreshPermissionSnapshot()
        if permissionSnapshot?.accessibilityGranted == true {
            // Erişilebilirlik hazır olduğunda tuş dinleyicisi kurulabilir. Mikrofon
            // veya sağlayıcı izni eksikse kullanıcıya kayıt anında anlamlı bilgi verilir.
            print("[AppDelegate] ✅ Erişilebilirlik hazır. Voice Typing aktif edildi.")
            setupKeyListener()
            SoundManager.shared.playStartup()
            refreshMenuStates()
        } else {
            // Erişilebilirlik izni eksikse, Sistem Ayarları'nı kapatmayan ve izin verilince otomatik kapanan minimal pencereyi göster
            print("[AppDelegate] ⚠️ Erişilebilirlik izni bekleniyor, yönlendirici açılıyor...")
            AccessibilityPromptController.shared.showPrompt { [weak self] in
                print("[AppDelegate] 🎉 Erişilebilirlik izni verildi! Sistem başlatılıyor.")
                self?.refreshPermissionSnapshot()
                self?.setupKeyListener()
                SoundManager.shared.playStartup()
                self?.refreshMenuStates()

                // İzinler tamamlandığında doğrudan Ayarlar penceresindeki İzinler sekmesine git
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    SettingsWindowController.shared.showWindow(nil)
                    SettingsWindowController.shared.selectTab(index: 2) // İzinler sekmesi
                }
            }
        }
    }

    private func buildMenu() {
        let menu = NSMenu()
        // Menü her açıldığında durumlar tazelenir (ör. giriş yöntemi Sistem
        // Ayarları'ndan yeni etkinleştirildiyse onay işareti hemen düzelir).
        menu.delegate = self

        // Durum ve menüden hızlı kayıt kontrolü. Bu öğeler daha önce yalnızca
        // değişken olarak tutuluyordu; kullanıcı menüden kayıt başlatamıyordu.
        statusMenuItem = NSMenuItem(title: readyMenuText, action: nil, keyEquivalent: "")
        statusMenuItem?.isEnabled = false
        if let statusMenuItem {
            menu.addItem(statusMenuItem)
        }

        toggleRecordMenuItem = NSMenuItem(title: "🎙️ Sesle Yazmayı Başlat (Kayıt)", action: #selector(toggleRecordAction), keyEquivalent: "")
        toggleRecordMenuItem?.target = self
        if let toggleRecordMenuItem {
            menu.addItem(toggleRecordMenuItem)
        }

        repasteLastMenuItem = NSMenuItem(title: "📋 Son Dikteyi Yeniden Yapıştır (⌥⇧V)", action: #selector(repasteLastDictationMenuAction), keyEquivalent: "")
        repasteLastMenuItem?.target = self
        if let repasteLastMenuItem {
            menu.addItem(repasteLastMenuItem)
        }

        menu.addItem(NSMenuItem.separator())

        // 1. Ayarlar Penceresi (Temiz Apple HIG standardı, çift ikon önlendi)
        let settingsItem = NSMenuItem(title: "Ayarlar...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = nil
        menu.addItem(settingsItem)

        // 3. Tetikleyici Tuş Submenu
        let keyMenu = NSMenu()
        let quickKeys: [(Int, String)] = [
            (54, "Sağ Command (Right ⌘)"),
            (58, "Sol Option (Left ⌥)"),
            (61, "Sağ Option (Right ⌥)"),
            (62, "Sağ Control (Right ⌃)"),
            (63, "Fn / Globe (fn)")
        ]
        triggerKeyMenuItems.removeAll()
        for (code, label) in quickKeys {
            let item = NSMenuItem(title: label, action: #selector(selectTriggerKeyAction(_:)), keyEquivalent: "")
            item.tag = code
            item.target = self
            keyMenu.addItem(item)
            triggerKeyMenuItems.append(item)
        }
        keyMenu.addItem(NSMenuItem.separator())
        let customizeItem = NSMenuItem(title: "Özel Tuş Ata...", action: #selector(openSettingsShortcutTab), keyEquivalent: "")
        customizeItem.target = self
        keyMenu.addItem(customizeItem)

        let keyParent = NSMenuItem(title: "Tetikleyici Tuş", action: nil, keyEquivalent: "")
        keyParent.submenu = keyMenu

        // 4. Tetikleme Modu Submenu
        let modeMenu = NSMenu()
        holdModeMenuItem = NSMenuItem(title: "Basılı Tut (Push-to-Talk)", action: #selector(selectHoldMode), keyEquivalent: "")
        holdModeMenuItem.target = self
        modeMenu.addItem(holdModeMenuItem)

        smartModeMenuItem = NSMenuItem(title: "Akıllı Hibrit (Smart)", action: #selector(selectSmartMode), keyEquivalent: "")
        smartModeMenuItem.target = self
        modeMenu.addItem(smartModeMenuItem)

        toggleModeMenuItem = NSMenuItem(title: "Aç / Kapa (Toggle)", action: #selector(selectToggleMode), keyEquivalent: "")
        toggleModeMenuItem.target = self
        modeMenu.addItem(toggleModeMenuItem)

        let modeParent = NSMenuItem(title: "Tetikleme Modu", action: nil, keyEquivalent: "")
        modeParent.submenu = modeMenu

        // 5. Sağlayıcı Submenu
        let providerMenu = NSMenu()
        tinyASRMenuItem = NSMenuItem(title: "TinyASR (Çevrimdışı · 75 Dil · Önerilen)", action: #selector(selectTinyASRProvider), keyEquivalent: "")
        tinyASRMenuItem.target = self
        providerMenu.addItem(tinyASRMenuItem)

        let appleMenuTitle = AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
            ? "Apple ANE · SpeechAnalyzer (çevrimdışı, 0 TL)"
            : "Apple (cihaz içi, ücretsiz)"
        appleMenuItem = NSMenuItem(title: appleMenuTitle, action: #selector(selectAppleProvider), keyEquivalent: "")
        appleMenuItem.target = self
        providerMenu.addItem(appleMenuItem)

        qwenASRMenuItem = NSMenuItem(title: "Qwen3-ASR 1.7B (ANE · Çevrimdışı)", action: #selector(selectQwenASRProvider), keyEquivalent: "")
        qwenASRMenuItem.target = self
        providerMenu.addItem(qwenASRMenuItem)

        geminiMenuItem = NSMenuItem(title: "Gemini (canlı önizleme)", action: #selector(selectGeminiProvider), keyEquivalent: "")
        geminiMenuItem.target = self
        providerMenu.addItem(geminiMenuItem)

        groqMenuItem = NSMenuItem(title: "Groq Whisper (en hızlı)", action: #selector(selectGroqProvider), keyEquivalent: "")
        groqMenuItem.target = self
        providerMenu.addItem(groqMenuItem)

        assemblyAIMenuItem = NSMenuItem(title: "AssemblyAI", action: #selector(selectAssemblyAIProvider), keyEquivalent: "")
        assemblyAIMenuItem.target = self
        providerMenu.addItem(assemblyAIMenuItem)

        sedaMenuItem = NSMenuItem(title: "Harfiyen · Seda-v0.2 (yerel Türkçe)", action: #selector(selectSedaProvider), keyEquivalent: "")
        sedaMenuItem.target = self
        providerMenu.addItem(sedaMenuItem)

        // Ses tanıma motoru menüden tek tıkla değişir; başlık etkin olanı gösterir.
        providerParentMenuItem = NSMenuItem(title: "Ses Tanıma", action: nil, keyEquivalent: "")
        providerParentMenuItem.submenu = providerMenu
        menu.addItem(providerParentMenuItem)

        // 5b. Son Dikteler (History) Submenu
        historyMenu = NSMenu()
        historyParentMenuItem = NSMenuItem(title: "Son Dikteler", action: nil, keyEquivalent: "")
        historyParentMenuItem.submenu = historyMenu
        menu.addItem(historyParentMenuItem)
        refreshHistoryMenu()

        // Sade menü: yalnızca sık kullanılanlar. Tetikleyici tuş, mod
        // ve tüm tercihler Ayarlar penceresinde (öğeler durum takibi için
        // oluşturulur ama menüye eklenmez).

        soundEffectsMenuItem = NSMenuItem(title: "Ses Efektleri", action: #selector(toggleSoundEffects), keyEquivalent: "")
        soundEffectsMenuItem.target = self

        hapticMenuItem = NSMenuItem(title: "Dokunsal Titreşim (Trackpad)", action: #selector(toggleHapticFeedback), keyEquivalent: "")
        hapticMenuItem.target = self

        fillerWordsMenuItem = NSMenuItem(title: "Dolgu Kelimelerini Temizle", action: #selector(toggleFillerWords), keyEquivalent: "")
        fillerWordsMenuItem.target = self

        pauseMediaMenuItem = NSMenuItem(title: "Konuşurken Medyayı Duraklat (Play/Pause)", action: #selector(togglePauseMediaPlayback), keyEquivalent: "")
        pauseMediaMenuItem.target = self

        muteAudioMenuItem = NSMenuItem(title: "Konuşurken Medyayı Sustur", action: #selector(toggleMuteSystemAudio), keyEquivalent: "")
        muteAudioMenuItem.target = self

        saveHistoryMenuItem = NSMenuItem(title: "Dikte Geçmişini Kaydet", action: #selector(toggleSaveHistory), keyEquivalent: "")
        saveHistoryMenuItem.target = self

        onlyInTextFieldsMenuItem = NSMenuItem(title: "Sadece Yazı Alanında Çalıştır", action: #selector(toggleOnlyInTextFields), keyEquivalent: "")
        onlyInTextFieldsMenuItem.target = self

        inputMethodMenuItem = NSMenuItem(title: "Panoyu Kullanmadan Yaz", action: #selector(toggleDirectTyping), keyEquivalent: "")
        inputMethodMenuItem.target = self

        launchAtLoginMenuItem = NSMenuItem(title: "Başlangıçta Otomatik Çalıştır", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginMenuItem.target = self

        menu.addItem(NSMenuItem.separator())

        // Kurtarma Ses Deposu (Dictation Recovery)
        retranscribeRecoveryMenuItem = NSMenuItem(title: "🔄 Son Başarısız Sesi Yeniden Deşifre Et", action: #selector(retranscribeRecoveredAudioAction), keyEquivalent: "")
        retranscribeRecoveryMenuItem?.target = self
        if let retranscribeItem = retranscribeRecoveryMenuItem {
            menu.addItem(retranscribeItem)
        }

        recoverAudioMenuItem = NSMenuItem(title: Self.recoveryMenuTitle, action: #selector(exportRecoveredAudioAction), keyEquivalent: "")
        recoverAudioMenuItem?.target = self
        if let recItem = recoverAudioMenuItem {
            menu.addItem(recItem)
        }

        // 7. Çıkış
        let quitItem = NSMenuItem(title: "Çıkış", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshMenuStates()
    }

    private func refreshPermissionSnapshot() {
        // Konuşma Tanıma izni yalnızca Apple Speech kullanan sağlayıcılar için
        // anlamlıdır; bulut sağlayıcılarında gereksiz TCC sorgusu yapılmaz.
        let requiresSpeechPermission = TranscriptionProviderRegistry
            .descriptor(for: ConfigManager.shared.config.provider)
            .capabilities
            .contains(.requiresSpeechPermission)
        let speechStatus: PermissionStatus = requiresSpeechPermission
            ? PermissionManager.shared.getSpeechRecognitionStatus().status
            : .authorized

        permissionSnapshot = DictationPermissionSnapshot(
            accessibilityGranted: AXIsProcessTrusted(),
            microphoneStatus: PermissionManager.shared.getMicrophoneStatus().status,
            speechStatus: speechStatus
        )
    }

    private func dictationReadinessMessage(config: AppConfig? = nil) -> String? {
        if permissionSnapshot == nil {
            refreshPermissionSnapshot()
        }
        let resolvedConfig = config ?? ConfigManager.shared.config
        if let base = permissionSnapshot?.readinessMessage(for: resolvedConfig) {
            return base
        }
        // Yan etkisiz: motor yüklenirken kullanıcıya sessiz takılma yerine açık durum gösterilir.
        // (Yüklemeyi başlatan çağrı burada DEĞİL, kayıt başlangıcında yapılır; aksi halde
        // durum değişimi -> menü yenileme -> hazırlık mesajı döngüsü oluşurdu.)
        if TranscriptionProviderRegistry.normalize(resolvedConfig.provider) == "qwen_asr" {
            switch Transcriber.shared.qwenASREngineState {
            case .ready:
                return nil
            case .loading:
                return "Qwen3 ANE modeli hazırlanıyor… Birkaç saniye bekleyin"
            case .idle:
                return "Qwen3 ANE modeli yükleniyor… Birkaç saniye bekleyin"
            case .failed:
                return "Qwen3 ANE modeli yüklenemedi · Tekrar deneyin"
            }
        }
        return nil
    }

    private func showPrerequisiteNotice(_ message: String) {
        SoundManager.shared.playCancel()
        HapticManager.shared.playCancel()
        RecordingHUD.shared.showNotice(message: message, autoDismissDelay: 2.4)
        setStatus(title: "ℹ️", menuText: message, revertAfter: 2.4)
    }

    static func updateSedaMenuItem(_ item: NSMenuItem, installed: Bool, activeProvider: String) {
        item.isHidden = !installed
        item.state = activeProvider == "seda" ? .on : .off
    }

    private func refreshMenuStates() {
        let cfg = ConfigManager.shared.config
        // Menü işaretleri gerçekte kullanılacak sağlayıcıyı yansıtmalı; tanınmayan
        // bir kimlik varsayılana düştüğü için menü de onu işaretler.
        let activeProvider = TranscriptionProviderRegistry.normalize(cfg.provider)
        tinyASRMenuItem.state = (activeProvider == "tinyasr") ? .on : .off
        appleMenuItem.state = (activeProvider == "apple") ? .on : .off
        qwenASRMenuItem.state = (activeProvider == "qwen_asr") ? .on : .off
        geminiMenuItem.state = (activeProvider == "gemini") ? .on : .off
        groqMenuItem.state = (activeProvider == "groq") ? .on : .off
        assemblyAIMenuItem.state = (activeProvider == "assemblyai") ? .on : .off
        let sedaInstalled = SedaTranscriber.isInstalled()
        Self.updateSedaMenuItem(sedaMenuItem, installed: sedaInstalled, activeProvider: activeProvider)
        let qwenInstalled = QwenASRTranscriber.isInstalled(model: cfg.qwen_model)
        let tinyASRInstalled = TinyASRTranscriber.isInstalled(language: cfg.language)
        let providerNames = [
            "tinyasr": "TinyASR",
            "apple": "Apple",
            "qwen_asr": "Qwen3 ANE",
            "gemini": "Gemini",
            "groq": "Groq",
            "assemblyai": "AssemblyAI",
            "seda": "Seda-v0.2"
        ]
        let unavailable = (
            (activeProvider == "tinyasr" && !tinyASRInstalled) ||
            (activeProvider == "seda" && !sedaInstalled) ||
            (activeProvider == "qwen_asr" && !qwenInstalled)
        )
            ? " (kurulu değil)"
            : ""
        providerParentMenuItem?.title = "Ses Tanıma: \(providerNames[activeProvider] ?? activeProvider)\(unavailable)"

        holdModeMenuItem.state = (cfg.trigger_mode.lowercased() == "hold") ? .on : .off
        smartModeMenuItem.state = (cfg.trigger_mode.lowercased() == "smart") ? .on : .off
        toggleModeMenuItem.state = (cfg.trigger_mode.lowercased() == "toggle") ? .on : .off

        for item in triggerKeyMenuItems {
            item.state = (item.tag == cfg.trigger_key) ? .on : .off
        }

        soundEffectsMenuItem.state = cfg.play_sounds ? .on : .off
        hapticMenuItem?.state = cfg.haptic_feedback ? .on : .off
        fillerWordsMenuItem?.state = cfg.remove_filler_words ? .on : .off
        pauseMediaMenuItem.state = cfg.pause_media_playback ? .on : .off
        muteAudioMenuItem.state = cfg.mute_system_audio ? .on : .off
        saveHistoryMenuItem?.state = cfg.save_history ? .on : .off
        onlyInTextFieldsMenuItem?.state = cfg.only_in_text_fields ? .on : .off
        inputMethodMenuItem?.state = cfg.type_text_directly ? .on : .off
        inputMethodMenuItem?.toolTip = "Metni pano ve Cmd+V yerine doğrudan alana yazar (Mac uygulamaları) veya karakter olarak gönderir (tarayıcı, Slack vb.). Olmazsa Cmd+V'ye düşer."
        restoreClipboardMenuItem?.state = cfg.restore_clipboard ? .on : .off
        launchAtLoginMenuItem.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off

        SoundManager.shared.isEnabled = cfg.play_sounds

        if let button = statusItem.button {
            Self.updateStatusButtonAccessibility(button, config: cfg)
            button.image = getWaveformIcon()
            button.title = ""
        }

        let isRecording = AudioRecorder.shared.isRecording
        let isRecorderStopping = AudioRecorder.shared.isStoppingRecording
        if isTranscribing || isFinishingRecord || isRecorderStopping {
            toggleRecordMenuItem?.title = "⏳ Deşifre ediliyor..."
            toggleRecordMenuItem?.isEnabled = false
        } else if isRecording {
            toggleRecordMenuItem?.title = "⏹️ Kaydı Bitir ve Deşifre Et"
            toggleRecordMenuItem?.isEnabled = true
        } else {
            toggleRecordMenuItem?.title = "🎙️ Sesle Yazmayı Başlat (Kayıt)"
            toggleRecordMenuItem?.isEnabled = true
        }

        if !isRecording && !isRecorderStopping && !isTranscribing && !isFinishingRecord && revertStatusTimer == nil {
            statusMenuItem?.title = dictationReadinessMessage().map { "Durum: \($0)" } ?? readyMenuText
        }
        refreshRecoveryMenu()
    }

    static let recoveryMenuTitle = "💾 Son Sesi Masaüstüne Kaydet"

    static func updateRecoveryMenu(_ item: NSMenuItem?, hasRecovery: Bool) {
        item?.isHidden = !hasRecovery
        item?.title = recoveryMenuTitle
    }

    private func refreshRecoveryMenu() {
        let hasRecovery = DictationRecoveryAudioStore.shared.hasRecovery()
        Self.updateRecoveryMenu(recoverAudioMenuItem, hasRecovery: hasRecovery)
        retranscribeRecoveryMenuItem?.isHidden = !hasRecovery
    }

    @objc private func toggleRecordAction() {
        if isPreparingRecord {
            cancelPendingRecordStart(reason: "menuStop")
        } else if AudioRecorder.shared.isRecording || AudioRecorder.shared.isStoppingRecording || isFinishingRecord {
            handleRecordStop(duration: AudioRecorder.shared.currentRecordingDuration())
        } else {
            handleRecordStart()
        }
    }

    func startAutomationDictation(expectedBundleIdentifier: String?) -> String {
        let expected = expectedBundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let decision = AutomationStartDecision.resolve(
            expected: expected,
            frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            ownBundle: Bundle.main.bundleIdentifier ?? "com.antigravity.VoiceTyping",
            busy: isDictationActive
        )
        guard decision == .ready, let expected else { return decision.rawValue }
        handleRecordStart(expectedTargetBundleIdentifier: expected)
        return "requested"
    }

    func stopAutomationDictation() -> String {
        if isPreparingRecord {
            cancelPendingRecordStart(reason: "automationStop")
            return "cancelled"
        }
        if AudioRecorder.shared.isRecording {
            handleRecordStop(duration: AudioRecorder.shared.currentRecordingDuration())
            return "stopping"
        }
        return isTranscribing || isFinishingRecord || AudioRecorder.shared.isStoppingRecording ? "finishing" : "idle"
    }

    func openAutomationSettings() {
        openSettings()
    }

    @objc private func exportRecoveredAudioAction() {
        if let savedURL = DictationRecoveryAudioStore.shared.exportLatestRecoveryToDesktop() {
            RecordingHUD.shared.showSuccess(text: "Ses Masaüstüne Kaydedildi")
            let alert = NSAlert()
            alert.messageText = "Ses Başarıyla Kurtarıldı"
            alert.informativeText = "Son ses kaydınız Masaüstünüze kaydedildi:\n\(savedURL.lastPathComponent)"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Tamam")
            alert.runModal()
        } else {
            RecordingHUD.shared.showNotice(message: "Kurtarılacak ses yok")
            setStatus(title: "ℹ️", menuText: "Kurtarılacak ses yok", revertAfter: 1.8)
        }
    }

    @objc private func repasteLastDictationMenuAction() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.repasteLastDictation()
        }
    }

    private func repasteLastDictation() {
        guard !isDictationActive else { return }
        guard let latest = DictationHistoryManager.shared.getEntries().first else {
            RecordingHUD.shared.showNotice(message: "Yeniden yapıştırılacak dikte yok")
            setStatus(title: "ℹ️", menuText: "Yeniden yapıştırılacak dikte yok", revertAfter: 1.8)
            return
        }
        let trimmed = latest.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            RecordingHUD.shared.showNotice(message: "Yeniden yapıştırılacak dikte yok")
            return
        }

        let config = ConfigManager.shared.config
        let target = TargetInputManager.shared.captureTargetContext()
        let textToInject = TextPolisher.applySmartSpacing(trimmed)
        setStatus(title: "⏳", menuText: "Durum: Son dikte yapıştırılıyor...")

        _ = TextInjector.shared.inject(
            text: textToInject,
            targetContext: target,
            pasteDelayMs: config.paste_delay_ms
        ) { [weak self] outcome in
            DispatchQueue.main.async {
                self?.presentInjectionOutcome(outcome, latency: 0.0, recoveryAvailable: false)
            }
        }
    }

    @objc private func retranscribeRecoveredAudioAction() {
        guard !isDictationActive else {
            RecordingHUD.shared.showNotice(message: "Önce mevcut işlemi tamamlayın")
            return
        }
        guard let recovery = DictationRecoveryAudioStore.shared.latestRecoveryEntry() else {
            RecordingHUD.shared.showNotice(message: "Yeniden deşifre edilecek ses yok")
            setStatus(title: "ℹ️", menuText: "Yeniden deşifre edilecek ses yok", revertAfter: 1.8)
            refreshRecoveryMenu()
            return
        }

        let config = ConfigManager.shared.config
        let target = TargetInputManager.shared.captureTargetContext()
        isTranscribing = true
        RecordingHUD.shared.setTranslationMode(config.enable_translation)
        RecordingHUD.shared.showTranscribing()
        setStatus(title: "🔄", menuText: "Durum: Kurtarılan ses yeniden deşifre ediliyor...")

        Transcriber.shared.transcribe(audioData: recovery.data, config: config, targetContext: target) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isTranscribing = false
                let store = DictationRecoveryAudioStore.shared

                if !result.success {
                    let msg = result.error ?? "Yeniden deşifre başarısız"
                    let kept = recovery.id.map { store.markFailed(error: msg, recordingID: $0) } ?? store.markFailed(error: msg)
                    self.refreshRecoveryMenu()
                    RecordingHUD.shared.showError(message: msg, autoDismissDelay: 2.5)
                    self.setStatus(title: "⚠️", menuText: kept ? "\(msg) · Ses korundu" : msg, revertAfter: 3.0)
                    return
                }

                let recognizedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !recognizedText.isEmpty else {
                    RecordingHUD.shared.showNotice(message: "Konuşma algılanamadı")
                    self.setStatus(title: "ℹ️", menuText: "Konuşma algılanamadı", revertAfter: 2.0)
                    return
                }

                let polished = TextPolisher.shared.polish(text: recognizedText, config: config, targetContext: target)
                guard !polished.isEmpty else {
                    RecordingHUD.shared.showNotice(message: "Metin oluşturulamadı")
                    return
                }

                DictationHistoryManager.shared.addEntry(
                    text: polished,
                    provider: result.provider,
                    model: result.model,
                    appName: target?.appName
                )

                let textToInject = TextPolisher.applySmartSpacing(polished)
                _ = TextInjector.shared.inject(
                    text: textToInject,
                    targetContext: target,
                    pasteDelayMs: config.paste_delay_ms
                ) { [weak self] outcome in
                    DispatchQueue.main.async {
                        let recoveryAvailable: Bool
                        if outcome == .verified {
                            if let recID = recovery.id {
                                store.clear(recordingID: recID)
                            } else {
                                store.clear()
                            }
                            recoveryAvailable = false
                        } else {
                            let err = "Metin teslimi doğrulanamadı"
                            recoveryAvailable = recovery.id.map { store.markFailed(error: err, recordingID: $0) } ?? store.markFailed(error: err)
                        }
                        self?.refreshRecoveryMenu()
                        self?.presentInjectionOutcome(outcome, latency: result.latency, recoveryAvailable: recoveryAvailable)
                    }
                }
            }
        }
    }

    private var isDictationActive: Bool {
        isPreparingRecord || isTranscribing || isFinishingRecord || AudioRecorder.shared.isRecording || AudioRecorder.shared.isStoppingRecording
    }

    private func setupKeyListener() {
        let listener = KeyListener.shared

        listener.isBusy = { [weak self] in
            self?.isDictationActive ?? false
        }

        listener.onShortcutStart = { [weak self] triggeredAt, kind in
            self?.handleRecordStart(triggeredAt: triggeredAt, shortcutKind: kind)
        }

        listener.onStop = { [weak self] duration in
            self?.handleRecordStop(duration: duration)
        }

        listener.onCancel = { [weak self] in
            self?.handleCancel()
        }

        listener.onRepasteLast = { [weak self] in
            self?.repasteLastDictation()
        }

        listener.start()
    }

    private func setStatus(title: String, menuText: String, revertAfter: TimeInterval? = nil) {
        let update = { [weak self] in
            guard let self = self else { return }
            self.revertStatusTimer?.invalidate()
            self.revertStatusTimer = nil

            // Menü çubuğundaki sabit premium waveform ikonu bozulmaz.
            self.statusMenuItem?.title = menuText
            if self.isTranscribing || self.isFinishingRecord || AudioRecorder.shared.isStoppingRecording {
                self.toggleRecordMenuItem?.title = "⏳ Deşifre ediliyor..."
                self.toggleRecordMenuItem?.isEnabled = false
            } else if AudioRecorder.shared.isRecording {
                self.toggleRecordMenuItem?.title = "⏹️ Kaydı Bitir ve Deşifre Et"
                self.toggleRecordMenuItem?.isEnabled = true
            } else {
                self.toggleRecordMenuItem?.title = "🎙️ Sesle Yazmayı Başlat (Kayıt)"
                self.toggleRecordMenuItem?.isEnabled = true
            }

            if let delay = revertAfter {
                self.revertStatusTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    guard let self = self else { return }
                    self.revertStatusTimer = nil
                    self.statusMenuItem?.title = self.dictationReadinessMessage().map { "Durum: \($0)" } ?? self.readyMenuText
                    self.toggleRecordMenuItem?.title = "🎙️ Sesle Yazmayı Başlat (Kayıt)"
                    self.toggleRecordMenuItem?.isEnabled = true
                }
            }
        }

        // Kayıt başarılı olduktan sonra UI güncellemesi, ana thread'i
        // bloklayabilecek medya/CoreAudio işlerinden önce görünür hale gelir.
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.async(execute: update)
        }
    }

    /// Menü çubuğu için Apple SF Symbols uyumlu, karanlık/aydınlık temaya otomatik uyum sağlayan (isTemplate)
    /// sabit ve zarif ses dalgası (waveform) ikonu döner.
    private func getWaveformIcon() -> NSImage {
        if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Typing") {
            image.isTemplate = true
            return image
        }

        // Vektörel yedek: 5 çubuklu zarif ses dalgası ikonu
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            let barWidth: CGFloat = 2.0
            let heights: [CGFloat] = [6.0, 12.0, 15.0, 9.0, 4.5]
            let spacing: CGFloat = 1.5
            let totalW = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * spacing
            let startX = (rect.width - totalW) / 2.0

            NSColor.black.setFill()
            for (i, h) in heights.enumerated() {
                let x = startX + CGFloat(i) * (barWidth + spacing)
                let y = (rect.height - h) / 2.0
                let barRect = NSRect(x: x, y: y, width: barWidth, height: h)
                let path = NSBezierPath(roundedRect: barRect, xRadius: 1.0, yRadius: 1.0)
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Kayıt ve Deşifre Döngüsü

    /// Gecikme izlerinde ve günlüklerde gösterilen etkin model adını döndürür.
    /// Sağlayıcı kimliği zaten normalize edilmiş olarak beklenir.
    private static func effectiveModelName(for provider: String, config: AppConfig) -> String {
        switch provider {
        case "tinyasr":
            return TinyASRTranscriber.displayName(for: config.language)
        case "apple":
            return AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
                ? "SpeechAnalyzer (ANE)"
                : "SFSpeechRecognizer"
        case "gemini":
            return config.gemini_model
        case "assemblyai":
            return ConfigManager.isAssemblyAILiveModel(config.assemblyai_model)
                ? (config.assemblyai_model.isEmpty ? ConfigManager.defaultAssemblyAIModel : config.assemblyai_model)
                : AssemblyAIDictation.model
        case "seda":
            return SedaTranscriber.model
        case "qwen_asr":
            return QwenASRTranscriber.displayName(for: config.qwen_model)
        default:
            return config.groq_model
        }
    }

    private func makeLiveTranslation(
        config: AppConfig,
        target: TargetContext?,
        generation: UInt64,
        attempt: UInt64
    ) -> LiveTranslationCoordinator {
        let canUseLocalLivePreview = TranslationService.usesAppleLocalProvider(config) &&
            AppleLocalTranslationEngine.shared.isPairKnownInstalled(
                from: config.language,
                to: config.translation_target_language
            )

        let livePreviewReq: LiveTranslationCoordinator.Request? = canUseLocalLivePreview
            ? { text, completion in
                let task = TranslationService.shared.translateCancellable(
                    text: text,
                    from: config.language,
                    to: config.translation_target_language,
                    config: config,
                    timeout: 4.0,
                    lowLatency: true,
                    completion: completion
                )
                return task.map { task in { task.cancel() } }
            }
            : nil

        return LiveTranslationCoordinator(
            livePreviewDebounceInterval: 0.12,
            polish: { text in
                TextPolisher.shared.polish(text: text, config: config, targetContext: target)
            },
            request: { text, completion in
                let task = TranslationService.shared.translateCancellable(
                    text: text,
                    from: config.language,
                    to: config.translation_target_language,
                    config: config,
                    timeout: 6.0,
                    lowLatency: false,
                    completion: completion
                )
                return task.map { task in { task.cancel() } }
            },
            livePreviewRequest: livePreviewReq,
            onLivePreview: { [weak self] previewText in
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.deliveryGate.acceptsResult(generation, attempt: attempt),
                          AudioRecorder.shared.isRecording else { return }
                    self.hasLiveTranslationPreview = true
                    RecordingHUD.shared.updateInterimText("🌐 " + previewText)
                }
            }
        )
    }

    static func dictationConfig(_ config: AppConfig, shortcutKind: DictationShortcutKind) -> AppConfig {
        var snapshot = config
        snapshot.enable_translation = config.enable_translation && shortcutKind == .translation
        return snapshot
    }

    private func handleRecordStart(
        triggeredAt: TimeInterval? = nil,
        shortcutKind: DictationShortcutKind = .normal,
        expectedTargetBundleIdentifier: String? = nil
    ) {
        let handlerEnteredAt = ProcessInfo.processInfo.systemUptime
        guard !isPreparingRecord,
              !isTranscribing,
              !isFinishingRecord,
              !AudioRecorder.shared.isRecording,
              !AudioRecorder.shared.isStoppingRecording else { return }
        let config = Self.dictationConfig(ConfigManager.shared.config, shortcutKind: shortcutKind)
        activeDictationConfig = config
        liveTranslation?.cancel()
        liveTranslation = nil
        hasLiveTranslationPreview = false
        let provider = TranscriptionProviderRegistry.normalize(config.provider)
        let effectiveModel = Self.effectiveModelName(for: provider, config: config)

        let trace = RecordingStartLatencyTrace(
            provider: provider,
            model: effectiveModel,
            now: triggeredAt ?? handlerEnteredAt
        )
        trace.mark(.mainHandlerEntry, now: handlerEnteredAt)
        activeStartLatencyTrace = trace

        isPreparingRecord = true
        pendingRecordStartGeneration &+= 1
        let generation = pendingRecordStartGeneration
        deliveryGate.begin(generation)

        // Görsel tepki tüm TCC, AX ve CoreAudio işlerinden önce gelir. Devamı bir
        // sonraki main-run-loop turuna bırakılır; WindowServer hazırlık kapsülünü
        // gerçekten sunabilir ve spinner ağır başlangıç boyunca donmuş görünmez.
        RecordingHUD.shared.setTranslationMode(config.enable_translation)
        RecordingHUD.shared.showPreparing()
        trace.mark(.preparingPresented)

        if provider == "assemblyai" {
            if ConfigManager.isAssemblyAILiveModel(config.assemblyai_model) {
                Transcriber.shared.warmLiveWebSocket(provider: "assemblyai")
            } else {
                // DNS/TCP/TLS el sıkışmasını kullanıcı konuşurken tamamla; gerçek
                // transkripsiyon aynı URLSession bağlantı havuzunu yeniden kullanır.
                Transcriber.shared.warmAssemblyAIDictation()
            }
        } else if provider == "gemini" {
            if ConfigManager.isGeminiLiveModel(effectiveModel) {
                Transcriber.shared.warmLiveWebSocket(provider: "gemini")
            } else {
                Transcriber.shared.warmHTTPConnection(provider: provider)
            }
        } else if provider == "groq" {
            Transcriber.shared.warmHTTPConnection(provider: provider)
        }
        if config.enable_translation {
            TranslationService.shared.warmConnection(for: config)
        }

        DispatchQueue.main.async { [weak self] in
            self?.continueRecordStart(
                config: config,
                provider: provider,
                effectiveModel: effectiveModel,
                generation: generation,
                trace: trace,
                expectedTargetBundleIdentifier: expectedTargetBundleIdentifier
            )
        }
    }

    private func continueRecordStart(
        config: AppConfig,
        provider: String,
        effectiveModel: String,
        generation: UInt64,
        trace: RecordingStartLatencyTrace,
        expectedTargetBundleIdentifier: String?
    ) {
        guard isPreparingRecord, pendingRecordStartGeneration == generation else {
            trace.finish(reason: "cancelledBeforeStart")
            return
        }
        trace.mark(.hudRunLoopYield)

        if permissionSnapshot == nil {
            refreshPermissionSnapshot()
        }
        if let readinessMessage = dictationReadinessMessage(config: config) {
            activeDictationConfig = nil
            isPreparingRecord = false
            if readinessMessage.contains("Erişilebilirlik") {
                AccessibilityPromptController.shared.showPrompt()
            } else if permissionSnapshot?.microphoneStatus == .notDetermined {
                PermissionManager.shared.requestMicrophonePermission { [weak self] granted in
                    if granted { AudioRecorder.shared.warm() }
                    self?.refreshPermissionSnapshot()
                }
            } else if provider == "apple", permissionSnapshot?.speechStatus == .notDetermined {
                PermissionManager.shared.requestSpeechRecognitionPermission { [weak self] granted in
                    if granted {
                        Transcriber.shared.warmAppleSpeech(language: config.language)
                    }
                    self?.refreshPermissionSnapshot()
                }
            } else if provider == "qwen_asr", QwenASRTranscriber.isInstalled(model: config.qwen_model) {
                // Model henüz ANE'ye yüklenmediyse (boşta/başarısız) yüklemeyi arka planda başlat;
                // yükleniyorsa warm() zaten tekrar kuyruğa almaz.
                Transcriber.shared.warmQwenASR(config: config)
            }
            KeyListener.shared.resetState()
            showPrerequisiteNotice(readinessMessage)
            trace.finish(reason: "prerequisite")
            activeStartLatencyTrace = nil
            return
        }
        trace.mark(.preflightCompleted)

        let isApple = provider == "apple"
        let geminiModel = config.gemini_model.lowercased()
        let isGeminiLive = provider == "gemini" &&
                           (geminiModel.isEmpty || ConfigManager.isGeminiLiveModel(geminiModel)) &&
                           !config.gemini_api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isAssemblyAILive = provider == "assemblyai" &&
                               ConfigManager.isAssemblyAILiveModel(config.assemblyai_model) &&
                               !config.assemblyai_api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let audioProcessingMode = RecordingAudioProcessingMode.resolve(config: config)

        let outcome = recordingStartCoordinator.start(
            prepare: { _ in },
            captureTarget: { [self] in
                trace.mark(.targetCaptureStarted)
                let captured = TargetInputManager.shared.captureTargetContext()
                let frontmost = NSWorkspace.shared.frontmostApplication
                guard AutomationStartDecision.acceptsCapture(
                    expected: expectedTargetBundleIdentifier,
                    frontmostBundle: frontmost?.bundleIdentifier,
                    frontmostPID: frontmost?.processIdentifier,
                    capturedBundle: captured?.bundleIdentifier,
                    capturedPID: captured?.pid
                ) else {
                    activeTargetContext = nil
                    return false
                }
                if let target = captured {
                    activeTargetContext = target
                    print("[AppDelegate] 🎯 Hedef yazı alanı kilitlendi: \(target.appName) (\(target.role)) [PID: \(target.pid)]")
                } else if config.only_in_text_fields || expectedTargetBundleIdentifier != nil {
                    print("[AppDelegate] ⚠️ Odakta geçerli bir yazı alanı bulunamadı. Kural gereği kayıt başlatılmadı.")
                    activeTargetContext = nil
                    return false
                } else if let frontApp = NSWorkspace.shared.frontmostApplication {
                    let appRef = AXUIElementCreateApplication(frontApp.processIdentifier)
                    activeTargetContext = TargetContext(
                        pid: frontApp.processIdentifier,
                        bundleIdentifier: frontApp.bundleIdentifier ?? "",
                        appName: frontApp.localizedName ?? "",
                        runningApp: frontApp,
                        element: appRef,
                        window: nil,
                        role: "AXFallbackApp"
                    )
                } else {
                    activeTargetContext = nil
                }
                trace.mark(.targetCaptured)
                return true
            },
            startRecorder: { [self] in
                // Her dikte oturumu kapıyı sıfırlar: yeni oturumun ilk anları
                // ortam gürültüsünü yeniden kalibre eder.
                AudioRecorder.shared.resetSpeechGate(config: config)
                guard let attempt = deliveryGate.currentAttempt(generation) else { return false }
                if config.enable_translation {
                    liveTranslation = makeLiveTranslation(
                        config: config,
                        target: activeTargetContext,
                        generation: generation,
                        attempt: attempt
                    )
                }
                let firstAudio: () -> Void = { trace.mark(.firstAudioCallback) }
                let providerAudio: () -> Void = { trace.mark(.firstProviderAudio) }
                let onInterim: (String) -> Void = { [weak self] interimText in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.deliveryGate.acceptsResult(generation, attempt: attempt) else { return }
                        trace.mark(.firstInterim)
                        trace.finish(reason: "firstInterim")
                        if AudioRecorder.shared.isRecording {
                            self.liveTranslation?.observe(interimText)
                        }
                        if !config.enable_translation || !self.hasLiveTranslationPreview {
                            RecordingHUD.shared.updateInterimText(interimText)
                        }
                    }
                }
                let onCompletion: (TranscriptionResult) -> Void = { [weak self] result in
                    trace.finish(reason: "completion")
                    self?.handleTranscriptionResult(result: result, config: config, generation: generation, attempt: attempt)
                }
                let started: Bool
                if isApple {
                    let appleModeLabel = AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
                        ? "Apple ANE SpeechAnalyzer (Çevrimdışı Canlı Akış)"
                        : "Apple Speech (Yerel Canlı Akış)"
                    print("[AppDelegate] Sağlayıcı: \(appleModeLabel) başlatılıyor...")
                    let session = Transcriber.shared.startLiveAppleSpeechSession(
                        config: config,
                        authorizationAlreadyValidated: true,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else if provider == "seda" {
                    let session = Transcriber.shared.startLiveSedaSession(
                        config: config,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else if isGeminiLive {
                    print("[AppDelegate] Sağlayıcı: Google Gemini Live (\(config.gemini_model)) canlı akış oturumu başlatılıyor...")
                    let session = Transcriber.shared.startLiveGeminiSession(
                        config: config,
                        targetContext: activeTargetContext,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else if isAssemblyAILive {
                    let activeModel = config.assemblyai_model.isEmpty ? ConfigManager.defaultAssemblyAIModel : config.assemblyai_model
                    print("[AppDelegate] Sağlayıcı: AssemblyAI Realtime (\(activeModel)) canlı akış oturumu başlatılıyor...")
                    let session = Transcriber.shared.startLiveAssemblyAISession(
                        config: config,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else if provider == "tinyasr" {
                    Transcriber.shared.warmTinyASR(language: config.language)
                    print("[AppDelegate] Sağlayıcı: TinyASR (\(TinyASRTranscriber.displayName(for: config.language)) · Canlı Akış) başlatılıyor...")
                    let session = Transcriber.shared.startLiveTinyASRSession(
                        config: config,
                        targetContext: activeTargetContext,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else if provider == "qwen_asr" {
                    Transcriber.shared.warmQwenASR(config: config)
                    print("[AppDelegate] Sağlayıcı: Qwen3-ASR 1.7B (ANE · Canlı Akış) başlatılıyor...")
                    let session = Transcriber.shared.startLiveQwenASRSession(
                        config: config,
                        onInterim: onInterim,
                        completion: onCompletion
                    )
                    currentLiveSession = session
                    trace.mark(.speechSessionStarted)
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onAudioChunk: Self.liveAudioForwarder(for: session, onAudio: providerAudio),
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                } else {
                    print("[AppDelegate] Sağlayıcı: \(config.provider) (\(effectiveModel)) ses kaydı başlatılıyor...")
                    currentLiveSession = nil
                    trace.mark(.recorderStartEntered)
                    started = AudioRecorder.shared.start(
                        onFirstAudioBuffer: firstAudio,
                        processingMode: audioProcessingMode
                    )
                }
                if started {
                    trace.mark(.recorderStarted)
                }
                return started
            }
        )

        isPreparingRecord = false
        switch outcome {
        case .ignored:
            activeDictationConfig = nil
            KeyListener.shared.resetState()
            RecordingHUD.shared.showNotice(message: "Kayıt başlatılamadı · Tekrar deneyin")
            recordingStartCoordinator.finish()
            trace.finish(reason: "ignored")
            activeStartLatencyTrace = nil
            return
        case .targetRejected:
            activeDictationConfig = nil
            KeyListener.shared.resetState()
            SoundManager.shared.playCancel()
            HapticManager.shared.playCancel()
            RecordingHUD.shared.showNotice(message: "Yazı alanı seçili değil")
            setStatus(title: "ℹ️", menuText: "Yazı alanı seçili değil", revertAfter: 2.0)
            trace.finish(reason: "targetRejected")
            activeStartLatencyTrace = nil
            return
        case .recorderFailed:
            KeyListener.shared.resetState()
            liveTranslation?.cancel()
            liveTranslation = nil
            activeDictationConfig = nil
            deliveryGate.finish()
            activeAccessibilityLease?.end()
            activeAccessibilityLease = nil
            currentLiveSession?.cancel()
            currentLiveSession = nil
            lastRecordedAudioData = nil
            SystemAudioManager.shared.restoreAfterDictation()
            BackgroundAudioController.shared.handleDictationEnded(config: config)
            SoundManager.shared.playCancel()
            HapticManager.shared.playCancel()
            setStatus(title: "⚠️ Hata", menuText: "Durum: Mikrofon Başlatılamadı!", revertAfter: 2.0)
            RecordingHUD.shared.showError(message: "Mikrofon Başlatılamadı")
            trace.finish(reason: "recorderFailed")
            activeStartLatencyTrace = nil
            return
        case .started:
            break
        }

        // Recorder başarıyla açıldıktan sonra kullanıcıya geri bildirim ver;
        // aşağıdaki medya/CoreAudio işlemleri ana thread'i bekletmemelidir.
        setStatus(title: "🔴 Dinliyor...", menuText: config.enable_translation
                  ? "Durum: Dinleniyor · Çeviri"
                  : "Durum: Dinleniyor · Dikte")
        RecordingHUD.shared.showRecording()

        SoundManager.shared.playStart()
        HapticManager.shared.playStart()
        BackgroundAudioController.shared.handleDictationStarted(config: config)
        if config.mute_system_audio && config.background_audio_mode.lowercased() != "ducking" {
            SystemAudioManager.shared.muteForDictation(delay: 0.15)
        }

        if let target = activeTargetContext {
            activeAccessibilityLease = ChromiumAccessibilityController.shared.beginObservation(
                processIdentifier: target.pid,
                bundleIdentifier: target.bundleIdentifier,
                bundleURL: target.runningApp?.bundleURL
            )
        }
    }

    private func cancelPendingRecordStart(reason: String) {
        guard isPreparingRecord else { return }
        liveTranslation?.cancel()
        liveTranslation = nil
        activeDictationConfig = nil
        pendingRecordStartGeneration &+= 1
        deliveryGate.finish()
        isPreparingRecord = false
        recordingStartCoordinator.finish()
        activeStartLatencyTrace?.finish(reason: reason)
        activeStartLatencyTrace = nil
        activeTargetContext = nil
        KeyListener.shared.resetState()
        RecordingHUD.shared.showNotice(message: "Kayıt başlamadan bırakıldı", autoDismissDelay: 1.1)
        setStatus(title: "ℹ️", menuText: "Kayıt başlamadan bırakıldı", revertAfter: 1.1)
    }

    private func handleRecordStop(duration: Double) {
        let releasedAt = ProcessInfo.processInfo.systemUptime
        let config = activeDictationConfig ?? ConfigManager.shared.config

        if isPreparingRecord {
            cancelPendingRecordStart(reason: "releasedBeforeStart")
            return
        }

        guard AudioRecorder.shared.isRecording, !isFinishingRecord, !isTranscribing else { return }

        recordingStartCoordinator.finish()
        activeStartLatencyTrace?.finish(reason: "stop")
        activeStartLatencyTrace = nil

        let generation = pendingRecordStartGeneration

        // Çok kısa basma - kazara dokunma. Stop/finalizasyon da arka planda
        // tamamlanır; yeni bir kayıt recorder rezervasyonu kalkana kadar başlamaz.
        guard duration >= config.min_record_duration else {
            isFinishingRecord = true
            setStatus(title: "⏳ Kayıt kapatılıyor...", menuText: "Durum: Kayıt kapatılıyor...")
            liveTranslation?.cancel()
            liveTranslation = nil
            activeDictationConfig = nil
            deliveryGate.finish()
            activeAccessibilityLease?.end()
            activeAccessibilityLease = nil
            activeTargetContext = nil
            currentLiveSession?.cancel()
            currentLiveSession = nil
            lastRecordedAudioData = nil

            AudioRecorder.shared.stopAsync { [weak self] _, _ in
                guard let self,
                      self.isFinishingRecord,
                      self.pendingRecordStartGeneration == generation else { return }
                self.isFinishingRecord = false
                SystemAudioManager.shared.restoreAfterDictation()
                BackgroundAudioController.shared.handleDictationEnded(config: config)
                RecordingHUD.shared.showNotice(message: "Kayıt çok kısa")
                self.setStatus(title: "ℹ️", menuText: "Kayıt çok kısa — tekrar deneyin", revertAfter: 1.5)
            }
            return
        }

        // Kullanıcı arayüzünde anında ve akıcı geri bildirim: HUD ve menü durumunu deşifre moduna al
        isFinishingRecord = true
        activeStopLatencyTrace?.finish(reason: "superseded")
        let stopTrace = RecordingStopLatencyTrace(provider: config.provider, now: releasedAt)
        activeStopLatencyTrace = stopTrace
        setStatus(title: "⏳ Yazıyor...", menuText: "Durum: Deşifre Ediliyor...")
        RecordingHUD.shared.showTranscribing()

        postRollWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.isFinishingRecord,
                  self.pendingRecordStartGeneration == generation else { return }
            stopTrace.mark(.postRollFinished)

            // Mikrofon kaydını ve kalan PCM finalizasyonunu ana thread dışında tamamla.
            AudioRecorder.shared.stopAsync { [weak self] data, actualDuration in
                guard let self = self,
                      self.isFinishingRecord,
                      self.pendingRecordStartGeneration == generation else { return }
                stopTrace.mark(.recorderStopped)
                self.isFinishingRecord = false

                guard actualDuration >= config.min_record_duration,
                      let audioData = data,
                      Self.shouldSubmitRecording(audioData) else {
                    SystemAudioManager.shared.restoreAfterDictation()
                    SoundManager.shared.playStop()
                    // Tamamlanmış fakat gerçek konuşma içermeyen kayıt sağlayıcıya gönderilmez.
                    self.liveTranslation?.cancel()
                    self.liveTranslation = nil
                    self.activeDictationConfig = nil
                    self.deliveryGate.finish()
                    self.activeAccessibilityLease?.end()
                    self.activeAccessibilityLease = nil
                    self.currentLiveSession?.cancel()
                    self.currentLiveSession = nil
                    self.activeTargetContext = nil
                    self.lastRecordedAudioData = nil
                    BackgroundAudioController.shared.handleDictationEnded(config: config)
                    stopTrace.finish(reason: "noSpeech")
                    RecordingHUD.shared.showNotice(message: "Ses algılanmadı · Tekrar deneyin")
                    self.setStatus(title: "🔇", menuText: "Ses algılanmadı — tekrar deneyin", revertAfter: 1.8)
                    return
                }

                self.lastRecordedAudioData = audioData

                // Canlı akış oturumunda final geçişini (beam=4 / sunucu bitişi) ses efekti,
                // sistem sesi geri yükleme ve kurtarma disk kaydından ÖNCE başlat:
                // böylece deşifre P-çekirdeklerde paralel koşarken ses/disk işleri örtüşür.
                if let liveSession = self.currentLiveSession {
                    self.isTranscribing = true
                    stopTrace.mark(.providerRequestSent)
                    liveSession.finishAudio()
                    SystemAudioManager.shared.restoreAfterDictation()
                    SoundManager.shared.playStop()
                    self.activeRecoveryID = DictationRecoveryAudioStore.shared.saveRecordingAsync(wavData: audioData)
                    return
                }

                SystemAudioManager.shared.restoreAfterDictation()
                SoundManager.shared.playStop()
                // Ağ bitişini disk yazmasının önüne al; kurtarma kaydı arka plan
                // seri kuyruğunda paralel yazılır (sıfır ana-thread disk beklemesi).
                self.activeRecoveryID = DictationRecoveryAudioStore.shared.saveRecordingAsync(wavData: audioData)

                guard let attempt = self.deliveryGate.currentAttempt(generation) else { return }
                self.isTranscribing = true
                stopTrace.mark(.providerRequestSent)
                Transcriber.shared.transcribe(
                    audioData: audioData,
                    config: config,
                    targetContext: self.activeTargetContext
                ) { [weak self] result in
                    self?.handleTranscriptionResult(result: result, config: config, generation: generation, attempt: attempt)
                }
            }
        }

        // Akustik ve Nöromüsküler Uyarlanabilir Kuyruk Penceresi (Adaptive Post-Roll):
        // Kullanıcı konuşmayı bitirdiği anda tuşu bıraksa dahi son heceler kesilmez;
        // ses aktivitesi sürdükçe maxTail sınırına kadar bekler, sessizlik oturunca hemen kapanır.
        self.scheduleAdaptivePostRoll(workItem: workItem)
    }

    private func scheduleAdaptivePostRoll(workItem: DispatchWorkItem) {
        postRollGeneration &+= 1
        let token = postRollGeneration
        let initialSpeaking = AudioRecorder.shared.isActivelySpeakingForPostRoll()
        // Canlı akış oturumunda kullanıcı konuşmayı zaten bitirip tuşu bıraktıysa
        // (initialSpeaking == false) DPDFNet'in 50 ms öngörü kuyruğu da stop() içinde
        // boşaltıldığından 50 ms kuyruk yeterlidir (~90 ms daha hızlı teslim).
        // Kullanıcı kelime ortasında bıraktıysa (initialSpeaking == true) 110–320 ms
        // aralığında konuşma dinene kadar son heceyi korur.
        var policy: ReleaseTailPolicy
        if currentLiveSession != nil {
            policy = initialSpeaking
                ? ReleaseTailPolicy(baseTail: 0.11, maxTail: 0.32, quietSettle: 0.07, pollInterval: 0.02)
                : ReleaseTailPolicy(baseTail: 0.05, maxTail: 0.30, quietSettle: 0.07, pollInterval: 0.02)
        } else {
            policy = ReleaseTailPolicy()
        }
        let startedAt = ProcessInfo.processInfo.systemUptime

        func scheduleStep(after delay: TimeInterval) {
            let step = DispatchWorkItem { [weak self] in
                guard let self,
                      self.postRollGeneration == token,
                      let activeItem = self.postRollWorkItem,
                      !activeItem.isCancelled else {
                    return
                }
                let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let isSpeaking = AudioRecorder.shared.isActivelySpeakingForPostRoll()
                switch policy.decision(elapsed: elapsed, isSpeaking: isSpeaking) {
                case .wait(let nextDelay):
                    scheduleStep(after: nextDelay)
                case .finish:
                    self.postRollWorkItem = nil
                    workItem.perform()
                }
            }
            self.postRollWorkItem = step
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: step)
        }

        switch policy.decision(elapsed: 0, isSpeaking: initialSpeaking) {
        case .wait(let delay):
            scheduleStep(after: delay)
        case .finish:
            self.postRollWorkItem = workItem
            DispatchQueue.main.async(execute: workItem)
        }
    }

    private func handleTranscriptionResult(result: TranscriptionResult, config: AppConfig, generation: UInt64, attempt: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.deliveryGate.acceptsResult(generation, attempt: attempt) else { return }
            let recoveryID = self.activeRecoveryID

            // Canlı sağlayıcı, post-roll penceresinde bile sonucu mikrofon
            // kapanmadan bildirebilir. Hedefe erken metin yapıştırmamak için
            // mikrofon tamamen durana kadar her canlı sonucu fallback'e bırak.
            if AudioRecorder.shared.isRecording {
                let reason = result.error ?? "erken tamamlanma"
                print("[AppDelegate] ⚠️ Canlı deşifre mikrofon kapanmadan sonlandı (\(reason)); kayıt bitince hızlı REST WAV fallback kullanılacak.")
                self.liveTranslation?.invalidateInterims()
                _ = self.deliveryGate.advanceAttempt(generation, after: attempt)
                self.currentLiveSession = nil
                return
            }

            let stopTrace = self.activeStopLatencyTrace
            stopTrace?.markResult(provider: result.provider, model: result.model, providerLatency: result.latency)

            if result.success {
                guard self.deliveryGate.beginDelivery(generation) else { return }
                self.isTranscribing = true
                self.currentLiveSession = nil
                self.lastRecordedAudioData = nil

                print("[Deşifre Başarılı] [\(result.provider.uppercased()) - \(result.model)] uzunluk=\(result.text.utf16.count), süre=\(String(format: "%.2f", result.latency))s")

                let recognizedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !recognizedText.isEmpty {
                    let target = self.activeTargetContext
                    self.activeTargetContext = nil

                    let polishedText = TextPolisher.shared.polish(text: recognizedText, config: config, targetContext: target)
                    stopTrace?.mark(.polished)
                    guard !polishedText.isEmpty else {
                        stopTrace?.finish(reason: "emptyText")
                        self.finishDictationDelivery()
                        let recoveryAvailable = DictationRecoveryAudioStore.shared.markFailed(error: "Metin oluşturulamadı", recordingID: recoveryID)
                        self.refreshRecoveryMenu()
                        BackgroundAudioController.shared.handleDictationEnded(config: config)
                        let message = recoveryAvailable ? "Metin oluşturulamadı · Ses korundu" : "Metin oluşturulamadı · Ses kurtarılamadı"
                        RecordingHUD.shared.showNotice(message: message)
                        self.setStatus(title: "ℹ️", menuText: message, revertAfter: 2.2)
                        return
                    }

                    let injectFinalText: (String) -> Void = { [weak self] text in
                        guard let self = self, self.deliveryGate.beginInjection(generation) else { return }

                        DictationHistoryManager.shared.addEntry(
                            text: text,
                            provider: result.provider,
                            model: result.model,
                            appName: target?.appName
                        )

                        // Akıllı Boşluk (Smart Spacing): Ardışık diktelerde kelimelerin birbirine yapışmasını önler
                        let textToInject = TextPolisher.applySmartSpacing(text)

                        let delivery = PendingDictationDelivery(
                            generation: generation, recoveryID: recoveryID,
                            accessibilityLease: self.activeAccessibilityLease
                        )
                        self.activeAccessibilityLease = nil
                        self.activeDelivery = delivery
                        self.pendingDeliveries[generation] = delivery
                        let injectionStarted = TextInjector.shared.inject(
                            text: textToInject,
                            targetContext: target,
                            pasteDelayMs: config.paste_delay_ms,
                            cancellation: delivery.cancellation,
                            observer: .init(onAttempted: { [weak self] in
                                guard let self, self.activeDelivery === delivery,
                                      delivery.recordAttempt(gate: &self.deliveryGate) else { return }
                                // The request is sent, not necessarily verified. Keep its
                                // lease and recovery file until the background result arrives.
                                stopTrace?.mark(.injectionAttempted)
                                self.finishDictationDelivery()
                                RecordingHUD.shared.dismiss(animated: true)
                                self.setStatus(title: "⏳", menuText: "Durum: Aktarım kontrol ediliyor...")
                            })
                        ) { [weak self] outcome in
                            guard let self else { return }
                            let showFeedback = delivery.shouldPresent(
                                currentGeneration: self.pendingRecordStartGeneration, gate: self.deliveryGate
                            )
                            stopTrace?.mark(.injectionCompleted)
                            stopTrace?.finish(reason: "\(outcome)")
                            guard delivery.complete() else { return }
                            self.pendingDeliveries.removeValue(forKey: generation)
                            if self.activeDelivery === delivery {
                                self.finishDictationDelivery()
                            }
                            let store = DictationRecoveryAudioStore.shared
                            let recoveryAvailable: Bool
                            if outcome == .verified {
                                store.clear(recordingID: delivery.recoveryID)
                                recoveryAvailable = false
                            } else {
                                recoveryAvailable = store.markFailed(error: "Metin teslimi doğrulanamadı", recordingID: delivery.recoveryID)
                            }
                            self.refreshRecoveryMenu()
                            if showFeedback {
                                self.presentInjectionOutcome(outcome, latency: result.latency, recoveryAvailable: recoveryAvailable)
                            }
                        }
                        BackgroundAudioController.shared.handleDictationEnded(config: config)

                        if !injectionStarted {
                            delivery.complete()
                            self.pendingDeliveries.removeValue(forKey: generation)
                            self.finishDictationDelivery()
                            stopTrace?.finish(reason: "injectionNotStarted")
                            let recoveryAvailable = DictationRecoveryAudioStore.shared.markFailed(error: "Metin hedef alana yapıştırılamadı", recordingID: recoveryID)
                            self.refreshRecoveryMenu()
                            SoundManager.shared.playCancel()
                            HapticManager.shared.playCancel()
                            let message = recoveryAvailable ? "Yapıştırılamadı · Ses korundu" : "Yapıştırılamadı · Ses kurtarılamadı"
                            RecordingHUD.shared.showError(message: message, autoDismissDelay: 2.4)
                            self.setStatus(title: "⚠️", menuText: message, revertAfter: 2.4)
                        }
                    }

                    if config.enable_translation {
                        let pendingTranslationSpinner = DispatchWorkItem { [weak self] in
                            guard let self, self.deliveryGate.isDelivering(generation) else { return }
                            RecordingHUD.shared.showTranscribing()
                            self.setStatus(title: "🌐", menuText: "Çevriliyor...", revertAfter: 4.0)
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: pendingTranslationSpinner)

                        let translation = self.liveTranslation ?? self.makeLiveTranslation(
                            config: config,
                            target: target,
                            generation: generation,
                            attempt: attempt
                        )
                        self.liveTranslation = translation
                        translation.finish(text: polishedText) { [weak self] translationResult in
                            DispatchQueue.main.async {
                                pendingTranslationSpinner.cancel()
                                guard let self = self, self.deliveryGate.isDelivering(generation) else { return }
                                if translationResult.wasFallback {
                                    if let err = translationResult.errorMessage, !err.isEmpty {
                                        print("[Translation] ⚠️ Çeviri yapılamadı (\(err)), orijinal metin iletiliyor.")
                                    }
                                    RecordingHUD.shared.showNotice(message: "Çeviri yapılamadı · Orijinal metin kullanılacak", autoDismissDelay: 2.0)
                                    self.setStatus(title: "ℹ️", menuText: "Çeviri yapılamadı — Orijinal metin kullanılacak", revertAfter: 2.2)
                                    injectFinalText(polishedText)
                                } else {
                                    injectFinalText(translationResult.text)
                                }
                            }
                        }
                    } else {
                        injectFinalText(polishedText)
                    }
                } else {
                    self.finishDictationDelivery()
                    self.activeTargetContext = nil
                    DictationRecoveryAudioStore.shared.clear(recordingID: recoveryID)
                    self.refreshRecoveryMenu()
                    BackgroundAudioController.shared.handleDictationEnded(config: config)
                    stopTrace?.finish(reason: "noSpeech")
                    RecordingHUD.shared.showNotice(message: "Ses algılanmadı · Tekrar deneyin")
                    self.setStatus(title: "🔇", menuText: "Ses algılanmadı — tekrar deneyin", revertAfter: 1.8)
                }
            } else {
                let err = result.error ?? ""
                if Transcriber.isNoSpeechMessage(err) {
                    self.finishDictationDelivery()
                    self.currentLiveSession = nil
                    self.activeTargetContext = nil
                    self.lastRecordedAudioData = nil
                    DictationRecoveryAudioStore.shared.clear(recordingID: recoveryID)
                    self.refreshRecoveryMenu()
                    BackgroundAudioController.shared.handleDictationEnded(config: config)
                    stopTrace?.finish(reason: "noSpeech")
                    RecordingHUD.shared.showNotice(message: "Ses algılanmadı · Tekrar deneyin")
                    self.setStatus(title: "🔇", menuText: "Ses algılanmadı — tekrar deneyin", revertAfter: 1.8)
                    return
                }

                let normalizedError = err.lowercased()
                let isQuota = normalizedError.contains("quota") || normalizedError.contains("exceeded") || normalizedError.contains("429")
                let fallbackProvider = TranscriptionProviderRegistry.normalize(config.provider)
                if !isQuota, let fallbackAudio = self.lastRecordedAudioData,
                   ["apple", "seda", "gemini"].contains(fallbackProvider),
                   let fallbackAttempt = self.deliveryGate.advanceAttempt(generation, after: attempt) {
                    self.liveTranslation?.invalidateInterims()
                    self.lastRecordedAudioData = nil
                    self.currentLiveSession = nil
                    if fallbackProvider == "apple" {
                        print("[AppleSpeech] Canlı akış tamamlanamadı, yerel dosya motoru ile kurtarılıyor...")
                        self.setStatus(title: "⏳ Tamamlanıyor...", menuText: "Durum: Kaydedilen ses yeniden çözümleniyor...")
                        Transcriber.shared.transcribeAppleSpeech(audioData: fallbackAudio, config: config) { [weak self] appleResult in
                            self?.handleTranscriptionResult(result: appleResult, config: config, generation: generation, attempt: fallbackAttempt)
                        }
                        return
                    } else if fallbackProvider == "seda" {
                        self.setStatus(title: "⏳ Tamamlanıyor...", menuText: "Durum: Yerel ses kaydı yeniden çözümleniyor...")
                        Transcriber.shared.transcribe(audioData: fallbackAudio, config: config) { [weak self] localResult in
                            self?.handleTranscriptionResult(result: localResult, config: config, generation: generation, attempt: fallbackAttempt)
                        }
                        return
                    } else if fallbackProvider == "gemini" {
                        print("[GeminiLive] WebSocket bağlantısı kesildi, REST API ile kurtarılıyor...")
                        self.setStatus(title: "⏳ Yeniden deneniyor...", menuText: "Durum: REST ile deneniyor...")
                        Transcriber.shared.transcribeGemini(
                            audioData: fallbackAudio,
                            config: config,
                            targetContext: self.activeTargetContext
                        ) { [weak self] restResult in
                            self?.handleTranscriptionResult(result: restResult, config: config, generation: generation, attempt: fallbackAttempt)
                        }
                        return
                    }
                }

                self.finishDictationDelivery()
                self.currentLiveSession = nil
                self.activeTargetContext = nil
                self.lastRecordedAudioData = nil
                let rawError = result.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let errMsg = rawError.isEmpty ? "Bilinmeyen hata" : rawError
                let recoveryAvailable = DictationRecoveryAudioStore.shared.markFailed(error: errMsg, recordingID: recoveryID)
                self.refreshRecoveryMenu()
                BackgroundAudioController.shared.handleDictationEnded(config: config)
                SoundManager.shared.playCancel()
                HapticManager.shared.playCancel()
                let compactError = errMsg.replacingOccurrences(of: "\n", with: " ")
                let visibleError = compactError.count > 96
                    ? String(compactError.prefix(93)) + "..."
                    : compactError
                let failureMessage = recoveryAvailable ? "Deşifre başarısız · Ses korundu" : "Deşifre başarısız · Ses kurtarılamadı"
                RecordingHUD.shared.showError(message: failureMessage, autoDismissDelay: 3.0)
                self.setStatus(title: "⚠️ Hata", menuText: "Hata: \(visibleError)", revertAfter: 3.0)
            }
        }
    }

    private func finishDictationDelivery() {
        isTranscribing = false
        liveTranslation?.cancel()
        liveTranslation = nil
        activeDictationConfig = nil
        activeRecoveryID = nil
        activeDelivery = nil
        deliveryGate.finish()
        activeAccessibilityLease?.end()
        activeAccessibilityLease = nil
    }

    /// Aktarımın gerçek sonucunu ve ses kurtarma durumunu kullanıcıya gösterir.
    private func presentInjectionOutcome(_ outcome: TextInjector.InjectionOutcome, latency: Double, recoveryAvailable: Bool) {
        switch outcome {
        case .verified:
            // Başarı sesi çalınmaz: tuş bırakılınca "mikrofon kapandı" sesi zaten
            // çalıyor; hızlanan akışta ikisi art arda "çift ses" gibi duyuluyordu.
            HapticManager.shared.playSuccess()
            // Compact/Minimal modunda tamamlanma dalgası göster; Pill/Notch doğrudan kapanır.
            if HUDPlacement.resolve(ConfigManager.shared.config.hud_style) == .compact {
                RecordingHUD.shared.showSuccess(text: "Yapıştırıldı", autoDismissDelay: 0.32)
            } else {
                RecordingHUD.shared.dismiss(animated: true)
            }
            setStatus(title: "✅", menuText: "Durum: Yapıştırıldı (\(String(format: "%.2f", latency))s)", revertAfter: 1.5)
        case .unverifiable, .unverifiableClipboardChanged:
            Self.presentUnverifiedDelivery(
                clipboardChanged: outcome == .unverifiableClipboardChanged,
                recoveryAvailable: recoveryAvailable,
                dismissHUD: { RecordingHUD.shared.dismiss(animated: true) },
                showStatus: { self.setStatus(title: "ℹ️", menuText: $0, revertAfter: 10) }
            )
        case let .targetChanged(reason):
            SoundManager.shared.playCancel()
            HapticManager.shared.playCancel()
            let message = "\(reason) · Metin panoda (⌘V)"
            RecordingHUD.shared.showNotice(message: message, autoDismissDelay: 2.6)
            setStatus(title: "📋", menuText: message, revertAfter: 2.6)
        case .notInserted:
            SoundManager.shared.playCancel()
            HapticManager.shared.playCancel()
            let message = recoveryAvailable ? "Alan güncellenmedi · Ses korundu" : "Alan güncellenmedi · Hedefi kontrol edin"
            RecordingHUD.shared.showError(message: message, autoDismissDelay: 2.6)
            setStatus(title: "📋", menuText: message, revertAfter: 2.6)
        case let .failed(reason):
            SoundManager.shared.playCancel()
            RecordingHUD.shared.showError(message: reason, autoDismissDelay: 3)
            setStatus(title: "⚠️", menuText: reason, revertAfter: 3)
        case .cancelled:
            RecordingHUD.shared.dismiss(animated: true)
            setStatus(title: "ℹ️", menuText: "Aktarım iptal edildi", revertAfter: 1.5)
        }
    }

    /// Belirsiz sonuç başarısızlık değildir; kurtarma durumu menüde kalır.
    static func presentUnverifiedDelivery(
        clipboardChanged: Bool, recoveryAvailable: Bool,
        dismissHUD: () -> Void, showStatus: (String) -> Void
    ) {
        let detail = recoveryAvailable ? "Ses korundu" : "Hedefi kontrol edin"
        let clipboard = clipboardChanged ? " · Pano değişti" : ""
        dismissHUD()
        showStatus("Aktarım doğrulanamadı\(clipboard) · \(detail)")
    }

    private func handleCancel() {
        liveTranslation?.cancel()
        liveTranslation = nil
        activeDictationConfig = nil
        activeRecoveryID = nil
        activeDelivery?.cancel()
        activeDelivery = nil
        deliveryGate.finish()
        recordingStartCoordinator.finish()
        activeStartLatencyTrace?.finish(reason: "cancelled")
        activeStartLatencyTrace = nil
        if isPreparingRecord {
            cancelPendingRecordStart(reason: "cancelledPreparing")
            return
        }

        activeAccessibilityLease?.end()
        activeAccessibilityLease = nil
        activeTargetContext = nil
        postRollWorkItem?.cancel()
        postRollWorkItem = nil
        isFinishingRecord = false
        // Recorder cancel önce tamamlanır; böylece tap'ten üretilmiş ve sıraya
        // alınmış son PCM blokları, canlı oturum kapatılmadan önce güvenle
        // tüketilir (cancel akışında teslim edilmez ama yarışamaz).
        AudioRecorder.shared.cancelAsync {
            SystemAudioManager.shared.restoreAfterDictation()
            BackgroundAudioController.shared.handleDictationEnded(config: ConfigManager.shared.config)
        }
        currentLiveSession?.cancel()
        currentLiveSession = nil
        lastRecordedAudioData = nil
        Transcriber.shared.cancel()
        isTranscribing = false
        SoundManager.shared.playCancel()
        HapticManager.shared.playCancel()
        RecordingHUD.shared.dismiss(animated: true)
        setStatus(title: "❌", menuText: "Durum: İptal Edildi", revertAfter: 1.5)
    }

    // MARK: - Menü Eylemleri

    @objc private func openSettings() {
        SettingsWindowController.shared.showWindow(nil)
    }

    @objc private func selectTinyASRProvider() {
        Transcriber.shared.stopQwenASRWorker()
        ConfigManager.shared.update { $0.provider = "tinyasr" }
        Transcriber.shared.warmTinyASR(language: ConfigManager.shared.config.language)
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectAppleProvider() {
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "apple" }
        refreshPermissionSnapshot()
        if permissionSnapshot?.speechStatus == .authorized {
            Transcriber.shared.warmAppleSpeech(language: ConfigManager.shared.config.language)
        }
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectQwenASRProvider() {
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "qwen_asr" }
        Transcriber.shared.warmQwenASR(config: ConfigManager.shared.config)
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectGroqProvider() {
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "groq" }
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectGeminiProvider() {
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "gemini" }
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectAssemblyAIProvider() {
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "assemblyai" }
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectSedaProvider() {
        guard SedaTranscriber.isInstalled() else {
            refreshMenuStates()
            return
        }
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        ConfigManager.shared.update { $0.provider = "seda"; $0.language = "tr" }
        refreshPermissionSnapshot()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func selectHoldMode() {
        ConfigManager.shared.update { $0.trigger_mode = "hold" }
        refreshMenuStates()
    }

    @objc private func selectSmartMode() {
        ConfigManager.shared.update { $0.trigger_mode = "smart" }
        refreshMenuStates()
    }

    @objc private func selectToggleMode() {
        ConfigManager.shared.update { $0.trigger_mode = "toggle" }
        refreshMenuStates()
    }

    @objc private func toggleSoundEffects() {
        let current = ConfigManager.shared.config.play_sounds
        ConfigManager.shared.update { $0.play_sounds = !current }
        refreshMenuStates()
    }

    @objc private func toggleRestoreClipboard() {
        let current = ConfigManager.shared.config.restore_clipboard
        ConfigManager.shared.update { $0.restore_clipboard = !current }
        refreshMenuStates()
    }

    @objc private func togglePauseMediaPlayback() {
        let current = ConfigManager.shared.config.pause_media_playback
        ConfigManager.shared.update { $0.pause_media_playback = !current }
        refreshMenuStates()
    }

    @objc private func toggleMuteSystemAudio() {
        let current = ConfigManager.shared.config.mute_system_audio
        ConfigManager.shared.update { $0.mute_system_audio = !current }
        refreshMenuStates()
    }

    @objc private func toggleLaunchAtLogin() {
        let currentlyEnabled = LaunchAtLoginManager.shared.isEnabled
        LaunchAtLoginManager.shared.setEnabled(!currentlyEnabled)
        refreshMenuStates()
    }

    @objc private func toggleHapticFeedback() {
        let current = ConfigManager.shared.config.haptic_feedback
        ConfigManager.shared.update { $0.haptic_feedback = !current }
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
        if !current {
            HapticManager.shared.playSuccess()
        }
    }

    @objc private func toggleFillerWords() {
        let current = ConfigManager.shared.config.remove_filler_words
        ConfigManager.shared.update { $0.remove_filler_words = !current }
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func toggleSaveHistory() {
        let current = ConfigManager.shared.config.save_history
        ConfigManager.shared.update { $0.save_history = !current }
        refreshHistoryMenu()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func toggleDirectTyping() {
        let current = ConfigManager.shared.config.type_text_directly
        ConfigManager.shared.update { $0.type_text_directly = !current }
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func toggleOnlyInTextFields() {
        let current = ConfigManager.shared.config.only_in_text_fields
        ConfigManager.shared.update { $0.only_in_text_fields = !current }
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    private func refreshHistoryMenu() {
        guard let menu = historyMenu else { return }
        menu.removeAllItems()

        guard ConfigManager.shared.config.save_history else {
            historyParentMenuItem?.title = "Son Dikteler (Kapalı)"
            let disabledItem = NSMenuItem(title: "(Geçmiş kaydı kapalı)", action: nil, keyEquivalent: "")
            disabledItem.isEnabled = false
            menu.addItem(disabledItem)
            return
        }

        historyParentMenuItem?.title = "Son Dikteler"
        let entries = DictationHistoryManager.shared.getEntries()
        if entries.isEmpty {
            let emptyItem = NSMenuItem(title: "(Henüz dikte geçmişi yok)", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for (idx, entry) in entries.enumerated() {
                let item = NSMenuItem(title: entry.menuTitle, action: #selector(historyItemClicked(_:)), keyEquivalent: "")
                item.tag = idx
                item.target = self
                item.toolTip = "\(entry.text)\n\n(Tıklayarak panoya kopyalayın)"
                menu.addItem(item)
            }
            menu.addItem(NSMenuItem.separator())
            let exportItem = NSMenuItem(title: "Markdown Olarak Dışa Aktar", action: #selector(exportHistoryAction), keyEquivalent: "")
            exportItem.target = self
            menu.addItem(exportItem)
            let clearItem = NSMenuItem(title: "Geçmişi Temizle", action: #selector(clearHistoryAction), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }
    }

    @objc private func historyItemClicked(_ sender: NSMenuItem) {
        let entries = DictationHistoryManager.shared.getEntries()
        guard sender.tag >= 0 && sender.tag < entries.count else { return }
        let entry = entries[sender.tag]
        DictationHistoryManager.shared.copyToClipboard(entry: entry)
        setStatus(title: "📋", menuText: "Panoya kopyalandı", revertAfter: 1.5)
    }

    @objc private func exportHistoryAction() {
        do {
            let url = try DictationHistoryManager.shared.exportToFile()
            NSWorkspace.shared.activateFileViewerSelecting([url])
            setStatus(title: "📝", menuText: "Geçmiş Markdown olarak aktarıldı", revertAfter: 2.0)
        } catch {
            setStatus(title: "⚠️", menuText: "Dışa aktarma hatası: \(error.localizedDescription)", revertAfter: 2.0)
        }
    }

    @objc private func clearHistoryAction() {
        DictationHistoryManager.shared.clear()
        setStatus(title: "🗑️", menuText: "Dikte geçmişi temizlendi", revertAfter: 1.5)
    }

    @objc private func selectTriggerKeyAction(_ sender: NSMenuItem) {
        let code = sender.tag
        ConfigManager.shared.update { $0.trigger_key = code }
        KeyListener.shared.resetState()
        KeyListener.shared.updateTriggerKeyConfiguration()
        refreshMenuStates()
        SettingsWindowController.reloadValuesIfLoaded()
    }

    @objc private func openSettingsShortcutTab() {
        SettingsWindowController.shared.showWindow(nil)
        SettingsWindowController.shared.selectTab(index: 2)
    }

    @objc private func testRecordAction() {
        SettingsWindowController.shared.showWindow(nil)
    }

    private func cleanupActiveDictationForTermination() {
        deliveryGate.finish()
        TextInjector.shared.cancelPendingInjections()
        for delivery in pendingDeliveries.values {
            delivery.cancel()
            delivery.complete()
        }
        pendingDeliveries.removeAll()
        activeDelivery = nil
        activeRecoveryID = nil
        postRollWorkItem?.cancel()
        postRollWorkItem = nil
        activeAccessibilityLease?.end()
        activeAccessibilityLease = nil
        currentLiveSession?.cancel()
        currentLiveSession = nil
        Transcriber.shared.cancel()
        AudioRecorder.shared.releaseLinger()
        AudioRecorder.shared.cleanTeardown()
        SystemAudioManager.shared.restoreAfterDictation()
        BackgroundAudioController.shared.handleDictationEnded(config: ConfigManager.shared.config)
        BackgroundAudioController.shared.waitForPendingWork()
        RecordingHUD.shared.dismiss(animated: false)
        isFinishingRecord = false
        isTranscribing = false
    }

    @objc private func quitApp() {
        isExplicitQuit = true
        KeyListener.shared.stop()
        GlobeKeySuppressor.shared.restoreOriginal()
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        cleanupActiveDictationForTermination()
        NSApplication.shared.terminate(nil)
    }

    public func applicationWillTerminate(_ notification: Notification) {
        GlobeKeySuppressor.shared.restoreOriginal()
        Transcriber.shared.stopQwenASRWorker()
        Transcriber.shared.stopTinyASRWorker()
        cleanupActiveDictationForTermination()
    }

    // MARK: - Dock & Görev Çubuğu Yönetimi

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Popüler macOS yardımcı uygulamaları standardı (Rectangle, 1Password, Raycast):
        // Ayarlar penceresi kapatıldığında uygulama asla sonlandırılmaz,
        // menü çubuğunda (taskbar) ve arka plan kısayol dinleyicisinde kesintisiz çalışmaya devam eder.
        return false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Cmd+Q ve Dock > Çıkış, macOS kullanıcı beklentisine uygun olarak
        // uygulamayı gerçekten kapatır. Menü çubuğu uygulaması olduğu için
        // ayar penceresini kapatmak uygulamayı sonlandırmaz; bu callback yalnızca
        // gerçek terminate isteği geldiğinde çalışır.
        isExplicitQuit = true
        SettingsWindowController.closeIfLoaded()
        AccessibilityPromptController.shared.window?.close()
        return .terminateNow
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if let accWindow = AccessibilityPromptController.shared.window, accWindow.isVisible {
            accWindow.makeKeyAndOrderFront(nil)
        } else {
            SettingsWindowController.shared.showWindow(nil)
        }
        return true
    }

    public func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "Ayarlar...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Uygulamadan Tamamen Çık", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }

    public static func updateDockVisibility(_ show: Bool) {
        DispatchQueue.main.async {
            if show {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}


extension AppDelegate: NSMenuDelegate {
    public func menuWillOpen(_ menu: NSMenu) {
        refreshMenuStates()
    }
}
