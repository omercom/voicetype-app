import Foundation
import AppKit

private class FlippedContentView: NSView {
    override var isFlipped: Bool { return true }
}

public class SettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private static var _shared: SettingsWindowController?

    /// Ayarlar penceresi yalnızca ilk kez açıldığında oluşturulur (Lazy Mount);
    /// arka plan açılışında ~10-15 MB AppKit/CGImage belleği tasarruf edilir.
    public static var shared: SettingsWindowController {
        if let existing = _shared {
            return existing
        }
        let created = SettingsWindowController()
        created.onConfigUpdated = sharedConfigUpdatedHandler
        _shared = created
        return created
    }

    public static var isLoaded: Bool {
        _shared != nil
    }

    public static var sharedConfigUpdatedHandler: (() -> Void)? {
        didSet {
            _shared?.onConfigUpdated = sharedConfigUpdatedHandler
        }
    }

    public static func reloadValuesIfLoaded() {
        _shared?.loadValues()
    }

    public static func closeIfLoaded() {
        _shared?.window?.close()
    }

    // Header & Tab Navigation
    private var segmentedControl: NSSegmentedControl!
    private var tabView: NSTabView!
    private var toolbar: NSToolbar!

    // Tab 1: Genel & Kısayol
    private var triggerKeyPopUp: NSPopUpButton!
    private var recordKeyButton: NSButton!
    private var triggerKeyHintLabel: NSTextField!
    private var modeSegmentedControl: NSSegmentedControl!
    private var modePopUp: NSPopUpButton!
    private var modeInfoLabel: NSTextField!
    private var customVocabField: NSTextField!
    // Tab 2: Gemini Sistem İstemi & Prompt Şablonları
    private var promptSectionLabel: NSTextField!
    private var geminiPromptPresetPopUp: NSPopUpButton!
    private var geminiPromptTextView: NSTextView!
    private var geminiPromptScrollView: NSScrollView!
    private var promptNoteLabel: NSTextField!
    private var promptUnsupportedLabel: NSTextField!

    private let promptPresets: [(name: String, prompt: String)] = [
        (
            "Varsayılan (Doğal Dikte - Konuşulanı Yorumsuz Yaz)",
            "Sen profesyonel bir ses deşifre asistanısın. Kullanıcının konuşmasını dinle ve doğrudan yazıya dök. Asla selamlama, özet, onaylama ('Tabii ki', 'Anladım' gibi) veya fazladan yorum ekleme; sadece konuşulan metni temiz, doğru imla ve akıcı bir dille yaz."
        ),
        (
            "Profesyonel / E-posta (Resmi Dilbilgisi & İmla)",
            "Sen bir yönetici asistanısın. Konuşulan metni resmi, kurumsal ve net bir e-posta / iş yazışması üslubuna dönüştür. İmla ve noktalama kurallarına tam uy, gereksiz laf kalabalıklarını temizle. Sadece nihai metni yaz."
        ),
        (
            "Madde İmleri & Notlar (Tireli Liste Biçimi)",
            "Konuşmayı önemli fikirler ve yapılacak işler (action items) halinde alt alta tireli maddeler (- ...) biçiminde özetle ve listele. Başka hiçbir giriş veya kapanış cümlesi ekleme."
        ),
        (
            "Yazılımcı / Teknik (Kod, Değişken ve Terimleri Koru)",
            "Yazılım geliştiricisi için dikte yapıyorsun. Teknik terimleri, komutları, fonksiyon adlarını, camelCase veya snake_case yapıları kesinlikle bozmadan, doğru İngilizce/Türkçe teknik terminolojiyle yaz."
        ),
        (
            "İngilizceye Çevirerek Yaz (Anında Canlı Çeviri)",
            "Kullanıcının Türkçe veya farklı dilde söylediği sözleri anında akıcı, doğal ve grameri kusursuz bir İngilizce'ye çevirerek yaz. Yalnızca İngilizce çeviriyi döndür, yorum ekleme."
        ),
        (
            "Özel İstemi Kullan...",
            ""
        )
    ]
    private var languageField: NSTextField!
    private var spokenLanguagePopUp: NSPopUpButton!
    public var translationCheckbox: NSButton!
    public var targetLanguagePopUp: NSPopUpButton!
    public var translationProviderPopUp: NSPopUpButton!
    private var appleTranslationDownloadButton: NSButton!
    private var playSoundsCheckbox: NSButton!
    private var hapticFeedbackCheckbox: NSButton!
    private var removeFillerWordsCheckbox: NSButton!
    private var saveHistoryCheckbox: NSButton!
    private var muteSystemAudioCheckbox: NSButton!
    private var backgroundAudioPopUp: NSPopUpButton!
    private var micBoostCheckbox: NSButton!
    private var launchAtLoginCheckbox: NSButton!
    private var showDockIconCheckbox: NSButton!
    private var onlyInTextFieldsCheckbox: NSButton!
    private(set) var targetFocusPopUp: NSPopUpButton!

    // Tab 2: Yapay Zeka & Modeller
    private var providerSegmentedControl: NSSegmentedControl!
    private var providerPopUp: NSPopUpButton!
    private var selectableProviders = TranscriptionProviderRegistry.all
    var sedaInstallationCheck: () -> Bool = { SedaTranscriber.isInstalled() }
    private var providerNoteLabel: NSTextField!
    private var tinyASRStatusLabel: NSTextField!
    private var tinyASRPackPopUp: NSPopUpButton!
    private var tinyASRDownloadButton: NSButton!
    private var tinyASRUseLangButton: NSButton!
    private var tinyASRProgressBar: NSProgressIndicator!
    private var tinyASRProgressLabel: NSTextField!
    private var tinyASRIsDownloading = false
    private var appleStatusLabel: NSTextField!
    private var appleLocalePopUp: NSPopUpButton!
    private var appleDownloadModelButton: NSButton!
    private var appleUseLocaleButton: NSButton!
    private var appleDownloadProgressBar: NSProgressIndicator!
    private var appleDownloadProgressLabel: NSTextField!
    private var appleTechDetailLabel: NSTextField!
    private var lastAppleDiagnostics: AppleANEDiagnostics?
    private var tab2TranslationStatusLabel: NSTextField!
    private var tab2TranslationTestButton: NSButton!
    private var tab2TranslationProgressBar: NSProgressIndicator!
    private var tab2TranslationTechDetailLabel: NSTextField!
    private var tab2TranslationTestResultLabel: NSTextField!
    private var translationDownloadPollTimer: Timer?
    private var activeDownloadPair: (src: String, tgt: String)?

    private let appleQuickLocales: [(code: String, shortCode: String, name: String)] = [
        ("tr-TR", "tr", "Türkçe"),
        ("nl-NL", "nl", "Hollandaca"),
        ("en-US", "en", "İngilizce (US)"),
        ("en-GB", "en-GB", "İngilizce (UK)"),
        ("de-DE", "de", "Almanca"),
        ("fr-FR", "fr", "Fransızca"),
        ("es-ES", "es", "İspanyolca"),
        ("it-IT", "it", "İtalyanca"),
        ("ja-JP", "ja", "Japonca"),
        ("ar-SA", "ar", "Arapça")
    ]
    private var groqKeyField: NSTextField!
    private var groqModelPopUp: NSPopUpButton!
    private var groqStatusLabel: NSTextField!
    private var geminiKeyField: NSTextField!
    private var geminiModelPopUp: NSPopUpButton!
    private var geminiStatusLabel: NSTextField!
    private var assemblyAIKeyField: NSTextField!
    private var assemblyAIModelPopUp: NSPopUpButton!
    private var assemblyAIStatusLabel: NSTextField!
    private var qwenModelPopUp: NSPopUpButton!
    private var qwenStatusLabel: NSTextField!
    private var geminiModelOptions: [ModelOption] = ConfigManager.availableGeminiModels

    // Tab: Gelişmiş & Kısayollar (Advanced & Snippets)
    private var autoSubmitCheckbox: NSButton!
    private var autoSubmitKeyPopUp: NSPopUpButton!
    private var appProfilesCheckbox: NSButton!
    private var soundThemePopUp: NSPopUpButton!
    private var soundVolumeSlider: NSSlider!
    private var hudStylePopUp: NSPopUpButton!
    private var hudProcessingEffectPopUp: NSPopUpButton!
    private var hudPreviewButton: NSButton!
    private var hudNotchNoteLabel: NSTextField!
    private var soundVolumeLabel: NSTextField!
    private var testSoundButton: NSButton!
    private var voiceSnippetsTextView: NSTextView!
    private var voiceSnippetsScrollView: NSScrollView!
    private var restoreClipboardCheckbox: NSButton!
    private var repasteShortcutCheckbox: NSButton!
    private var capsLockDictationCheckbox: NSButton!
    private var mouseTriggerPopUp: NSPopUpButton!

    // Tab 3: Sistem & İzinler
    private var micStatusLabel: NSTextField!
    private var micActionButton: NSButton!
    private var speechStatusLabel: NSTextField!
    private var speechActionButton: NSButton!
    private var accStatusLabel: NSTextField!
    private var accActionButton: NSButton!
    private var accProgressIndicator: NSProgressIndicator!
    private var accGuideLabel: NSTextField!
    private var lastKnownAccStatus: Bool = false
    private var lastKnownMicStatus: Bool = false
    private var lastKnownSpeechStatus: Bool = false
    private var testStatusLabel: NSTextField!
    private var testAudioResultLabel: NSTextField!
    private var testRecordButton: NSButton!
    /// Settings test owns the active recording only while this is true, so
    /// closing the window or the delayed stop never ends a user's dictation.
    private var isTestRecordingActive = false
    private var micProcessingPopUp: NSPopUpButton!
    private var highPassFilterCheckbox: NSButton!
    private var neuralDenoiserCheckbox: NSButton!
    private var neuralDenoiserModelPopUp: NSPopUpButton!
    private var neuralVADCheckbox: NSButton!
    private var micHardwareReadoutLabel: NSTextField!
    private var optimizeMicGainButton: NSButton!

    // Footer
    private var statusMessageLabel: NSTextField!

    // Auto-Save & Debounce Timers
    private var autoSaveDebounceTimer: Timer?
    private var statusResetTimer: Timer?

    // Custom Key Capture State
    private var selectedTriggerKeyCode: Int = 54
    private var isCapturingKey: Bool = false
    private var keyCaptureMonitor: Any?

    public var onConfigUpdated: (() -> Void)?
    private var permissionPollTimer: Timer?

    private let toolbarTabIdentifiers: [NSToolbarItem.Identifier] = [
        NSToolbarItem.Identifier("general"),
        NSToolbarItem.Identifier("ai"),
        NSToolbarItem.Identifier("advanced"),
        NSToolbarItem.Identifier("permissions"),
        NSToolbarItem.Identifier("about")
    ]

    static func aboutVersionText(
        bundle: Bundle = .main,
        fallbackInfoPlistURL: URL? = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Info.plist")
    ) -> String {
        let bundledVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        var fallbackVersion: String?
        if let url = fallbackInfoPlistURL,
           let data = try? Data(contentsOf: url),
           let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let info = propertyList as? [String: Any] {
            fallbackVersion = info["CFBundleShortVersionString"] as? String
        }
        let version = bundledVersion ?? fallbackVersion ?? "Geliştirme"
        return "Sürüm \(version) • Native macOS • Apple Silicon & Intel"
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 595),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Voice Typing - Ayarlar"
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.toolbarStyle = .preference

        super.init(window: window)
        window.delegate = self

        setupToolbar(window: window)
        setupUI()
        loadValues()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // =========================================================================
    // NSToolbar Delegasyonu (macOS Preferences Toolbar Standardı)
    // =========================================================================
    private func setupToolbar(window: NSWindow) {
        toolbar = NSToolbar(identifier: "VoiceTypingPreferencesToolbar")
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconAndLabel
        toolbar.delegate = self
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = toolbarTabIdentifiers[0]
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier.rawValue {
        case "general":
            item.label = "Genel"
            item.paletteLabel = "Genel"
            item.image = NSImage(systemSymbolName: "command", accessibilityDescription: "Genel")
            item.target = self
            item.action = #selector(toolbarTabClicked(_:))
            return item
        case "ai":
            item.label = "Yapay Zeka"
            item.paletteLabel = "Yapay Zeka"
            item.image = NSImage(systemSymbolName: "brain.head.profile", accessibilityDescription: "Yapay Zeka") ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Yapay Zeka")
            item.target = self
            item.action = #selector(toolbarTabClicked(_:))
            return item
        case "advanced":
            item.label = "Gelişmiş"
            item.paletteLabel = "Gelişmiş & Kısayollar"
            item.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Gelişmiş") ?? NSImage(systemSymbolName: "gearshape.2", accessibilityDescription: "Gelişmiş")
            item.target = self
            item.action = #selector(toolbarTabClicked(_:))
            return item
        case "permissions":
            item.label = "İzinler"
            item.paletteLabel = "İzinler"
            item.image = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: "İzinler")
            item.target = self
            item.action = #selector(toolbarTabClicked(_:))
            return item
        case "about":
            item.label = "Hakkında"
            item.paletteLabel = "Hakkında"
            item.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Hakkında")
            item.target = self
            item.action = #selector(toolbarTabClicked(_:))
            return item
        default:
            return nil
        }
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarTabIdentifiers
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarTabIdentifiers
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        return toolbarTabIdentifiers
    }

    @objc private func toolbarTabClicked(_ sender: NSToolbarItem) {
        if let idx = toolbarTabIdentifiers.firstIndex(of: sender.itemIdentifier) {
            selectTab(index: idx)
        }
    }

    // =========================================================================
    // Arayüz Kurulumu (Two-Column Form Grid Layout)
    // =========================================================================
    private func setupUI() {
        guard let window = window, let contentView = window.contentView else { return }

        let mainContainer = FlippedContentView(frame: contentView.bounds)
        mainContainer.autoresizingMask = [.width, .height]
        contentView.addSubview(mainContainer)

        // Testler ve klavye kısayolları için senkronize segmented control
        segmentedControl = NSSegmentedControl(
            labels: ["Genel", "Yapay Zeka", "Gelişmiş", "İzinler", "Hakkında"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(tabSegmentChanged(_:))
        )
        segmentedControl.isHidden = true
        mainContainer.addSubview(segmentedControl)

        // =====================================================================
        // ORTA BÖLÜM: TAB VIEW (NO TABS NO BORDER)
        // =====================================================================
        tabView = NSTabView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))
        tabView.tabViewType = .noTabsNoBorder

        let tab1Item = NSTabViewItem(identifier: "tab1")
        tab1Item.view = buildTab1GeneralView()
        tabView.addTabViewItem(tab1Item)

        let tab2Item = NSTabViewItem(identifier: "tab2")
        tab2Item.view = buildTab2AIProvidersView()
        tabView.addTabViewItem(tab2Item)

        let tab3Item = NSTabViewItem(identifier: "tabAdvanced")
        tab3Item.view = buildTabAdvancedView()
        tabView.addTabViewItem(tab3Item)

        let tab4Item = NSTabViewItem(identifier: "tabPermissions")
        tab4Item.view = buildTab3PermissionsView()
        tabView.addTabViewItem(tab4Item)

        let tab5Item = NSTabViewItem(identifier: "tabAbout")
        tab5Item.view = buildTab4AboutView()
        tabView.addTabViewItem(tab5Item)

        mainContainer.addSubview(tabView)

        // =====================================================================
        // ALT BÖLÜM: FOOTER & ACTIONS
        // =====================================================================
        let bottomSeparator = NSBox(frame: NSRect(x: 24, y: 540, width: 602, height: 1))
        bottomSeparator.boxType = .separator
        mainContainer.addSubview(bottomSeparator)

        statusMessageLabel = NSTextField(labelWithString: "Değişiklikler anında kaydedilir.")
        statusMessageLabel.frame = NSRect(x: 24, y: 554, width: 480, height: 22)
        statusMessageLabel.font = NSFont.systemFont(ofSize: 11)
        statusMessageLabel.textColor = .secondaryLabelColor
        mainContainer.addSubview(statusMessageLabel)

        let closeBtn = NSButton(frame: NSRect(x: 525, y: 550, width: 100, height: 32))
        closeBtn.title = "Kapat"
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"
        closeBtn.target = self
        closeBtn.action = #selector(closeClicked)
        mainContainer.addSubview(closeBtn)

        window.initialFirstResponder = mainContainer
    }

    @objc private func tabSegmentChanged(_ sender: NSSegmentedControl) {
        selectTab(index: sender.selectedSegment)
    }

    public func selectTab(index: Int) {
        guard index >= 0 && index < tabView.numberOfTabViewItems else { return }

        // Sekme değişirken bekleyen metin alanı otomatik kayıtlarını anında diske yaz
        if autoSaveDebounceTimer != nil {
            autoSaveDebounceTimer?.invalidate()
            autoSaveDebounceTimer = nil
            autoSave(showMessage: false)
        }

        tabView.selectTabViewItem(at: index)
        if index < toolbarTabIdentifiers.count {
            toolbar?.selectedItemIdentifier = toolbarTabIdentifiers[index]
        }
        if index < segmentedControl.segmentCount {
            segmentedControl.selectedSegment = index
        }
        if index == 3 {
            refreshMicHardwareReadout()
        }
        // Sekme değiştiğinde herhangi bir metin kutusunun otomatik seçilmesini (mavi odak çerçevesi ve metin vurgusu) önle
        DispatchQueue.main.async { [weak self] in
            self?.window?.makeFirstResponder(nil)
        }
    }

    // =========================================================================
    // TAB 1: Genel & Kısayol (Two-Column Layout)
    // =========================================================================
    private func buildTab1GeneralView() -> NSView {
        let container = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))

        // 1. Kısayol Tuşu
        let keyLabel = createSectionLabel(text: "Normal Dikte Tuşu", y: 18)
        container.addSubview(keyLabel)

        triggerKeyPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 16, width: 260, height: 26), pullsDown: false)
        for opt in TriggerKeyOption.standardKeys {
            let item = NSMenuItem(title: opt.name, action: nil, keyEquivalent: "")
            item.tag = opt.keyCode
            triggerKeyPopUp.menu?.addItem(item)
        }
        let customChoiceItem = NSMenuItem(title: "Özel Tuş Ata...", action: nil, keyEquivalent: "")
        customChoiceItem.tag = -1
        triggerKeyPopUp.menu?.addItem(customChoiceItem)
        triggerKeyPopUp.target = self
        triggerKeyPopUp.action = #selector(triggerKeyPopUpChanged(_:))
        container.addSubview(triggerKeyPopUp)

        recordKeyButton = NSButton(frame: NSRect(x: 445, y: 15, width: 170, height: 28))
        recordKeyButton.title = "Özel Tuş Yakala"
        recordKeyButton.bezelStyle = .rounded
        recordKeyButton.target = self
        recordKeyButton.action = #selector(recordKeyButtonClicked)
        container.addSubview(recordKeyButton)

        triggerKeyHintLabel = NSTextField(labelWithString: "Aktif Kısayol: Sağ Command (Right ⌘)")
        triggerKeyHintLabel.frame = NSRect(x: 175, y: 46, width: 440, height: 18)
        triggerKeyHintLabel.font = NSFont.systemFont(ofSize: 11)
        triggerKeyHintLabel.textColor = .secondaryLabelColor
        container.addSubview(triggerKeyHintLabel)

        let keyNote = createNoteLabel(text: "Bas-konuş için klavyede başparmağınızla kolayca basabileceğiniz Sağ Command önerilir.", y: 64)
        container.addSubview(keyNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 92))

        // 2. Tetikleme Modu
        let modeLabel = createSectionLabel(text: "Tetikleme Modu", y: 104)
        container.addSubview(modeLabel)

        modeSegmentedControl = NSSegmentedControl(
            labels: ["Basılı Tut", "Akıllı", "Aç / Kapa"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(modeSegmentedChanged(_:))
        )
        modeSegmentedControl.frame = NSRect(x: 175, y: 102, width: 440, height: 26)
        modeSegmentedControl.segmentStyle = .rounded
        modeSegmentedControl.segmentDistribution = .fillEqually
        modeSegmentedControl.selectedSegment = 0
        container.addSubview(modeSegmentedControl)

        // Gizli yedek popup
        modePopUp = NSPopUpButton(frame: NSRect(x: 175, y: 102, width: 440, height: 26), pullsDown: false)
        modePopUp.addItem(withTitle: "Basılı Tut - Tuşa basılı tut konuş, bırak yaz")
        modePopUp.addItem(withTitle: "Akıllı - Kısa dokun aç-kapa, uzun bas konuş")
        modePopUp.addItem(withTitle: "Aç / Kapa - Tıkla başlasın, tıkla dursun")
        modePopUp.isHidden = true
        container.addSubview(modePopUp)

        modeInfoLabel = createNoteLabel(text: "Basılı Tut: Tuşa basılı tutun ve konuşun, bıraktığınız anda metin otomatik yapıştırılır.", y: 130)
        container.addSubview(modeInfoLabel)

        // Ayırıcı
        container.addSubview(createSeparator(y: 158))

        // 3. Özel Sözlük (Terim Havuzu)
        let vocabLabel = createSectionLabel(text: "Özel Sözlük", y: 172)
        container.addSubview(vocabLabel)

        customVocabField = createSingleLineInputField(
            frame: NSRect(x: 175, y: 170, width: 440, height: 24),
            placeholder: "Özel isimler, marka veya terimler (virgülle ayırın)..."
        )
        customVocabField.delegate = self
        container.addSubview(customVocabField)

        let vocabNote = createNoteLabel(text: "Sık kullandığınız özel isim ve terimleri yazın; uygulama bunları daha doğru yazar.", y: 196)
        container.addSubview(vocabNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 224))

        // 4. Konuşma Dili
        let langLabel = createSectionLabel(text: "Konuşma Dili", y: 232)
        container.addSubview(langLabel)

        languageField = createSingleLineInputField(
            frame: NSRect(x: 175, y: 230, width: 60, height: 24),
            placeholder: "tr",
            isMonospaced: false
        )
        languageField.alignment = .center
        languageField.delegate = self
        languageField.isHidden = true
        container.addSubview(languageField)

        spokenLanguagePopUp = NSPopUpButton(frame: NSRect(x: 175, y: 229, width: 205, height: 24), pullsDown: false)
        for item in [
            ("Türkçe", "tr"),
            ("İngilizce", "en"),
            ("Hollandaca", "nl"),
            ("Almanca", "de"),
            ("Fransızca", "fr"),
            ("İspanyolca", "es"),
            ("İtalyanca", "it"),
            ("Otomatik Algıla", "auto")
        ] {
            spokenLanguagePopUp.addItem(withTitle: item.0)
            spokenLanguagePopUp.lastItem?.representedObject = item.1
        }
        spokenLanguagePopUp.target = self
        spokenLanguagePopUp.action = #selector(spokenLanguagePopUpChanged(_:))
        container.addSubview(spokenLanguagePopUp)

        let langHint = NSTextField(labelWithString: "Hangi dilde konuşacağınızı seçin")
        langHint.frame = NSRect(x: 388, y: 233, width: 227, height: 18)
        langHint.font = NSFont.systemFont(ofSize: 11)
        langHint.textColor = .secondaryLabelColor
        container.addSubview(langHint)

        let transHint = createNoteLabel(text: "Dikte ve Çeviri (Sağ ⌥) yapay zeka motorlarını üstteki 'Yapay Zeka' sekmesinden yönetebilirsiniz.", y: 259)
        container.addSubview(transHint)

        // Ayırıcı
        container.addSubview(createSeparator(y: 284))

        // 5. Seçenekler (Tercihler)
        let optsLabel = createSectionLabel(text: "Seçenekler", y: 298)
        container.addSubview(optsLabel)

        hapticFeedbackCheckbox = NSButton(checkboxWithTitle: "Kayıt başlarken ve biterken hafif titreşim ver", target: self, action: #selector(checkboxChanged(_:)))
        hapticFeedbackCheckbox.frame = NSRect(x: 175, y: 296, width: 440, height: 18)
        container.addSubview(hapticFeedbackCheckbox)

        removeFillerWordsCheckbox = NSButton(checkboxWithTitle: "Gereksiz dolgu sözleri temizle ('ııı', 'şey', 'yani')", target: self, action: #selector(checkboxChanged(_:)))
        removeFillerWordsCheckbox.frame = NSRect(x: 175, y: 316, width: 440, height: 18)
        container.addSubview(removeFillerWordsCheckbox)

        saveHistoryCheckbox = NSButton(checkboxWithTitle: "Son 15 dikteyi menü çubuğunda sakla", target: self, action: #selector(checkboxChanged(_:)))
        saveHistoryCheckbox.frame = NSRect(x: 175, y: 336, width: 440, height: 18)
        container.addSubview(saveHistoryCheckbox)

        playSoundsCheckbox = NSButton(checkboxWithTitle: "Ses efektlerini çal", target: self, action: #selector(checkboxChanged(_:)))
        playSoundsCheckbox.frame = NSRect(x: 175, y: 356, width: 440, height: 18)
        container.addSubview(playSoundsCheckbox)

        micBoostCheckbox = NSButton(checkboxWithTitle: "Kısık sesleri otomatik güçlendir (Fısıltı desteği)", target: self, action: #selector(checkboxChanged(_:)))
        micBoostCheckbox.frame = NSRect(x: 175, y: 376, width: 440, height: 18)
        container.addSubview(micBoostCheckbox)

        launchAtLoginCheckbox = NSButton(checkboxWithTitle: "Mac açıldığında otomatik başlat", target: self, action: #selector(checkboxChanged(_:)))
        launchAtLoginCheckbox.frame = NSRect(x: 175, y: 396, width: 440, height: 18)
        container.addSubview(launchAtLoginCheckbox)

        showDockIconCheckbox = NSButton(checkboxWithTitle: "Dock simgesini kalıcı olarak göster", target: self, action: #selector(checkboxChanged(_:)))
        showDockIconCheckbox.frame = NSRect(x: 175, y: 416, width: 440, height: 18)
        container.addSubview(showDockIconCheckbox)

        onlyInTextFieldsCheckbox = NSButton(checkboxWithTitle: "Yalnızca yazı alanında başlat", target: self, action: #selector(checkboxChanged(_:)))
        onlyInTextFieldsCheckbox.frame = NSRect(x: 175, y: 436, width: 225, height: 18)
        container.addSubview(onlyInTextFieldsCheckbox)

        targetFocusPopUp = NSPopUpButton(frame: NSRect(x: 405, y: 433, width: 210, height: 26), pullsDown: false)
        targetFocusPopUp.addItems(withTitles: ["Hedef: İlk alana dön", "Hedef değişirse uyar"])
        targetFocusPopUp.toolTip = "İlk alana dön seçiliyse kayıt başındaki uygulama, pencere ve alan yeniden odaklanır. Hedef doğrulanamazsa metin panoda tutulur."
        targetFocusPopUp.setAccessibilityLabel("Dikte hedefi")
        targetFocusPopUp.target = self
        targetFocusPopUp.action = #selector(targetFocusChanged(_:))
        container.addSubview(targetFocusPopUp)

        // Dummy backwards compatibility
        muteSystemAudioCheckbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(checkboxChanged(_:)))
        muteSystemAudioCheckbox.isHidden = true
        container.addSubview(muteSystemAudioCheckbox)

        // Ayırıcı
        container.addSubview(createSeparator(y: 460))

        // 6. Arka Plan Sesi Yönetimi
        let bgAudioLabel = createSectionLabel(text: "Arka Plan Sesi", y: 474)
        container.addSubview(bgAudioLabel)

        backgroundAudioPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 472, width: 440, height: 26), pullsDown: false)
        backgroundAudioPopUp.addItem(withTitle: "🔉 Konuşurken müziği kıs (Önerilen)")
        backgroundAudioPopUp.addItem(withTitle: "⏸️ Konuşurken müziği duraklat")
        backgroundAudioPopUp.addItem(withTitle: "❌ Arka plan sesine dokunma")
        backgroundAudioPopUp.target = self
        backgroundAudioPopUp.action = #selector(backgroundAudioChanged(_:))
        container.addSubview(backgroundAudioPopUp)

        let bgAudioHint = createNoteLabel(text: "Dikte sırasında diğer uygulamaların sesini macOS'un yerel sistemiyle yumuşakça kısar veya duraklatır; sistem ses seviyeniz değişmez.", y: 502)
        container.addSubview(bgAudioHint)

        return container
    }

    @objc private func modeSegmentedChanged(_ sender: NSSegmentedControl) {
        modePopUp.selectItem(at: sender.selectedSegment)
        updateModeInfoText(for: sender.selectedSegment)
        autoSave()
    }

    @objc private func backgroundAudioChanged(_ sender: NSPopUpButton) {
        autoSave()
    }

    @objc private func targetFocusChanged(_ sender: NSPopUpButton) {
        autoSave()
    }

    private static func turkishLanguageDisplayName(_ code: String) -> String {
        let base = AppleLocalTranslationEngine.normalizedLanguageCode(code, fallback: code.lowercased())
        switch base.lowercased() {
        case "tr": return "Türkçe"
        case "en", "en-us": return "İngilizce"
        case "en-gb": return "İngilizce (UK)"
        case "nl": return "Hollandaca"
        case "de": return "Almanca"
        case "fr": return "Fransızca"
        case "es": return "İspanyolca"
        case "it": return "İtalyanca"
        case "ja": return "Japonca"
        case "ar": return "Arapça"
        case "auto": return "Otomatik"
        default: return code.uppercased()
        }
    }

    private func syncSpokenLanguagePopUp(with code: String) {
        let norm = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = (norm == "auto") ? "auto" : AppleLocalTranslationEngine.normalizedLanguageCode(norm, fallback: "tr")
        if let idx = spokenLanguagePopUp?.itemArray.firstIndex(where: {
            ($0.representedObject as? String)?.lowercased() == base.lowercased()
        }) {
            spokenLanguagePopUp.selectItem(at: idx)
        } else {
            spokenLanguagePopUp?.selectItem(at: 0)
        }
    }

    @objc private func spokenLanguagePopUpChanged(_ sender: NSPopUpButton) {
        guard let code = sender.selectedItem?.representedObject as? String else { return }
        languageField?.stringValue = code
        autoSave()
        refreshAppleANEDiagnostics(selectCurrentConfigLocale: true)
        refreshAppleTranslationStatus()
    }

    @objc public func targetLanguageChanged(_ sender: NSPopUpButton) {
        autoSave()
        refreshAppleTranslationStatus()
    }

    @objc private func translationProviderChanged(_ sender: NSPopUpButton) {
        autoSave()
        refreshAppleTranslationStatus()
    }

    private func selectedTargetLanguageCode() -> String {
        if let code = targetLanguagePopUp?.selectedItem?.representedObject as? String, !code.isEmpty {
            return code
        }
        switch targetLanguagePopUp?.indexOfSelectedItem ?? 0 {
        case 1: return "de"
        case 2: return "es"
        case 3: return "fr"
        case 4: return "nl"
        default: return "en"
        }
    }

    private func selectedTranslationProviderID() -> String {
        if let id = translationProviderPopUp?.selectedItem?.representedObject as? String, !id.isEmpty {
            return id
        }
        return ConfigManager.shared.config.translation_provider
    }

    private func refreshAppleTranslationStatus() {
        let rawSrc = languageField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let src = rawSrc.isEmpty ? ConfigManager.shared.config.language : rawSrc
        let tgt = selectedTargetLanguageCode()
        let isEnabled = (translationCheckbox?.state ?? (ConfigManager.shared.config.enable_translation ? .on : .off)) == .on
        let provID = selectedTranslationProviderID().lowercased()

        let activeEngineSummary: String
        switch provID {
        case "gemini":
            activeEngineSummary = "Google Gemini (gemini-3.6-flash)"
        case "groq":
            activeEngineSummary = "Groq (openai/gpt-oss-120b)"
        default:
            activeEngineSummary = "Apple Çevrimdışı (Ücretsiz)"
        }

        Task {
            let diag = await AppleLocalTranslationEngine.shared.diagnostics(from: src, to: tgt)
            await MainActor.run {
                let srcName = Self.turkishLanguageDisplayName(diag.sourceCode)
                let tgtName = Self.turkishLanguageDisplayName(diag.targetCode)
                let pairHuman = "\(srcName) → \(tgtName)"
                let isAppleSelected = (provID != "gemini" && provID != "groq")
                let canDownload = AppleLocalTranslationEngine.isAvailableOnCurrentOS

                if !isAppleSelected {
                    self.appleTranslationDownloadButton?.isHidden = true
                } else {
                    self.appleTranslationDownloadButton?.isHidden = !canDownload
                    switch diag.pairStatus {
                    case .installed:
                        self.appleTranslationDownloadButton?.title = "Doğrula ✓"
                        self.appleTranslationDownloadButton?.isEnabled = true
                    case .supported:
                        self.appleTranslationDownloadButton?.title = "Paketi İndir"
                        self.appleTranslationDownloadButton?.isEnabled = true
                    case .unsupported, .unavailable:
                        self.appleTranslationDownloadButton?.title = "Sistem Ayarları"
                        self.appleTranslationDownloadButton?.isEnabled = true
                    }
                }

                let techDetailText: String
                if isAppleSelected && diag.pairStatus == .installed {
                    techDetailText = "Çevrimdışı Apple motoru · Konuşurken anlık çeviri açık · Ücretsiz\n\(pairHuman) paketi kurulu ve kullanıma hazır"
                } else if isAppleSelected && diag.pairStatus == .supported {
                    techDetailText = "Çevrimdışı Apple motoru · İnternet gerekmez · Ücretsiz\n\(pairHuman) dil paketi henüz indirilmedi — 'Paketi İndir'e tıklayın"
                } else if isAppleSelected {
                    techDetailText = "Apple çevrimdışı motoru bu dil çiftinde veya macOS sürümünde kullanılamıyor\nİsterseniz yukarıdan Google Gemini veya Groq seçebilirsiniz"
                } else if provID == "gemini" {
                    techDetailText = "Google Gemini bulut çeviri (gemini-3.6-flash)\nİnternet bağlantısı ve Gemini API anahtarı gerekir"
                } else {
                    techDetailText = "Groq bulut çeviri (openai/gpt-oss-120b)\nİnternet bağlantısı ve Groq API anahtarı gerekir"
                }
                self.tab2TranslationTechDetailLabel?.stringValue = techDetailText
                self.tab2TranslationTechDetailLabel?.toolTip = diag.summaryLine

                if !isEnabled {
                    self.tab2TranslationStatusLabel?.stringValue = "⚪ Çeviri kapalı (Sağ ⌥ ile kullanabilirsiniz)"
                    self.tab2TranslationStatusLabel?.textColor = .secondaryLabelColor
                } else if isAppleSelected && diag.pairStatus == .installed {
                    self.tab2TranslationStatusLabel?.stringValue = "🟢 Hazır · \(pairHuman) (Çevrimdışı, ücretsiz)"
                    self.tab2TranslationStatusLabel?.textColor = .systemGreen
                } else if isAppleSelected && diag.pairStatus == .supported {
                    self.tab2TranslationStatusLabel?.stringValue = "🟡 \(pairHuman) çevrimdışı paketi indirilmeli"
                    self.tab2TranslationStatusLabel?.textColor = .systemOrange
                } else if isAppleSelected {
                    self.tab2TranslationStatusLabel?.stringValue = "⚠️ \(pairHuman) Apple çevrimdışı desteklenmiyor"
                    self.tab2TranslationStatusLabel?.textColor = .secondaryLabelColor
                } else {
                    self.tab2TranslationStatusLabel?.stringValue = "🟢 Hazır · \(pairHuman) (\(activeEngineSummary))"
                    self.tab2TranslationStatusLabel?.textColor = .systemGreen
                }
            }
        }
    }

    @objc private func testTranslationClicked() {
        autoSave(showMessage: false)
        let cfg = ConfigManager.shared.config
        let src = AppleLocalTranslationEngine.normalizedLanguageCode(cfg.language, fallback: "tr")
        let tgt = AppleLocalTranslationEngine.normalizedLanguageCode(cfg.translation_target_language, fallback: "en")
        let sampleText: String
        if src == "en" {
            sampleText = "We have an important team meeting tomorrow morning at nine."
        } else if src == "nl" {
            sampleText = "We hebben morgenochtend om negen uur een belangrijke vergadering."
        } else {
            sampleText = "Yarın sabah saat dokuzda önemli bir ekip toplantımız var."
        }

        tab2TranslationTestButton?.isEnabled = false
        tab2TranslationTestButton?.title = "Test Ediliyor..."
        tab2TranslationTestResultLabel?.stringValue = "⏳ Çeviri testi çalışıyor (\(src.uppercased()) → \(tgt.uppercased()))..."
        tab2TranslationTestResultLabel?.textColor = .systemBlue

        let t0 = CFAbsoluteTimeGetCurrent()
        TranslationService.shared.translate(text: sampleText, from: src, to: tgt, config: cfg, timeout: 10.0) { [weak self] result in
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.tab2TranslationTestButton?.isEnabled = true
                self.tab2TranslationTestButton?.title = "Çeviriyi Test Et ⚡"
                if result.wasFallback {
                    let err = result.errorMessage ?? "Çeviri başarısız oldu"
                    self.tab2TranslationTestResultLabel?.stringValue = "⚠️ Başarısız (\(elapsedMs) ms): \(err)"
                    self.tab2TranslationTestResultLabel?.textColor = .systemOrange
                    SoundManager.shared.playCancel()
                } else {
                    self.tab2TranslationTestResultLabel?.stringValue = "✅ Başarılı (\(elapsedMs) ms · \(src.uppercased())→\(tgt.uppercased())): \"\(result.text)\""
                    self.tab2TranslationTestResultLabel?.textColor = .systemGreen
                    SoundManager.shared.playSuccess()
                }
            }
        }
    }

    private func setTranslationDownloadInProgress(_ active: Bool, statusMessage: String? = nil) {
        if active {
            tab2TranslationProgressBar?.isHidden = false
            tab2TranslationProgressBar?.startAnimation(nil)
        } else {
            tab2TranslationProgressBar?.stopAnimation(nil)
            tab2TranslationProgressBar?.isHidden = true
        }
        if let statusMessage {
            tab2TranslationTestResultLabel?.stringValue = statusMessage
            tab2TranslationTestResultLabel?.textColor = active ? .systemBlue : .systemGreen
        }
    }

    private func stopTranslationDownloadPolling() {
        translationDownloadPollTimer?.invalidate()
        translationDownloadPollTimer = nil
        activeDownloadPair = nil
        setTranslationDownloadInProgress(false)
    }

    private func startTranslationDownloadPolling(src: String, tgt: String) {
        stopTranslationDownloadPolling()
        activeDownloadPair = (src, tgt)
        setTranslationDownloadInProgress(
            true,
            statusMessage: "⏳ İndiriliyor (\(src.uppercased()) → \(tgt.uppercased())) — macOS arka planda kuruyor..."
        )
        var ticks = 0
        translationDownloadPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            ticks += 1
            if ticks > 400 {
                self.stopTranslationDownloadPolling()
                return
            }
            Task { [weak self] in
                AppleLocalTranslationEngine.shared.invalidateCache()
                let st = await AppleLocalTranslationEngine.shared.status(from: src, to: tgt)
                if st == .installed {
                    await AppleLocalTranslationEngine.shared.warmSession(from: src, to: tgt)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.stopTranslationDownloadPolling()
                        AppleTranslationDownloadWindowController.cleanup()
                        self.appleTranslationDownloadButton?.isEnabled = true
                        self.refreshAppleTranslationStatus()
                        let doneMsg = "✅ \(src.uppercased()) → \(tgt.uppercased()) çevrimdışı paketi kuruldu ve hazır!"
                        self.tab2TranslationTestResultLabel?.stringValue = doneMsg
                        self.tab2TranslationTestResultLabel?.textColor = .systemGreen
                        SoundManager.shared.playSuccess()
                    }
                }
            }
        }
    }

    @objc private func appleTranslationDownloadClicked() {
        let rawSrc = languageField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let src = rawSrc.isEmpty ? ConfigManager.shared.config.language : rawSrc
        let tgt = selectedTargetLanguageCode()

        appleTranslationDownloadButton?.isEnabled = false
        tab2TranslationTestResultLabel?.stringValue = "⏳ Çevrimdışı dil paketi kontrol ediliyor..."
        tab2TranslationTestResultLabel?.textColor = .systemBlue

        Task { [weak self] in
            AppleLocalTranslationEngine.shared.invalidateCache()
            let currentStatus = await AppleLocalTranslationEngine.shared.status(from: src, to: tgt)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if currentStatus == .installed {
                    self.stopTranslationDownloadPolling()
                    Task { [weak self] in
                        let t0 = CFAbsoluteTimeGetCurrent()
                        await AppleLocalTranslationEngine.shared.warmSession(from: src, to: tgt)
                        let sample = (src == "en") ? "Good morning, how are you?" : "Merhaba, bugün nasılsın?"
                        let testOut = try? await AppleLocalTranslationEngine.shared.translate(
                            text: sample,
                            from: src,
                            to: tgt,
                            lowLatency: true
                        )
                        let ms = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.appleTranslationDownloadButton?.isEnabled = true
                            self.refreshAppleTranslationStatus()
                            if let testOut, !testOut.isEmpty {
                                let okMsg = "✅ Kurulu & Doğrulandı (\(ms) ms · \(src.uppercased())→\(tgt.uppercased())): \"\(testOut)\""
                                self.tab2TranslationTestResultLabel?.stringValue = okMsg
                                self.tab2TranslationTestResultLabel?.textColor = .systemGreen
                                SoundManager.shared.playSuccess()
                            }
                        }
                    }
                    return
                }
                if currentStatus == .unsupported || currentStatus == .unavailable {
                    self.stopTranslationDownloadPolling()
                    self.appleTranslationDownloadButton?.isEnabled = true
                    AppleTranslationDownloadWindowController.openSystemLocalizationSettings()
                    return
                }

                self.startTranslationDownloadPolling(src: src, tgt: tgt)
                AppleTranslationDownloadWindowController.present(
                    sourceCode: src,
                    targetCode: tgt,
                    relativeTo: self.window
                ) { [weak self] ok, msg in
                    guard let self else { return }
                    self.appleTranslationDownloadButton?.isEnabled = true
                    if ok {
                        self.stopTranslationDownloadPolling()
                        self.tab2TranslationTestResultLabel?.stringValue = msg
                        self.tab2TranslationTestResultLabel?.textColor = .systemGreen
                        SoundManager.shared.playSuccess()
                        self.refreshAppleTranslationStatus()
                    } else {
                        self.tab2TranslationTestResultLabel?.stringValue = msg
                        self.tab2TranslationTestResultLabel?.textColor = .systemOrange
                    }
                }
                // Arka plan indirmesi veya sheet kapatma sonrası tekrar tıklanabilsin
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.appleTranslationDownloadButton?.isEnabled = true
                }
            }
        }
    }

    private func updateModeInfoText(for index: Int) {
        switch index {
        case 1:
            modeInfoLabel.stringValue = "Akıllı Hibrit: Tuşa hızlı dokunursanız aç-kapa yapar; basılı tutarsanız bırakınca deşifre eder."
        case 2:
            modeInfoLabel.stringValue = "Aç / Kapa: Tuşa bastığınızda dinleme başlar, tekrar bastığınızda durup metni yapıştırır."
        default:
            modeInfoLabel.stringValue = "Basılı Tut: Tuşa basılı tutun ve konuşun, bıraktığınız anda metin otomatik yapıştırılır."
        }
    }

    // =========================================================================
    // TAB 2: Yapay Zeka & Modeller (Two-Column Layout)
    // =========================================================================
    private func buildTab2AIProvidersView() -> NSView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let rootContainer = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 635, height: 1440))
        scrollView.documentView = rootContainer

        // 1. Dikte Sağlayıcı (Active Provider · Sağ ⌘)
        let provLabel = createSectionLabel(text: "Dikte Motoru (Sağ ⌘)", y: 16)
        rootContainer.addSubview(provLabel)

        selectableProviders = TranscriptionProviderRegistry.selectable(sedaInstalled: sedaInstallationCheck())
        providerSegmentedControl = NSSegmentedControl(
            labels: selectableProviders.map(Self.providerSegmentTitle(for:)),
            trackingMode: .selectOne,
            target: self,
            action: #selector(providerSegmentedChanged(_:))
        )
        providerSegmentedControl.frame = NSRect(x: 175, y: 14, width: 440, height: 26)
        providerSegmentedControl.segmentStyle = .rounded
        providerSegmentedControl.segmentDistribution = .fillProportionally
        providerSegmentedControl.selectedSegment = 0
        rootContainer.addSubview(providerSegmentedControl)

        // Gizli yedek popup (TranscriptionProviderRegistry.all sırasıyla birebir)
        providerPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 14, width: 440, height: 26), pullsDown: false)
        providerPopUp.addItem(withTitle: "TinyASR (Çevrimdışı · 75 Dil)")
        providerPopUp.addItem(withTitle: "Apple Speech (Canlı Akış / 0 Kota)")
        providerPopUp.addItem(withTitle: "Qwen3-ASR (ANE · Çevrimdışı)")
        providerPopUp.addItem(withTitle: "Google Gemini Live (Canlı Akış)")
        providerPopUp.addItem(withTitle: "Groq Whisper (whisper-large-v3)")
        providerPopUp.addItem(withTitle: "AssemblyAI (STT 3.7 Realtime / Dictation)")
        providerPopUp.addItem(withTitle: "Harfiyen · Seda-v0.2 (Yerel Türkçe)")
        providerPopUp.isHidden = true
        rootContainer.addSubview(providerPopUp)

        providerNoteLabel = createNoteLabel(text: "⚡ TinyASR: TelegramMessenger/TinyASR · %100 çevrimdışı, ~30 MiB/paket, canlı akış + 2. geçiş doğrulaması.", y: 46)
        rootContainer.addSubview(providerNoteLabel)

        rootContainer.addSubview(createSeparator(y: 78))

        // 1b. ⚡ TinyASR (TelegramMessenger/TinyASR · 1. Seçenek · Çevrimdışı)
        let tinyASRSection = createSectionLabel(text: "TinyASR (Önerilen)", y: 92)
        rootContainer.addSubview(tinyASRSection)

        tinyASRStatusLabel = NSTextField(labelWithString: "🟡 Durum kontrol ediliyor...")
        tinyASRStatusLabel.frame = NSRect(x: 175, y: 90, width: 440, height: 20)
        tinyASRStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        tinyASRStatusLabel.textColor = .secondaryLabelColor
        rootContainer.addSubview(tinyASRStatusLabel)

        tinyASRPackPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 115, width: 232, height: 26), pullsDown: false)
        tinyASRPackPopUp.target = self
        tinyASRPackPopUp.action = #selector(tinyASRPackPopUpChanged(_:))
        rootContainer.addSubview(tinyASRPackPopUp)

        tinyASRDownloadButton = NSButton(frame: NSRect(x: 413, y: 115, width: 124, height: 26))
        tinyASRDownloadButton.title = "İndir / Kur"
        tinyASRDownloadButton.bezelStyle = .rounded
        tinyASRDownloadButton.font = NSFont.systemFont(ofSize: 11)
        tinyASRDownloadButton.target = self
        tinyASRDownloadButton.action = #selector(downloadTinyASRPackClicked)
        rootContainer.addSubview(tinyASRDownloadButton)

        tinyASRUseLangButton = NSButton(frame: NSRect(x: 542, y: 115, width: 73, height: 26))
        tinyASRUseLangButton.title = "Dili Seç"
        tinyASRUseLangButton.bezelStyle = .rounded
        tinyASRUseLangButton.font = NSFont.systemFont(ofSize: 11)
        tinyASRUseLangButton.target = self
        tinyASRUseLangButton.action = #selector(useSelectedTinyASRPackLanguageClicked)
        rootContainer.addSubview(tinyASRUseLangButton)

        tinyASRProgressBar = NSProgressIndicator(frame: NSRect(x: 175, y: 147, width: 350, height: 14))
        tinyASRProgressBar.style = .bar
        tinyASRProgressBar.isIndeterminate = false
        tinyASRProgressBar.minValue = 0
        tinyASRProgressBar.maxValue = 100
        tinyASRProgressBar.doubleValue = 0
        tinyASRProgressBar.isHidden = true
        rootContainer.addSubview(tinyASRProgressBar)

        tinyASRProgressLabel = NSTextField(labelWithString: "")
        tinyASRProgressLabel.frame = NSRect(x: 531, y: 145, width: 84, height: 16)
        tinyASRProgressLabel.alignment = .right
        tinyASRProgressLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        tinyASRProgressLabel.textColor = .systemBlue
        tinyASRProgressLabel.isHidden = true
        rootContainer.addSubview(tinyASRProgressLabel)

        let tinyASRNote = createNoteLabel(text: "TelegramMessenger/TinyASR (INT4 Zipformer · 75 dil): Türkçe'de Apple Dikte'den belirgin daha düşük hata oranı (~%7.5 WER vs ~%12.7), yerleşik noktalama, Silero VAD ve Özel Sözlük önyargısı.", y: 166)
        tinyASRNote.frame = NSRect(x: 175, y: 166, width: 440, height: 42)
        rootContainer.addSubview(tinyASRNote)

        rootContainer.addSubview(createSeparator(y: 220))

        // Kalan bölümler (Apple, Çeviri, Gemini, Groq, AssemblyAI, Qwen3-ASR)
        let container = FlippedContentView(frame: NSRect(x: 0, y: 142, width: 635, height: 1295))
        rootContainer.addSubview(container)

        // 2. 🍎 Apple (Çevrimdışı Dikte)
        let appleSection = createSectionLabel(text: "Apple (Çevrimdışı)", y: 92)
        container.addSubview(appleSection)

        appleStatusLabel = NSTextField(labelWithString: "🟢 Apple (Çevrimdışı) hazır")
        appleStatusLabel.frame = NSRect(x: 175, y: 90, width: 440, height: 20)
        appleStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        appleStatusLabel.textColor = .systemGreen
        container.addSubview(appleStatusLabel)

        appleLocalePopUp = NSPopUpButton(frame: NSRect(x: 175, y: 115, width: 232, height: 26), pullsDown: false)
        for item in appleQuickLocales {
            appleLocalePopUp.addItem(withTitle: item.name)
            appleLocalePopUp.lastItem?.representedObject = item.code
        }
        appleLocalePopUp.target = self
        appleLocalePopUp.action = #selector(appleLocalePopUpChanged(_:))
        appleLocalePopUp.isHidden = !AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
        container.addSubview(appleLocalePopUp)

        appleDownloadModelButton = NSButton(frame: NSRect(x: 413, y: 115, width: 124, height: 26))
        appleDownloadModelButton.title = "İndir / Kur"
        appleDownloadModelButton.bezelStyle = .rounded
        appleDownloadModelButton.font = NSFont.systemFont(ofSize: 11)
        appleDownloadModelButton.target = self
        appleDownloadModelButton.action = #selector(downloadAppleOfflineModelClicked)
        appleDownloadModelButton.isHidden = !AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
        container.addSubview(appleDownloadModelButton)

        appleUseLocaleButton = NSButton(frame: NSRect(x: 542, y: 115, width: 73, height: 26))
        appleUseLocaleButton.title = "Dili Seç"
        appleUseLocaleButton.bezelStyle = .rounded
        appleUseLocaleButton.font = NSFont.systemFont(ofSize: 11)
        appleUseLocaleButton.target = self
        appleUseLocaleButton.action = #selector(useSelectedAppleLocaleClicked)
        appleUseLocaleButton.isHidden = !AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
        container.addSubview(appleUseLocaleButton)

        appleDownloadProgressBar = NSProgressIndicator(frame: NSRect(x: 175, y: 147, width: 350, height: 14))
        appleDownloadProgressBar.style = .bar
        appleDownloadProgressBar.isIndeterminate = false
        appleDownloadProgressBar.minValue = 0
        appleDownloadProgressBar.maxValue = 100
        appleDownloadProgressBar.doubleValue = 0
        appleDownloadProgressBar.isHidden = true
        container.addSubview(appleDownloadProgressBar)

        appleDownloadProgressLabel = NSTextField(labelWithString: "")
        appleDownloadProgressLabel.frame = NSRect(x: 531, y: 145, width: 84, height: 16)
        appleDownloadProgressLabel.alignment = .right
        appleDownloadProgressLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        appleDownloadProgressLabel.textColor = .systemBlue
        appleDownloadProgressLabel.isHidden = true
        container.addSubview(appleDownloadProgressLabel)

        appleTechDetailLabel = NSTextField(wrappingLabelWithString: "Mac'inizde çevrimdışı çalışır · İnternet gerekmez · Ücretsiz")
        appleTechDetailLabel.frame = NSRect(x: 175, y: 166, width: 440, height: 42)
        appleTechDetailLabel.font = NSFont.systemFont(ofSize: 11)
        appleTechDetailLabel.textColor = .secondaryLabelColor
        appleTechDetailLabel.maximumNumberOfLines = 2
        appleTechDetailLabel.isHidden = !AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
        container.addSubview(appleTechDetailLabel)

        let appleNote = createNoteLabel(text: "Dil paketleri macOS tarafından yönetilir; eksik dilleri tek tıkla indirebilirsiniz.", y: 214)
        container.addSubview(appleNote)

        container.addSubview(createSeparator(y: 256))

        // 3. 🌐 Çeviri (Sağ Option · Çevrimdışı / Bulut)
        let transSection = createSectionLabel(text: "Çeviri (Sağ ⌥)", y: 270)
        container.addSubview(transSection)

        tab2TranslationStatusLabel = NSTextField(labelWithString: "🟢 Çeviri durumu kontrol ediliyor...")
        tab2TranslationStatusLabel.frame = NSRect(x: 175, y: 268, width: 440, height: 20)
        tab2TranslationStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        tab2TranslationStatusLabel.textColor = .systemGreen
        container.addSubview(tab2TranslationStatusLabel)

        translationCheckbox = NSButton(checkboxWithTitle: "Sağ ⌥ Çeviri Açık", target: self, action: #selector(checkboxChanged(_:)))
        translationCheckbox.toolTip = "Sağ Option tuşuna basıp konuşunca yazdırmadan önce seçtiğiniz dile çevirir."
        translationCheckbox.setButtonType(.switch)
        translationCheckbox.frame = NSRect(x: 175, y: 295, width: 145, height: 20)
        container.addSubview(translationCheckbox)

        targetLanguagePopUp = NSPopUpButton(frame: NSRect(x: 325, y: 293, width: 136, height: 24), pullsDown: false)
        for item in [
            ("İngilizce", "en"),
            ("Almanca", "de"),
            ("İspanyolca", "es"),
            ("Fransızca", "fr"),
            ("Hollandaca", "nl")
        ] {
            targetLanguagePopUp.addItem(withTitle: item.0)
            targetLanguagePopUp.lastItem?.representedObject = item.1
        }
        targetLanguagePopUp.target = self
        targetLanguagePopUp.action = #selector(targetLanguageChanged(_:))
        container.addSubview(targetLanguagePopUp)

        tab2TranslationTestButton = NSButton(frame: NSRect(x: 467, y: 293, width: 148, height: 24))
        tab2TranslationTestButton.title = "Test Et"
        tab2TranslationTestButton.bezelStyle = .rounded
        tab2TranslationTestButton.font = NSFont.systemFont(ofSize: 11)
        tab2TranslationTestButton.target = self
        tab2TranslationTestButton.action = #selector(testTranslationClicked)
        container.addSubview(tab2TranslationTestButton)

        translationProviderPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 323, width: 300, height: 24), pullsDown: false)
        for opt in [
            ("Apple Çevrimdışı (Ücretsiz · İnternetsiz)", "apple"),
            ("Google Gemini (Bulut)", "gemini"),
            ("Groq (Bulut)", "groq")
        ] {
            translationProviderPopUp.addItem(withTitle: opt.0)
            translationProviderPopUp.lastItem?.representedObject = opt.1
        }
        translationProviderPopUp.target = self
        translationProviderPopUp.action = #selector(translationProviderChanged(_:))
        container.addSubview(translationProviderPopUp)

        appleTranslationDownloadButton = NSButton(frame: NSRect(x: 481, y: 323, width: 134, height: 24))
        appleTranslationDownloadButton.title = "Paketi İndir"
        appleTranslationDownloadButton.bezelStyle = .rounded
        appleTranslationDownloadButton.font = NSFont.systemFont(ofSize: 11)
        appleTranslationDownloadButton.target = self
        appleTranslationDownloadButton.action = #selector(appleTranslationDownloadClicked)
        appleTranslationDownloadButton.isHidden = !AppleLocalTranslationEngine.isAvailableOnCurrentOS
        container.addSubview(appleTranslationDownloadButton)

        tab2TranslationProgressBar = NSProgressIndicator(frame: NSRect(x: 175, y: 349, width: 440, height: 10))
        tab2TranslationProgressBar.style = .bar
        tab2TranslationProgressBar.isIndeterminate = true
        tab2TranslationProgressBar.isHidden = true
        container.addSubview(tab2TranslationProgressBar)

        tab2TranslationTechDetailLabel = NSTextField(wrappingLabelWithString: "Çeviri bilgisi yükleniyor...")
        tab2TranslationTechDetailLabel.frame = NSRect(x: 175, y: 362, width: 440, height: 38)
        tab2TranslationTechDetailLabel.font = NSFont.systemFont(ofSize: 11)
        tab2TranslationTechDetailLabel.textColor = .secondaryLabelColor
        tab2TranslationTechDetailLabel.maximumNumberOfLines = 2
        container.addSubview(tab2TranslationTechDetailLabel)

        tab2TranslationTestResultLabel = NSTextField(wrappingLabelWithString: "Sağ Option (⌥) ile konuşurken seçtiğiniz dile çevirip yapıştırır. 'Test Et' ile hemen deneyebilirsiniz.")
        tab2TranslationTestResultLabel.frame = NSRect(x: 175, y: 408, width: 440, height: 30)
        tab2TranslationTestResultLabel.font = NSFont.systemFont(ofSize: 11)
        tab2TranslationTestResultLabel.textColor = .secondaryLabelColor
        tab2TranslationTestResultLabel.maximumNumberOfLines = 2
        container.addSubview(tab2TranslationTestResultLabel)

        container.addSubview(createSeparator(y: 451))

        // 4. Google Gemini Live
        let geminiSection = createSectionLabel(text: "Google Gemini", y: 465)
        container.addSubview(geminiSection)

        geminiKeyField = createSingleLineInputField(
            frame: NSRect(x: 175, y: 463, width: 440, height: 24),
            placeholder: "AIzaSy...",
            isSecure: true
        )
        geminiKeyField.delegate = self
        container.addSubview(geminiKeyField)

        geminiModelPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 495, width: 440, height: 26), pullsDown: false)
        for m in geminiModelOptions {
            geminiModelPopUp.addItem(withTitle: m.name)
        }
        geminiModelPopUp.target = self
        geminiModelPopUp.action = #selector(geminiModelChanged(_:))
        container.addSubview(geminiModelPopUp)

        let testGeminiBtn = NSButton(frame: NSRect(x: 175, y: 529, width: 145, height: 28))
        testGeminiBtn.title = "Bağlantıyı Test Et"
        testGeminiBtn.bezelStyle = .rounded
        testGeminiBtn.target = self
        testGeminiBtn.action = #selector(testGeminiConnectionClicked)
        container.addSubview(testGeminiBtn)

        let getGeminiKeyBtn = NSButton(frame: NSRect(x: 326, y: 529, width: 140, height: 28))
        getGeminiKeyBtn.title = "API Anahtarı Al ↗"
        getGeminiKeyBtn.bezelStyle = .rounded
        getGeminiKeyBtn.target = self
        getGeminiKeyBtn.action = #selector(openGeminiConsoleClicked)
        container.addSubview(getGeminiKeyBtn)

        let refreshGeminiBtn = NSButton(frame: NSRect(x: 472, y: 529, width: 143, height: 28))
        refreshGeminiBtn.title = "Modelleri Yenile"
        refreshGeminiBtn.bezelStyle = .rounded
        refreshGeminiBtn.target = self
        refreshGeminiBtn.action = #selector(refreshGeminiModelsClicked)
        container.addSubview(refreshGeminiBtn)

        geminiStatusLabel = NSTextField(wrappingLabelWithString: "")
        geminiStatusLabel.frame = NSRect(x: 175, y: 561, width: 440, height: 32)
        geminiStatusLabel.font = NSFont.systemFont(ofSize: 11)
        geminiStatusLabel.textColor = .secondaryLabelColor
        geminiStatusLabel.maximumNumberOfLines = 2
        container.addSubview(geminiStatusLabel)

        let geminiNote = createNoteLabel(text: "WebSocket canlı akışı sayesinde konuşurken kelimeler doğrudan canlı işlenir.", y: 597)
        container.addSubview(geminiNote)

        container.addSubview(createSeparator(y: 627))

        // 5. Groq Whisper
        let groqSection = createSectionLabel(text: "Groq Whisper", y: 641)
        container.addSubview(groqSection)

        groqKeyField = createSingleLineInputField(
            frame: NSRect(x: 175, y: 639, width: 440, height: 24),
            placeholder: "gsk_...",
            isSecure: true
        )
        groqKeyField.delegate = self
        container.addSubview(groqKeyField)

        groqModelPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 671, width: 440, height: 26), pullsDown: false)
        for m in ConfigManager.availableGroqModels {
            groqModelPopUp.addItem(withTitle: m.name)
        }
        groqModelPopUp.target = self
        groqModelPopUp.action = #selector(groqModelChanged(_:))
        container.addSubview(groqModelPopUp)

        let testGroqBtn = NSButton(frame: NSRect(x: 175, y: 705, width: 145, height: 28))
        testGroqBtn.title = "Bağlantıyı Test Et"
        testGroqBtn.bezelStyle = .rounded
        testGroqBtn.target = self
        testGroqBtn.action = #selector(testGroqConnectionClicked)
        container.addSubview(testGroqBtn)

        let getGroqKeyBtn = NSButton(frame: NSRect(x: 326, y: 705, width: 140, height: 28))
        getGroqKeyBtn.title = "API Anahtarı Al ↗"
        getGroqKeyBtn.bezelStyle = .rounded
        getGroqKeyBtn.target = self
        getGroqKeyBtn.action = #selector(openGroqConsoleClicked)
        container.addSubview(getGroqKeyBtn)

        groqStatusLabel = NSTextField(wrappingLabelWithString: "")
        groqStatusLabel.frame = NSRect(x: 175, y: 737, width: 440, height: 32)
        groqStatusLabel.font = NSFont.systemFont(ofSize: 11)
        groqStatusLabel.textColor = .secondaryLabelColor
        groqStatusLabel.maximumNumberOfLines = 2
        container.addSubview(groqStatusLabel)

        let groqNote = createNoteLabel(text: "Whisper Large modelini Groq LPU bulut donanımında ~0.3 saniyede tamamlar.", y: 773)
        container.addSubview(groqNote)

        container.addSubview(createSeparator(y: 803))

        // 6. AssemblyAI Dictation
        let assemblySection = createSectionLabel(text: "AssemblyAI", y: 817)
        container.addSubview(assemblySection)

        assemblyAIKeyField = createSingleLineInputField(
            frame: NSRect(x: 175, y: 815, width: 440, height: 24),
            placeholder: "AssemblyAI API anahtarı",
            isSecure: true
        )
        assemblyAIKeyField.delegate = self
        container.addSubview(assemblyAIKeyField)

        assemblyAIModelPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 845, width: 440, height: 26), pullsDown: false)
        for m in ConfigManager.availableAssemblyAIModels {
            assemblyAIModelPopUp.addItem(withTitle: m.name)
        }
        assemblyAIModelPopUp.target = self
        assemblyAIModelPopUp.action = #selector(autoSave)
        container.addSubview(assemblyAIModelPopUp)

        let testAssemblyBtn = NSButton(frame: NSRect(x: 175, y: 875, width: 145, height: 28))
        testAssemblyBtn.title = "Bağlantıyı Test Et"
        testAssemblyBtn.bezelStyle = .rounded
        testAssemblyBtn.target = self
        testAssemblyBtn.action = #selector(testAssemblyAIConnectionClicked)
        container.addSubview(testAssemblyBtn)

        let getAssemblyKeyBtn = NSButton(frame: NSRect(x: 326, y: 875, width: 140, height: 28))
        getAssemblyKeyBtn.title = "API Anahtarı Al ↗"
        getAssemblyKeyBtn.bezelStyle = .rounded
        getAssemblyKeyBtn.target = self
        getAssemblyKeyBtn.action = #selector(openAssemblyAIConsoleClicked)
        container.addSubview(getAssemblyKeyBtn)

        assemblyAIStatusLabel = NSTextField(wrappingLabelWithString: "")
        assemblyAIStatusLabel.frame = NSRect(x: 175, y: 907, width: 440, height: 32)
        assemblyAIStatusLabel.font = NSFont.systemFont(ofSize: 11)
        assemblyAIStatusLabel.textColor = .secondaryLabelColor
        assemblyAIStatusLabel.maximumNumberOfLines = 2
        container.addSubview(assemblyAIStatusLabel)

        let assemblyNote = createNoteLabel(text: "STT 3.7 Realtime canlı WebSocket akışı ile konuşurken anlık yazar; Dictation API ise kayıt bitince temizlenmiş metin döndürür.", y: 943)
        container.addSubview(assemblyNote)

        container.addSubview(createSeparator(y: 979))

        // 7. Gemini Sistem İstemi (System Instruction / Cevap & Yazım Tarzı)
        promptSectionLabel = createSectionLabel(text: "Sistem İstemi", y: 993)
        container.addSubview(promptSectionLabel)

        geminiPromptPresetPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 991, width: 440, height: 26), pullsDown: false)
        for preset in promptPresets {
            geminiPromptPresetPopUp.addItem(withTitle: preset.name)
        }
        geminiPromptPresetPopUp.target = self
        geminiPromptPresetPopUp.action = #selector(promptPresetChanged(_:))
        container.addSubview(geminiPromptPresetPopUp)

        geminiPromptScrollView = NSScrollView(frame: NSRect(x: 175, y: 1021, width: 440, height: 54))
        geminiPromptScrollView.hasVerticalScroller = true
        geminiPromptScrollView.hasHorizontalScroller = false
        geminiPromptScrollView.autohidesScrollers = true
        geminiPromptScrollView.borderType = .bezelBorder

        let contentSize = geminiPromptScrollView.contentSize
        geminiPromptTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: contentSize.width, height: contentSize.height))
        geminiPromptTextView.minSize = NSSize(width: 0.0, height: contentSize.height)
        geminiPromptTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        geminiPromptTextView.isVerticallyResizable = true
        geminiPromptTextView.isHorizontallyResizable = false
        geminiPromptTextView.autoresizingMask = [.width]
        geminiPromptTextView.textContainer?.containerSize = NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        geminiPromptTextView.textContainer?.widthTracksTextView = true
        geminiPromptTextView.font = NSFont.systemFont(ofSize: 11)
        geminiPromptTextView.isRichText = false
        geminiPromptTextView.delegate = self
        geminiPromptScrollView.documentView = geminiPromptTextView
        container.addSubview(geminiPromptScrollView)

        promptNoteLabel = createNoteLabel(text: "Gemini bu sistem talimatına (systemInstruction) göre çıktıyı biçimlendirir ve üslubu belirler.", y: 1081)
        container.addSubview(promptNoteLabel)

        promptUnsupportedLabel = NSTextField(wrappingLabelWithString: "ℹ️ Seçili Gemini modeli saf ses deşifre (ASR) içindir; konuşulanları doğrudan metne döker. Sistem istemi ve sohbet özellikleri bu model seçicisinde kullanılmaz.")
        promptUnsupportedLabel.frame = NSRect(x: 175, y: 993, width: 440, height: 42)
        promptUnsupportedLabel.font = NSFont.systemFont(ofSize: 11)
        promptUnsupportedLabel.textColor = .secondaryLabelColor
        promptUnsupportedLabel.isHidden = true
        container.addSubview(promptUnsupportedLabel)

        container.addSubview(createSeparator(y: 1118))

        // 8. Qwen3-ASR (Apple Neural Engine)
        let qwenSection = createSectionLabel(text: "Qwen3-ASR (ANE)", y: 1132)
        container.addSubview(qwenSection)

        qwenStatusLabel = NSTextField(labelWithString: "🟡 Durum kontrol ediliyor...")
        qwenStatusLabel.frame = NSRect(x: 175, y: 1130, width: 440, height: 20)
        qwenStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        qwenStatusLabel.textColor = .secondaryLabelColor
        container.addSubview(qwenStatusLabel)

        qwenModelPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 1156, width: 440, height: 26), pullsDown: false)
        for m in ConfigManager.availableQwenModels {
            qwenModelPopUp.addItem(withTitle: m.name)
            qwenModelPopUp.lastItem?.representedObject = m.id
        }
        qwenModelPopUp.target = self
        qwenModelPopUp.action = #selector(qwenModelChanged(_:))
        container.addSubview(qwenModelPopUp)

        let qwenNote = createNoteLabel(text: "Apple Neural Engine (CoreML) üzerinde %100 yerel ve süreç-içi çalışır; Python gerekmez, Türkçe + İngilizce teknik terimleri ve Özel Sözlük bağlamını doğrudan çözer.", y: 1188)
        qwenNote.frame = NSRect(x: 175, y: 1188, width: 440, height: 34)
        container.addSubview(qwenNote)

        return scrollView
    }

    private static func providerSegmentTitle(for provider: TranscriptionProviderDescriptor) -> String {
        switch provider.id {
        case "tinyasr": return "TinyASR"
        case "apple": return "Apple"
        case "qwen_asr": return "Qwen3"
        default: return provider.readinessShortName
        }
    }

    private func updateProviderNote(for provider: String) {
        switch provider {
        case "tinyasr":
            let lang = ConfigManager.shared.config.language
            let pack = TinyASRTranscriber.preferredPack(for: lang)
            providerNoteLabel.stringValue = TinyASRTranscriber.isInstalled(language: lang)
                ? "⚡ TinyASR (Önerilen · \(pack.id)): %100 çevrimdışı, ~30 MiB/paket, canlı önizleme + 2. geçiş (beam=4) ve Özel Sözlük desteği."
                : "⚠️ TinyASR '\(pack.id)' paketi kurulu değil. Aşağıdan tek tıkla 'İndir / Kur' butonuna basın."
        case "apple":
            providerNoteLabel.stringValue = AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS
                ? "🍎 Apple (Çevrimdışı): İnternet gerektirmez, ücretsizdir ve süre sınırı olmadan Mac'inizde çalışır."
                : "🍎 Apple: Mac'inizde yerel konuşma tanıma ile çalışır. Ücretsizdir; konuşma izni gerekir."
        case "qwen_asr":
            let modelID = selectedQwenModelID
            let name = QwenASRTranscriber.displayName(for: modelID)
            let setupScript = (QwenASRTranscriber.effectiveModelID(modelID) == QwenASRTranscriber.fastModelID)
                ? "./scripts/setup-qwen-asr-0.6b-ane.sh"
                : "./scripts/setup-qwen-asr-ane.sh"
            providerNoteLabel.stringValue = QwenASRTranscriber.isInstalled(model: modelID)
                ? "🧠 \(name): %100 çevrimdışı CoreML ANE üzerinde canlı önizlemeyle çalışır; Türkçe + İngilizce teknik terimleri ve Özel Sözlük bağlamını çözer."
                : "⚠️ \(name) henüz kurulmadı. Terminalde \(setupScript) çalıştırın."
        case "gemini":
            providerNoteLabel.stringValue = "✨ Google Gemini: API anahtarı ve internet bağlantısı gerekir; seçili modele göre canlı veya normal deşifre kullanılır."
        case "groq":
            providerNoteLabel.stringValue = "⚡ Groq Whisper: API anahtarı ve internet bağlantısı gerekir; ses kaydı bulutta işlenir."
        case "assemblyai":
            providerNoteLabel.stringValue = "🎙 AssemblyAI Dictation API: Sesi gönderime hazır metne dönüştürür; dolgu ve öz-düzeltmeleri varsayılan olarak temizler."
        case "seda":
            providerNoteLabel.stringValue = sedaInstallationCheck()
                ? "⚠️ Seda-v0.2 (Kullanımdan Kaldırıldı / Deprecated): Eski yerel Python motoru. Yerine Apple Speech (Çevrimdışı) önerilir."
                : "⚠️ Seda-v0.2 (Kullanımdan Kaldırıldı / Deprecated): Kurulu değil. Yerine Apple Speech veya başka bir sağlayıcı seçin."
        default:
            providerNoteLabel.stringValue = "Sağlayıcı ayarını kontrol edin."
        }
    }

    private func updateProviderStatusLabels() {
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: false)

        let speech = PermissionManager.shared.getSpeechRecognitionStatus()
        if AppleSpeechAnalyzerSupport.isAvailableOnCurrentOS {
            refreshAppleANEDiagnostics(selectCurrentConfigLocale: true)
        } else if speech.status == .authorized {
            appleStatusLabel.stringValue = "🟢 Apple Speech hazır"
            appleStatusLabel.textColor = .systemGreen
        } else {
            appleStatusLabel.stringValue = "🟡 Apple Speech izni gerekli"
            appleStatusLabel.textColor = .systemOrange
        }

        let geminiKey = geminiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if geminiKey.isEmpty {
            geminiStatusLabel.stringValue = "🟡 API anahtarı girilmedi"
            geminiStatusLabel.textColor = .systemOrange
        } else {
            geminiStatusLabel.stringValue = "🟢 API anahtarı girildi · Kullanımdan önce bağlantıyı test edin"
            geminiStatusLabel.textColor = .systemGreen
        }

        let assemblyKey = assemblyAIKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if assemblyKey.isEmpty {
            assemblyAIStatusLabel.stringValue = "🟡 API anahtarı girilmedi"
            assemblyAIStatusLabel.textColor = .systemOrange
        } else {
            assemblyAIStatusLabel.stringValue = "🟢 API anahtarı girildi · Kullanımdan önce bağlantıyı test edin"
            assemblyAIStatusLabel.textColor = .systemGreen
        }

        let groqKey = groqKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if groqKey.isEmpty {
            groqStatusLabel.stringValue = "🟡 API anahtarı girilmedi"
            groqStatusLabel.textColor = .systemOrange
        } else {
            groqStatusLabel.stringValue = "🟢 API anahtarı girildi · Kullanımdan önce bağlantıyı test edin"
            groqStatusLabel.textColor = .systemGreen
        }

        let qwenID = selectedQwenModelID
        let qwenName = QwenASRTranscriber.displayName(for: qwenID)
        if QwenASRTranscriber.isInstalled(model: qwenID) {
            switch Transcriber.shared.qwenASREngineState {
            case .ready:
                qwenStatusLabel?.stringValue = "🟢 Hazır · ANE'de yüklü (\(qwenName) · Türkçe + İngilizce)"
                qwenStatusLabel?.textColor = .systemGreen
            case .loading:
                qwenStatusLabel?.stringValue = "🟡 Yükleniyor (\(qwenName) · CoreML ANE…)"
                qwenStatusLabel?.textColor = .systemOrange
            case .idle:
                qwenStatusLabel?.stringValue = "🟢 Kurulu (\(qwenName) · Türkçe + İngilizce)"
                qwenStatusLabel?.textColor = .systemGreen
            case .failed(let message):
                qwenStatusLabel?.stringValue = "🔴 Yükleme hatası: \(message)"
                qwenStatusLabel?.textColor = .systemRed
            }
        } else {
            let script = (QwenASRTranscriber.effectiveModelID(qwenID) == QwenASRTranscriber.fastModelID)
                ? "./scripts/setup-qwen-asr-0.6b-ane.sh"
                : "./scripts/setup-qwen-asr-ane.sh"
            qwenStatusLabel?.stringValue = "🟡 Kurulu değil · \(script) çalıştırın"
            qwenStatusLabel?.textColor = .systemOrange
        }
    }

    private func updateSystemPromptVisibility() {
        let supportsPrompt = TranscriptionProviderRegistry.supports(.initialPrompt, providerID: selectedProviderID)
        let geminiIdx = max(0, geminiModelPopUp.indexOfSelectedItem)
        let modelId = (geminiIdx < geminiModelOptions.count)
            ? geminiModelOptions[geminiIdx].id
            : AppConfig.defaultConfig.gemini_model

        // Sağlayıcı istem desteklemeli VE seçili model bunu kabul etmeli
        // (ör. saf ses "transcribe" modelleri system_instruction almaz).
        let isSupported = supportsPrompt && ConfigManager.supportsSystemPrompt(model: modelId)

        geminiPromptPresetPopUp.isHidden = !isSupported
        geminiPromptScrollView.isHidden = !isSupported
        promptNoteLabel.isHidden = !isSupported
        promptUnsupportedLabel.isHidden = isSupported

        if isSupported {
            promptSectionLabel.textColor = .labelColor
        } else {
            promptSectionLabel.textColor = .secondaryLabelColor
        }
    }

    private var selectedGeminiModelID: String {
        let index = geminiModelPopUp?.indexOfSelectedItem ?? -1
        guard index >= 0, index < geminiModelOptions.count else {
            return AppConfig.defaultConfig.gemini_model
        }
        return geminiModelOptions[index].id
    }

    @objc private func geminiModelChanged(_ sender: NSPopUpButton) {
        updateSystemPromptVisibility()
        autoSave()
    }

    @objc private func refreshGeminiModelsClicked() {
        let key = geminiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            geminiStatusLabel.stringValue = "⚠️ Önce Gemini API anahtarını girin."
            geminiStatusLabel.textColor = .systemOrange
            SoundManager.shared.playCancel()
            return
        }

        let selectedID = selectedGeminiModelID
        geminiStatusLabel.stringValue = "⏳ Transkripsiyon modelleri webden kontrol ediliyor..."
        geminiStatusLabel.textColor = .systemBlue

        GeminiModelCatalog.fetch(apiKey: key) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(var models):
                    if !models.contains(where: { $0.id == selectedID }),
                       let known = ConfigManager.availableGeminiModels.first(where: { $0.id == selectedID }) {
                        models.append(known)
                    }
                    guard !models.isEmpty else {
                        self.geminiStatusLabel.stringValue = "⚠️ Erişilebilir transkripsiyon modeli bulunamadı."
                        self.geminiStatusLabel.textColor = .systemOrange
                        return
                    }
                    self.geminiModelOptions = models
                    self.geminiModelPopUp.removeAllItems()
                    for model in models {
                        self.geminiModelPopUp.addItem(withTitle: model.name)
                    }
                    if let index = models.firstIndex(where: { $0.id == selectedID }) {
                        self.geminiModelPopUp.selectItem(at: index)
                    } else {
                        self.geminiModelPopUp.selectItem(at: 0)
                    }
                    self.updateSystemPromptVisibility()
                    let liveCount = models.filter { ConfigManager.isGeminiLiveModel($0.id) }.count
                    self.geminiStatusLabel.stringValue = "🟢 Web listesi güncel · \(models.count) transkripsiyon modeli (\(liveCount) canlı)"
                    self.geminiStatusLabel.textColor = .systemGreen
                    SoundManager.shared.playSuccess()
                case .failure(let error):
                    let detail: String
                    if let catalogError = error as? GeminiModelCatalogError {
                        switch catalogError {
                        case .httpStatus(let code): detail = "HTTP \(code)"
                        default: detail = "Bağlantı kurulamadı"
                        }
                    } else {
                        detail = "Bağlantı kurulamadı"
                    }
                    self.geminiStatusLabel.stringValue = "⚠️ Web modeli alınamadı (\(detail)); yerleşik liste kullanılacak."
                    self.geminiStatusLabel.textColor = .systemOrange
                    SoundManager.shared.playCancel()
                }
            }
        }
    }

    @objc private func groqModelChanged(_ sender: NSPopUpButton) {
        updateSystemPromptVisibility()
        autoSave()
    }

    private var selectedTinyASRPackID: String {
        if let id = tinyASRPackPopUp?.selectedItem?.representedObject as? String, !id.isEmpty {
            return id
        }
        return TinyASRTranscriber.defaultPackID
    }

    private func populateTinyASRPackPopUp(selecting packID: String? = nil) {
        guard let popUp = tinyASRPackPopUp else { return }
        let targetID = packID ?? (popUp.selectedItem?.representedObject as? String)
            ?? TinyASRTranscriber.preferredPack(for: ConfigManager.shared.config.language).id
        popUp.removeAllItems()
        for pack in TinyASRTranscriber.allPacks {
            let installed = TinyASRTranscriber.isPackInstalled(pack.id)
            let prefix = installed ? "✓ " : "⬇️ "
            popUp.addItem(withTitle: "\(prefix)\(pack.displayName)")
            popUp.lastItem?.representedObject = pack.id
        }
        if let idx = popUp.itemArray.firstIndex(where: { ($0.representedObject as? String) == targetID }) {
            popUp.selectItem(at: idx)
        } else {
            popUp.selectItem(at: 0)
        }
    }

    private func refreshTinyASRStatusUI(selectPackForCurrentLanguage: Bool) {
        guard tinyASRStatusLabel != nil else { return }
        let cfgLang = ConfigManager.shared.config.language
        let targetPackID = selectPackForCurrentLanguage
            ? TinyASRTranscriber.preferredPack(for: cfgLang).id
            : nil
        populateTinyASRPackPopUp(selecting: targetPackID)

        let selectedID = selectedTinyASRPackID
        let selectedInstalled = TinyASRTranscriber.isPackInstalled(selectedID)
        let installedPacks = TinyASRTranscriber.installedPacks()
        let vadOK = TinyASRTranscriber.isVADInstalled()

        if !tinyASRIsDownloading {
            tinyASRDownloadButton?.isEnabled = !selectedInstalled
            tinyASRDownloadButton?.title = selectedInstalled ? "Kurulu ✓" : "İndir / Kur"
            tinyASRProgressBar?.isHidden = true
            tinyASRProgressLabel?.isHidden = true
        }

        if tinyASRIsDownloading {
            return
        }

        if vadOK && !installedPacks.isEmpty {
            let packList = installedPacks.map(\.id).joined(separator: ", ")
            let lidTag = TinyASRTranscriber.isLIDInstalled() ? " · Oto-Dil ✓" : ""
            switch Transcriber.shared.tinyASREngineState {
            case .ready(let loadedID):
                tinyASRStatusLabel.stringValue = "🟢 Hazır (\(loadedID) yüklü · Kurulu: \(packList)\(lidTag))"
                tinyASRStatusLabel.textColor = .systemGreen
            case .loading:
                tinyASRStatusLabel.stringValue = "🟡 Yükleniyor (TinyASR · \(packList))..."
                tinyASRStatusLabel.textColor = .systemOrange
            case .downloading(let progress, let label):
                tinyASRStatusLabel.stringValue = "⬇️ \(label)"
                tinyASRStatusLabel.textColor = .systemBlue
                tinyASRProgressBar?.isHidden = false
                tinyASRProgressBar?.doubleValue = progress * 100
                tinyASRProgressLabel?.isHidden = false
                tinyASRProgressLabel?.stringValue = "%\(Int((progress * 100).rounded()))"
            case .failed(let message):
                tinyASRStatusLabel.stringValue = "🔴 Hata: \(message)"
                tinyASRStatusLabel.textColor = .systemRed
            case .idle:
                tinyASRStatusLabel.stringValue = "🟢 Kurulu (\(packList)\(lidTag))"
                tinyASRStatusLabel.textColor = .systemGreen
            }
        } else {
            tinyASRStatusLabel.stringValue = "🟡 Kurulu değil · '\(selectedID)' paketini indirmek için İndir / Kur'a basın"
            tinyASRStatusLabel.textColor = .systemOrange
        }
    }

    @objc private func tinyASRPackPopUpChanged(_ sender: NSPopUpButton) {
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: false)
    }

    @objc private func downloadTinyASRPackClicked() {
        let packID = selectedTinyASRPackID
        guard !tinyASRIsDownloading else { return }
        tinyASRIsDownloading = true
        tinyASRDownloadButton.isEnabled = false
        tinyASRDownloadButton.title = "İndiriliyor..."
        tinyASRProgressBar.isHidden = false
        tinyASRProgressBar.doubleValue = 0
        tinyASRProgressLabel.isHidden = false
        tinyASRProgressLabel.stringValue = "%0"
        tinyASRStatusLabel.stringValue = "⬇️ HuggingFace'ten indiriliyor (\(packID))..."
        tinyASRStatusLabel.textColor = .systemBlue

        Transcriber.shared.downloadTinyASRPack(
            packID: packID,
            onProgress: { [weak self] progress, label in
                guard let self else { return }
                self.tinyASRProgressBar.doubleValue = progress * 100
                self.tinyASRProgressLabel.stringValue = "%\(Int((progress * 100).rounded()))"
                self.tinyASRStatusLabel.stringValue = "⬇️ \(label)"
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.tinyASRIsDownloading = false
                self.tinyASRProgressBar.isHidden = true
                self.tinyASRProgressLabel.isHidden = true
                switch result {
                case .success:
                    self.refreshTinyASRStatusUI(selectPackForCurrentLanguage: false)
                    self.updateProviderNote(for: self.selectedProviderID)
                    self.onConfigUpdated?()
                case .failure(let error):
                    self.tinyASRStatusLabel.stringValue = "🔴 İndirme hatası: \(error.localizedDescription)"
                    self.tinyASRStatusLabel.textColor = .systemRed
                    self.tinyASRDownloadButton.isEnabled = true
                    self.tinyASRDownloadButton.title = "Tekrar Dene"
                }
            }
        )
    }

    @objc private func useSelectedTinyASRPackLanguageClicked() {
        guard let pack = TinyASRTranscriber.pack(forID: selectedTinyASRPackID),
              let primaryLang = pack.languages.first else { return }
        languageField.stringValue = primaryLang
        syncSpokenLanguagePopUp(with: primaryLang)
        autoSave()
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: false)
        updateProviderNote(for: selectedProviderID)
    }

    private var selectedQwenModelID: String {
        if let id = qwenModelPopUp?.selectedItem?.representedObject as? String, !id.isEmpty {
            return id
        }
        return QwenASRTranscriber.defaultModel
    }

    @objc private func qwenModelChanged(_ sender: NSPopUpButton) {
        // TinyASR dil paketi görünümünü aktif dile hizala
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: true)

        updateProviderStatusLabels()
        updateProviderNote(for: selectedProviderID)
        autoSave()
    }

    @objc private func promptPresetChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        if idx >= 0 && idx < promptPresets.count - 1 {
            geminiPromptTextView.string = promptPresets[idx].prompt
        }
        autoSave()
    }

    private func refreshSelectableProviders() {
        let providers = TranscriptionProviderRegistry.selectable(sedaInstalled: sedaInstallationCheck())
        guard providers != selectableProviders else { return }
        selectableProviders = providers
        providerSegmentedControl.segmentCount = providers.count
        for (index, provider) in providers.enumerated() {
            providerSegmentedControl.setLabel(Self.providerSegmentTitle(for: provider), forSegment: index)
        }
    }

    /// Segment indeksini görünür sağlayıcılar üzerinden çözer.
    /// Kurulumu kaldırılmış bir sağlayıcı seçiliyse hiçbir segment seçilmez.
    private func providerSegmentIndex(for providerID: String) -> Int {
        let normalized = TranscriptionProviderRegistry.normalize(providerID)
        return selectableProviders.firstIndex { $0.id == normalized } ?? -1
    }

    @objc private func providerSegmentedChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard index >= 0, index < selectableProviders.count else { return }

        let provider = selectableProviders[index].id
        if provider == "seda" && !sedaInstallationCheck() {
            refreshSelectableProviders()
            let selected = TranscriptionProviderRegistry.normalize(ConfigManager.shared.config.provider)
            sender.selectedSegment = providerSegmentIndex(for: selected)
            updateProviderNote(for: selected)
            return
        }
        if let registryIndex = TranscriptionProviderRegistry.all.firstIndex(where: { $0.id == provider }) {
            providerPopUp.selectItem(at: registryIndex)
        }
        if provider == "seda" { languageField.stringValue = "tr" }
        updateProviderNote(for: provider)
        // TinyASR dil paketi görünümünü aktif dile hizala
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: true)

        updateProviderStatusLabels()
        updateSystemPromptVisibility()
        autoSave()
        // autoSave provider bilgisini ConfigManager'a yazdıktan sonra izin
        // sekmesinin "gerekli / gerekli değil" durumunu yeni sağlayıcıya göre yenile.
        refreshPermissionStatuses()
    }

    // =========================================================================
    // TAB: Gelişmiş & Kısayollar (Auto-Submit, App Profiles, Voice Snippets, Sound Themes)
    // =========================================================================
    private func buildTabAdvancedView() -> NSView {
        let container = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 650, height: 815))

        // 1. Otomatik Gönderim (Auto-Submit / Enter)
        let autoSubmitLabel = createSectionLabel(text: "Otomatik Gönderim", y: 16)
        container.addSubview(autoSubmitLabel)

        autoSubmitCheckbox = NSButton(
            checkboxWithTitle: "Dikte bitince otomatik gönder (Auto-Submit / Enter)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        autoSubmitCheckbox.frame = NSRect(x: 175, y: 14, width: 440, height: 18)
        container.addSubview(autoSubmitCheckbox)

        let keyLabel = NSTextField(labelWithString: "Gönderim Tuşu:")
        keyLabel.frame = NSRect(x: 175, y: 38, width: 95, height: 20)
        keyLabel.font = NSFont.systemFont(ofSize: 11)
        container.addSubview(keyLabel)

        autoSubmitKeyPopUp = NSPopUpButton(frame: NSRect(x: 270, y: 34, width: 220, height: 26), pullsDown: false)
        autoSubmitKeyPopUp.addItem(withTitle: "Return / Enter (⏎)")
        autoSubmitKeyPopUp.addItem(withTitle: "Command + Return (⌘⏎)")
        autoSubmitKeyPopUp.addItem(withTitle: "Shift + Return (⇧⏎)")
        autoSubmitKeyPopUp.addItem(withTitle: "Tab (⇥)")
        autoSubmitKeyPopUp.target = self
        autoSubmitKeyPopUp.action = #selector(autoSubmitKeyChanged(_:))
        container.addSubview(autoSubmitKeyPopUp)

        let autoSubmitNote = createNoteLabel(
            text: "ChatGPT, Cursor, Slack veya Terminal'de dikte yapıştırıldığı an mesajı/komutu el değmeden doğrudan gönderir.",
            y: 62
        )
        container.addSubview(autoSubmitNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 88))

        // 2. Uygulama Profilleri (App Profiles)
        let profileLabel = createSectionLabel(text: "Uygulama Profili", y: 100)
        container.addSubview(profileLabel)

        appProfilesCheckbox = NSButton(
            checkboxWithTitle: "Hedef uygulamaya göre akıllı biçimlendir (App Profiles)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        appProfilesCheckbox.frame = NSRect(x: 175, y: 98, width: 440, height: 18)
        container.addSubview(appProfilesCheckbox)

        let profileNote = createNoteLabel(
            text: "Terminal ve IDE'lerde küçük harf ve noktasız komut satırı stili; WhatsApp/Slack'te doğal sohbet; Mail/Docs'ta tam resmi imla kuralları uygular.",
            y: 122
        )
        container.addSubview(profileNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 148))

        // 3. Ses Temaları & Ses Seviyesi (Sound Themes)
        let soundThemeLabel = createSectionLabel(text: "Ses Teması & Efekt", y: 160)
        container.addSubview(soundThemeLabel)

        soundThemePopUp = NSPopUpButton(frame: NSRect(x: 175, y: 156, width: 220, height: 26), pullsDown: false)
        soundThemePopUp.addItem(withTitle: "Modern (Dijital Chirp)")
        soundThemePopUp.addItem(withTitle: "Zarif / Subtle (Yumuşak Akustik)")
        soundThemePopUp.addItem(withTitle: "Taktil (Mekanik Klik Sesi)")
        soundThemePopUp.addItem(withTitle: "Melodik / Chimes (Majör Çanlar)")
        soundThemePopUp.target = self
        soundThemePopUp.action = #selector(soundThemeChanged(_:))
        container.addSubview(soundThemePopUp)

        testSoundButton = NSButton(frame: NSRect(x: 405, y: 155, width: 100, height: 28))
        testSoundButton.title = "Sesi Dene"
        testSoundButton.bezelStyle = .rounded
        testSoundButton.target = self
        testSoundButton.action = #selector(testSoundButtonClicked)
        container.addSubview(testSoundButton)

        let volLabel = NSTextField(labelWithString: "Ses Düzeyi:")
        volLabel.frame = NSRect(x: 175, y: 190, width: 80, height: 20)
        volLabel.font = NSFont.systemFont(ofSize: 11)
        container.addSubview(volLabel)

        soundVolumeSlider = NSSlider(value: 0.8, minValue: 0.0, maxValue: 1.0, target: self, action: #selector(soundVolumeSliderChanged(_:)))
        soundVolumeSlider.frame = NSRect(x: 255, y: 188, width: 200, height: 22)
        container.addSubview(soundVolumeSlider)

        soundVolumeLabel = NSTextField(labelWithString: "Ses: %80")
        soundVolumeLabel.frame = NSRect(x: 465, y: 190, width: 80, height: 20)
        soundVolumeLabel.font = NSFont.systemFont(ofSize: 11)
        soundVolumeLabel.textColor = .secondaryLabelColor
        container.addSubview(soundVolumeLabel)

        // Ayırıcı
        container.addSubview(createSeparator(y: 218))

        // 4. Sesli Kısayollar ve Metin Genişletici (Voice Snippets)
        let snippetsLabel = createSectionLabel(text: "Sesli Kısayollar", y: 230)
        container.addSubview(snippetsLabel)

        let snippetsDesc = NSTextField(labelWithString: "Her satıra 'Tetikleyici = Genişletilmiş Metin' formatında yazın:")
        snippetsDesc.frame = NSRect(x: 175, y: 228, width: 330, height: 18)
        snippetsDesc.font = NSFont.systemFont(ofSize: 11)
        snippetsDesc.textColor = .secondaryLabelColor
        container.addSubview(snippetsDesc)

        let insertSampleBtn = NSButton(frame: NSRect(x: 510, y: 224, width: 105, height: 24))
        insertSampleBtn.title = "+ Örnek Ekle"
        insertSampleBtn.bezelStyle = .rounded
        insertSampleBtn.font = NSFont.systemFont(ofSize: 11)
        insertSampleBtn.target = self
        insertSampleBtn.action = #selector(insertSampleSnippetsClicked)
        container.addSubview(insertSampleBtn)

        voiceSnippetsScrollView = NSScrollView(frame: NSRect(x: 175, y: 252, width: 440, height: 95))
        voiceSnippetsScrollView.hasVerticalScroller = true
        voiceSnippetsScrollView.borderType = .bezelBorder
        voiceSnippetsScrollView.autohidesScrollers = true

        voiceSnippetsTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 95))
        voiceSnippetsTextView.minSize = NSSize(width: 0.0, height: 95)
        voiceSnippetsTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        voiceSnippetsTextView.isVerticallyResizable = true
        voiceSnippetsTextView.isHorizontallyResizable = false
        voiceSnippetsTextView.autoresizingMask = [.width]
        voiceSnippetsTextView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        voiceSnippetsTextView.delegate = self
        voiceSnippetsScrollView.documentView = voiceSnippetsTextView
        container.addSubview(voiceSnippetsScrollView)

        let snippetsExample = NSTextField(wrappingLabelWithString: "💡 Örnek: 'kısayol mail' dediğinizde 'ornek@sirket.com' yapıştırılır. Cümle içinde ('dosyayı kısayol mail adresime yolla') veya tek başına kullanılabilir.")
        snippetsExample.frame = NSRect(x: 175, y: 352, width: 440, height: 40)
        snippetsExample.font = NSFont.systemFont(ofSize: 11)
        snippetsExample.textColor = .secondaryLabelColor
        container.addSubview(snippetsExample)

        container.addSubview(createSeparator(y: 408))

        // 5. Pano davranışı
        let clipboardLabel = createSectionLabel(text: "Pano", y: 422)
        container.addSubview(clipboardLabel)

        restoreClipboardCheckbox = NSButton(
            checkboxWithTitle: "Dikte sonrası önceki panoyu geri yükle",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        restoreClipboardCheckbox.frame = NSRect(x: 175, y: 420, width: 440, height: 18)
        container.addSubview(restoreClipboardCheckbox)

        let clipboardNote = createNoteLabel(
            text: "Açıksa Voice Typing metni yapıştırdıktan kısa süre sonra eski pano içeriğini geri getirir. Pano yöneticisi kullanıyorsanız önerilir.",
            y: 444
        )
        container.addSubview(clipboardNote)

        repasteShortcutCheckbox = NSButton(
            checkboxWithTitle: "Son dikteyi yeniden yapıştırma kısayolu (⌥⇧V)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        repasteShortcutCheckbox.frame = NSRect(x: 175, y: 472, width: 440, height: 18)
        container.addSubview(repasteShortcutCheckbox)

        container.addSubview(createSeparator(y: 500))

        // 6. Gösterge Stili (HUD)
        let hudLabel = createSectionLabel(text: "Gösterge Stili", y: 514)
        container.addSubview(hudLabel)

        hudStylePopUp = NSPopUpButton(frame: NSRect(x: 175, y: 510, width: 285, height: 26), pullsDown: false)
        hudStylePopUp.addItem(withTitle: "Alt-ortada kapsül (varsayılan)")
        hudStylePopUp.addItem(withTitle: "MacBook çentiği · Dynamic Island")
        hudStylePopUp.addItem(withTitle: "Minimal · Sadece Dot Scope (Yazısız)")
        hudStylePopUp.target = self
        hudStylePopUp.action = #selector(hudStyleChanged(_:))
        container.addSubview(hudStylePopUp)

        hudPreviewButton = NSButton(frame: NSRect(x: 470, y: 509, width: 105, height: 28))
        hudPreviewButton.title = "Önizle"
        hudPreviewButton.bezelStyle = .rounded
        hudPreviewButton.target = self
        hudPreviewButton.action = #selector(previewHudClicked)
        container.addSubview(hudPreviewButton)

        let effectLabel = NSTextField(labelWithString: "İşleme Efekti:")
        effectLabel.frame = NSRect(x: 175, y: 548, width: 90, height: 20)
        effectLabel.font = NSFont.systemFont(ofSize: 11)
        container.addSubview(effectLabel)

        hudProcessingEffectPopUp = NSPopUpButton(frame: NSRect(x: 265, y: 544, width: 195, height: 26), pullsDown: false)
        hudProcessingEffectPopUp.addItem(withTitle: "Akış (Flow)")
        hudProcessingEffectPopUp.addItem(withTitle: "Nabız (Pulse)")
        hudProcessingEffectPopUp.addItem(withTitle: "Tarama (Sweep)")
        hudProcessingEffectPopUp.target = self
        hudProcessingEffectPopUp.action = #selector(hudProcessingEffectChanged(_:))
        container.addSubview(hudProcessingEffectPopUp)

        hudNotchNoteLabel = createNoteLabel(
            text: "Dynamic Island yalnızca çentikli MacBook ekranlarında görünür. Minimal ise alt-ortada yazısız GPU dot-scope kapsülü gösterir.",
            y: 576
        )
        container.addSubview(hudNotchNoteLabel)

        // Yazı boyutu ayarı KALDIRILDI: çentik modunda boyut otomatik
        // hesaplanır (sabit genişliğe sığdırma + okunabilirlik tabanı).
        // Etkisi olmayan bir kontrol göstermek yanıltıcı olurdu.
        let hudAutoNote = createNoteLabel(
            text: "Yazı boyutu otomatiktir: ada genişliği sabittir, uzun metin alt satırlara sarar ve yazı gerektiği kadar küçülür (okunabilirlik sınırına kadar).",
            y: 604
        )
        container.addSubview(hudAutoNote)

        container.addSubview(createSeparator(y: 646))

        // 7. Ek Tetikleyiciler
        let quickMicLabel = createSectionLabel(text: "Ek Tetikleyiciler", y: 662)
        container.addSubview(quickMicLabel)

        capsLockDictationCheckbox = NSButton(
            checkboxWithTitle: "Caps Lock ile eller serbest dikte (bas-konuş olmadan aç/kapat)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        capsLockDictationCheckbox.frame = NSRect(x: 175, y: 662, width: 440, height: 18)
        container.addSubview(capsLockDictationCheckbox)

        let mouseLabel = NSTextField(labelWithString: "Ek Fare Tuşu:")
        mouseLabel.frame = NSRect(x: 175, y: 690, width: 95, height: 20)
        mouseLabel.font = NSFont.systemFont(ofSize: 11)
        container.addSubview(mouseLabel)

        mouseTriggerPopUp = NSPopUpButton(frame: NSRect(x: 270, y: 686, width: 215, height: 26), pullsDown: false)
        mouseTriggerPopUp.addItem(withTitle: "Kapalı")
        mouseTriggerPopUp.addItem(withTitle: "Fare Yan Tuş 4 (Geri)")
        mouseTriggerPopUp.addItem(withTitle: "Fare Yan Tuş 5 (İleri)")
        mouseTriggerPopUp.target = self
        mouseTriggerPopUp.action = #selector(mouseTriggerChanged(_:))
        container.addSubview(mouseTriggerPopUp)

        let mouseNote = createNoteLabel(
            text: "Mikrofon her kayıt sonunda anında kapatılır; ses grafı hazır (prepared) tutularak düşük gecikmeyle başlar.",
            y: 718
        )
        container.addSubview(mouseNote)

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.documentView = container
        container.scroll(.zero)
        return scrollView
    }

    private func selectedMouseTriggerButton() -> Int {
        switch mouseTriggerPopUp.indexOfSelectedItem {
        case 1: return 3
        case 2: return 4
        default: return 0
        }
    }

    @objc private func mouseTriggerChanged(_ sender: NSPopUpButton) {
        let button = selectedMouseTriggerButton()
        ConfigManager.shared.update { $0.mouse_trigger_button = button }
    }

    private func selectedHudStyleString() -> String {
        switch hudStylePopUp.indexOfSelectedItem {
        case 1: return "notch"
        case 2: return "compact"
        default: return "pill"
        }
    }

    private func selectedProcessingEffectString() -> String {
        switch hudProcessingEffectPopUp.indexOfSelectedItem {
        case 1: return "pulse"
        case 2: return "sweep"
        default: return "flow"
        }
    }

    @objc private func hudStyleChanged(_ sender: NSPopUpButton) {
        let style = selectedHudStyleString()
        ConfigManager.shared.update { $0.hud_style = style }
        updateHudControls()
    }

    @objc private func hudProcessingEffectChanged(_ sender: NSPopUpButton) {
        let effect = selectedProcessingEffectString()
        ConfigManager.shared.update { $0.hud_processing_effect = effect }
    }

    @objc private func previewHudClicked() {
        RecordingHUD.shared.runDemoPreview()
    }

    /// Ada seçeneğini mevcut donanıma göre etkinleştirir/pasifleştirir.
    private func updateHudControls() {
        let hasNotch = RecordingHUD.notchedScreen() != nil
        let notchItem = hudStylePopUp.item(at: 1)
        notchItem?.isEnabled = hasNotch
        hudStylePopUp.item(at: 0)?.isEnabled = true
        hudStylePopUp.item(at: 2)?.isEnabled = true
        if !hasNotch {
            hudNotchNoteLabel.stringValue = "Bu ekranda çentik bulunamadı; Dynamic Island kullanılamaz."
        } else {
            hudNotchNoteLabel.stringValue = "Dynamic Island yalnızca çentikli MacBook ekranlarında görünür. Minimal ise alt-ortada yazısız GPU dot-scope kapsülü gösterir."
        }
    }

    @objc private func insertSampleSnippetsClicked() {
        let sample = "kısayol iban = TR33 0006 1005 1234 5678 90\nkısayol adres = Atatürk Bulvarı No: 42 Ankara"
        let current = voiceSnippetsTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty {
            voiceSnippetsTextView.string = "kısayol mail = ornek@sirket.com\n" + sample
        } else if !current.contains("kısayol iban") {
            voiceSnippetsTextView.string = current + "\n" + sample
        }
        autoSave()
    }

    @objc private func autoSubmitKeyChanged(_ sender: NSPopUpButton) {
        autoSave()
    }

    @objc private func soundThemeChanged(_ sender: NSPopUpButton) {
        autoSave()
    }

    @objc private func soundVolumeSliderChanged(_ sender: NSSlider) {
        soundVolumeLabel.stringValue = "Ses: \(Int(sender.doubleValue * 100))%"
        autoSave()
    }

    @objc private func testSoundButtonClicked() {
        let themeIdx = soundThemePopUp.indexOfSelectedItem
        let theme: String
        switch themeIdx {
        case 1: theme = "subtle"
        case 2: theme = "tactile"
        case 3: theme = "chimes"
        default: theme = "modern"
        }
        let vol = soundVolumeSlider.doubleValue
        SoundManager.shared.testSound(theme: theme, volume: vol)
    }

    // =========================================================================
    // TAB 3: Sistem & İzinler (Native macOS Two-Column Layout & Hardware Test)
    // =========================================================================
    private func buildTab3PermissionsView() -> NSView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let container = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 635, height: 648))
        scrollView.documentView = container

        // 1. MİKROFON İZNİ
        let micSectionLabel = createSectionLabel(text: "Mikrofon İzni", y: 20)
        container.addSubview(micSectionLabel)

        micStatusLabel = NSTextField(labelWithString: "🟢 Yetki Verildi (Aktif)")
        micStatusLabel.frame = NSRect(x: 175, y: 20, width: 275, height: 22)
        micStatusLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        micStatusLabel.textColor = .systemGreen
        container.addSubview(micStatusLabel)

        micActionButton = NSButton(frame: NSRect(x: 465, y: 17, width: 150, height: 28))
        micActionButton.title = "Sistem Ayarları"
        micActionButton.bezelStyle = .rounded
        micActionButton.target = self
        micActionButton.action = #selector(openMicSettingsClicked)
        container.addSubview(micActionButton)

        let micNote = createNoteLabel(text: "Ses kaydı ve yapay zeka ile deşifre için gereklidir.", y: 44)
        container.addSubview(micNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 72))

        // 2. KONUŞMA TANIMA İZNİ (Apple Speech)
        let speechSectionLabel = createSectionLabel(text: "Konuşma Tanıma", y: 86)
        container.addSubview(speechSectionLabel)

        speechStatusLabel = NSTextField(labelWithString: "🟢 Yetki Verildi (Aktif)")
        speechStatusLabel.frame = NSRect(x: 175, y: 86, width: 275, height: 22)
        speechStatusLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        speechStatusLabel.textColor = .systemGreen
        container.addSubview(speechStatusLabel)

        speechActionButton = NSButton(frame: NSRect(x: 465, y: 83, width: 150, height: 28))
        speechActionButton.title = "Sistem Ayarları"
        speechActionButton.bezelStyle = .rounded
        speechActionButton.target = self
        speechActionButton.action = #selector(openSpeechSettingsClicked)
        container.addSubview(speechActionButton)

        let speechNote = createNoteLabel(text: "Yalnızca Apple Speech için gereklidir; Seda-v0.2 bu izni kullanmaz.", y: 110)
        container.addSubview(speechNote)

        // Ayırıcı
        container.addSubview(createSeparator(y: 138))

        // 3. ERİŞİLEBİLİRLİK İZNİ
        let accSectionLabel = createSectionLabel(text: "Erişilebilirlik", y: 152)
        container.addSubview(accSectionLabel)

        accStatusLabel = NSTextField(labelWithString: "🟢 Yetki Verildi (Aktif)")
        accStatusLabel.frame = NSRect(x: 175, y: 152, width: 275, height: 22)
        accStatusLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        accStatusLabel.textColor = .systemGreen
        container.addSubview(accStatusLabel)

        accActionButton = NSButton(frame: NSRect(x: 465, y: 149, width: 150, height: 28))
        accActionButton.title = "Sistem Ayarları"
        accActionButton.bezelStyle = .rounded
        accActionButton.target = self
        accActionButton.action = #selector(openAccSettingsClicked)
        container.addSubview(accActionButton)

        let accNote = createNoteLabel(text: "Global kısayolu, aktif yazı alanını ve Cmd+V ile metin gönderimini kullanmak içindir; Mikrofon izninden ayrıdır.", y: 176)
        container.addSubview(accNote)

        // Canlı Algılama Göstergesi (Yalnızca izin beklenirken görünür)
        accProgressIndicator = NSProgressIndicator(frame: NSRect(x: 175, y: 204, width: 14, height: 14))
        accProgressIndicator.style = .spinning
        accProgressIndicator.controlSize = .small
        accProgressIndicator.isDisplayedWhenStopped = false
        container.addSubview(accProgressIndicator)

        accGuideLabel = NSTextField(labelWithString: "İzin kapsamı: global kısayolu algılama, odaklı alanı bulma ve deşifreyi hedef uygulamaya gönderme.")
        accGuideLabel.frame = NSRect(x: 195, y: 203, width: 420, height: 18)
        accGuideLabel.font = NSFont.systemFont(ofSize: 10.5)
        accGuideLabel.textColor = .secondaryLabelColor
        container.addSubview(accGuideLabel)

        // Ayırıcı
        container.addSubview(createSeparator(y: 222))

        // 4. MİKROFON DONANIM VE DEŞİFRE TESTİ
        let testSectionLabel = createSectionLabel(text: "Donanım Testi", y: 232)
        container.addSubview(testSectionLabel)

        testRecordButton = NSButton(frame: NSRect(x: 175, y: 229, width: 170, height: 28))
        testRecordButton.title = "2 Sn Test Kaydı Yap"
        testRecordButton.bezelStyle = .rounded
        testRecordButton.target = self
        testRecordButton.action = #selector(testRecordClicked)
        container.addSubview(testRecordButton)

        testStatusLabel = NSTextField(labelWithString: "Durum: Hazır (Butona basıp konuşun)")
        testStatusLabel.frame = NSRect(x: 355, y: 233, width: 260, height: 20)
        testStatusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        testStatusLabel.textColor = .secondaryLabelColor
        container.addSubview(testStatusLabel)

        let testNote = NSTextField(labelWithString: "Mikrofon ve seçili yapay zeka modelini 2 saniyelik sesle test edin.")
        testNote.frame = NSRect(x: 175, y: 260, width: 440, height: 18)
        testNote.font = NSFont.systemFont(ofSize: 11)
        testNote.textColor = .secondaryLabelColor
        container.addSubview(testNote)

        let resultContainer = NSBox(frame: NSRect(x: 175, y: 280, width: 440, height: 76))
        resultContainer.boxType = .custom
        resultContainer.isTransparent = false
        resultContainer.borderWidth = 1
        resultContainer.cornerRadius = 8
        resultContainer.borderColor = NSColor.separatorColor.withAlphaComponent(0.20)
        resultContainer.fillColor = NSColor.windowBackgroundColor.withAlphaComponent(0.40)
        resultContainer.titlePosition = .noTitle

        let resultFlipped = FlippedContentView(frame: resultContainer.bounds)
        testAudioResultLabel = NSTextField(wrappingLabelWithString: "Test butonuna bastıktan sonra konuşun; ses seviyesi ve model deşifresi burada görüntülenir.")
        testAudioResultLabel.frame = NSRect(x: 12, y: 8, width: 416, height: 60)
        testAudioResultLabel.font = NSFont.systemFont(ofSize: 11.5)
        testAudioResultLabel.textColor = .secondaryLabelColor
        testAudioResultLabel.maximumNumberOfLines = 4
        resultFlipped.addSubview(testAudioResultLabel)

        resultContainer.contentView = resultFlipped
        container.addSubview(resultContainer)

        // Ayırıcı
        container.addSubview(createSeparator(y: 364))

        // 5. MİKROFON KALİTESİ & KAZANÇ (DSP)
        let dspSectionLabel = createSectionLabel(text: "Mikrofon DSP", y: 376)
        container.addSubview(dspSectionLabel)

        micProcessingPopUp = NSPopUpButton(frame: NSRect(x: 175, y: 372, width: 440, height: 26), pullsDown: false)
        micProcessingPopUp.addItem(withTitle: "Standart: Düşük Gecikme + 80 Hz HPF (Önerilen · Müzikle Uyumlu)")
        micProcessingPopUp.lastItem?.representedObject = "auto"
        micProcessingPopUp.addItem(withTitle: "Apple Voice Processing (Yankı Giderme · Deneysel — Müziği Kekelettirebilir)")
        micProcessingPopUp.lastItem?.representedObject = "apple_voice_processing"
        micProcessingPopUp.addItem(withTitle: "Ham Mikrofon (Harici Ses Kartı / Stüdyo)")
        micProcessingPopUp.lastItem?.representedObject = "raw"
        micProcessingPopUp.target = self
        micProcessingPopUp.action = #selector(micProcessingModeChanged(_:))
        container.addSubview(micProcessingPopUp)

        highPassFilterCheckbox = NSButton(
            checkboxWithTitle: "80 Hz Alt-Ses / Fan & Masa Uğultusu Filtresi (Zero-Latency HPF)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        highPassFilterCheckbox.frame = NSRect(x: 175, y: 403, width: 440, height: 18)
        container.addSubview(highPassFilterCheckbox)

        neuralDenoiserCheckbox = NSButton(
            checkboxWithTitle: "Sinirsel Gürültü Temizleyici (CoreML · Kafe, Trafik, Fan & Klavye)",
            target: self,
            action: #selector(neuralDenoiserToggleChanged(_:))
        )
        neuralDenoiserCheckbox.frame = NSRect(x: 175, y: 425, width: 440, height: 18)
        container.addSubview(neuralDenoiserCheckbox)

        neuralDenoiserModelPopUp = NSPopUpButton(frame: NSRect(x: 193, y: 447, width: 422, height: 24), pullsDown: false)
        neuralDenoiserModelPopUp.controlSize = .small
        neuralDenoiserModelPopUp.font = NSFont.systemFont(ofSize: 11.5)
        neuralDenoiserModelPopUp.addItem(withTitle: "DPDFNet (fast-dpdfnet · Önerilen · Kafe, Trafik & Fan · ~1% CPU)")
        neuralDenoiserModelPopUp.lastItem?.representedObject = "dpdfnet"
        neuralDenoiserModelPopUp.addItem(withTitle: "GTCRN (Ultra Hafif · 520 KB · 16 ms Gecikme)")
        neuralDenoiserModelPopUp.lastItem?.representedObject = "gtcrn"
        neuralDenoiserModelPopUp.target = self
        neuralDenoiserModelPopUp.action = #selector(neuralDenoiserModelChanged(_:))
        container.addSubview(neuralDenoiserModelPopUp)

        neuralVADCheckbox = NSButton(
            checkboxWithTitle: "Sinirsel İnsan Sesi Algılama (CoreML Silero VAD · Gürültüde Doğru Tetik)",
            target: self,
            action: #selector(checkboxChanged(_:))
        )
        neuralVADCheckbox.frame = NSRect(x: 175, y: 478, width: 440, height: 18)
        container.addSubview(neuralVADCheckbox)

        let gainLabel = createSectionLabel(text: "Donanım Kazancı", y: 508)
        container.addSubview(gainLabel)

        micHardwareReadoutLabel = NSTextField(wrappingLabelWithString: "Mikrofon donanım bilgisi taranıyor...")
        micHardwareReadoutLabel.frame = NSRect(x: 175, y: 505, width: 280, height: 34)
        micHardwareReadoutLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        micHardwareReadoutLabel.textColor = .secondaryLabelColor
        micHardwareReadoutLabel.maximumNumberOfLines = 2
        micHardwareReadoutLabel.lineBreakMode = .byTruncatingMiddle
        container.addSubview(micHardwareReadoutLabel)

        optimizeMicGainButton = NSButton(frame: NSRect(x: 462, y: 506, width: 153, height: 28))
        optimizeMicGainButton.title = "Kazancı %75 Yap"
        optimizeMicGainButton.bezelStyle = .rounded
        optimizeMicGainButton.target = self
        optimizeMicGainButton.action = #selector(optimizeMicGainClicked)
        container.addSubview(optimizeMicGainButton)

        let dspNote = createNoteLabel(
            text: "Standart mod AUHAL + 80 Hz HPF + yerel CoreML (DPDFNet & Silero VAD) ile müziği bozmaz ve tamamen çevrimdışı çalışır.",
            y: 547
        )
        dspNote.frame = NSRect(x: 175, y: 547, width: 440, height: 32)
        container.addSubview(dspNote)

        let tipLabel = NSTextField(labelWithString: "💡 İzinler tamamlandığında Sistem Ayarları gizlenir; açık işleriniz sonlandırılmaz.")
        tipLabel.frame = NSRect(x: 175, y: 587, width: 440, height: 20)
        tipLabel.font = NSFont.systemFont(ofSize: 10.5)
        tipLabel.textColor = .tertiaryLabelColor
        container.addSubview(tipLabel)

        return scrollView
    }

    // =========================================================================
    // TAB 4: Hakkında (Centered Apple Showcase)
    // =========================================================================
    private func buildTab4AboutView() -> NSView {
        let container = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 650, height: 535))

        // 1. Ortalanmış Uygulama İkonu (64x64)
        let iconView = NSImageView(frame: NSRect(x: (650 - 64) / 2, y: 16, width: 64, height: 64))
        if let iconUrl = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") ??
                         Bundle.main.url(forResource: "AppIcon", withExtension: "icns", subdirectory: "VoiceTyping_VoiceTypingCore.bundle"),
           let img = NSImage(contentsOf: iconUrl) {
            iconView.image = img
        } else if #available(macOS 11.0, *), let img = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Voice Typing") {
            iconView.image = img
            iconView.contentTintColor = .systemBlue
        }
        iconView.imageScaling = .scaleProportionallyUpOrDown
        container.addSubview(iconView)

        // 2. Ortalanmış Başlık ve Sürüm
        let appTitle = NSTextField(labelWithString: "Voice Typing for macOS")
        appTitle.frame = NSRect(x: (650 - 450) / 2, y: 88, width: 450, height: 24)
        appTitle.font = NSFont.systemFont(ofSize: 17, weight: .bold)
        appTitle.alignment = .center
        container.addSubview(appTitle)

        let versionLabel = NSTextField(labelWithString: Self.aboutVersionText())
        versionLabel.frame = NSRect(x: (650 - 450) / 2, y: 114, width: 450, height: 18)
        versionLabel.font = NSFont.systemFont(ofSize: 11)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.alignment = .center
        container.addSubview(versionLabel)

        // 3. Ortalanmış Özellikler Kartı
        let featuresCard = NSBox(frame: NSRect(x: 45, y: 140, width: 560, height: 152))
        featuresCard.boxType = .custom
        featuresCard.cornerRadius = 8
        featuresCard.borderWidth = 1
        featuresCard.borderColor = NSColor.separatorColor.withAlphaComponent(0.22)
        featuresCard.fillColor = NSColor.windowBackgroundColor.withAlphaComponent(0.4)
        featuresCard.titlePosition = .noTitle

        let featuresContent = FlippedContentView(frame: featuresCard.bounds)
        let cardTitle = NSTextField(labelWithString: "✨ Öne Çıkan Özellikler")
        cardTitle.frame = NSRect(x: 16, y: 10, width: 528, height: 18)
        cardTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        cardTitle.textColor = .labelColor
        featuresContent.addSubview(cardTitle)

        let featureItems = [
            "• Konuşarak yazın; dikte kısayolunu kendiniz seçin.",
            "• İsteğe bağlı çevirili dikte için Sağ Option kullanın.",
            "• Apple Speech ile API anahtarı olmadan dikte yapın.",
            "• Seda ile Türkçe konuşmayı Mac'inizde işleyin.",
            "• Groq, Gemini ve AssemblyAI motorlarını seçin.",
            "• Panoyu koruyun ve kayıt sırasında arka plan sesini yönetin."
        ]
        let featuresText = NSTextField(wrappingLabelWithString: featureItems.joined(separator: "\n"))
        featuresText.frame = NSRect(x: 16, y: 32, width: 528, height: 112)
        featuresText.font = NSFont.systemFont(ofSize: 11.5)
        featuresText.textColor = .secondaryLabelColor
        featuresContent.addSubview(featuresText)
        featuresCard.contentView = featuresContent
        container.addSubview(featuresCard)

        // 4. Ortalanmış Hızlı Kullanım İpucu Kartı
        let tipCard = NSBox(frame: NSRect(x: 45, y: 304, width: 560, height: 72))
        tipCard.boxType = .custom
        tipCard.cornerRadius = 8
        tipCard.borderWidth = 1
        tipCard.borderColor = NSColor.separatorColor.withAlphaComponent(0.22)
        tipCard.fillColor = NSColor.windowBackgroundColor.withAlphaComponent(0.3)
        tipCard.titlePosition = .noTitle

        let tipContent = FlippedContentView(frame: tipCard.bounds)
        let tipTitle = NSTextField(labelWithString: "💡 Hızlı Kullanım İpucu:")
        tipTitle.frame = NSRect(x: 16, y: 8, width: 528, height: 18)
        tipTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        tipTitle.textColor = .systemBlue
        tipContent.addSubview(tipTitle)

        let tipText = NSTextField(wrappingLabelWithString: "Bir metin alanı seçin. Varsayılan ayarda Sağ Command (⌘) tuşuna basılı tutup konuşun ve bırakın. Çevirili dikteyi açtıysanız Sağ Option (⌥) kullanın.")
        tipText.frame = NSRect(x: 16, y: 28, width: 528, height: 36)
        tipText.font = NSFont.systemFont(ofSize: 11)
        tipText.textColor = .secondaryLabelColor
        tipContent.addSubview(tipText)
        tipCard.contentView = tipContent
        container.addSubview(tipCard)

        return container
    }

    // =========================================================================
    // YARDIMCI GÖRÜNÜM ÜRETİCİLERİ (Layout Helpers)
    // =========================================================================
    private func createSectionLabel(text: String, y: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: 32, y: y, width: 135, height: 20)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.alignment = .left
        label.textColor = .labelColor
        return label
    }

    private func createNoteLabel(text: String, y: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.frame = NSRect(x: 175, y: y, width: 440, height: 28)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func createSubCheckboxNote(text: String, y: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: 175, y: y, width: 440, height: 16)
        label.font = NSFont.systemFont(ofSize: 10.5)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func createSeparator(y: CGFloat) -> NSBox {
        let box = NSBox(frame: NSRect(x: 32, y: y, width: 586, height: 1))
        box.boxType = .separator
        return box
    }

    private func createSingleLineInputField(
        frame: NSRect,
        placeholder: String,
        isMonospaced: Bool = true,
        isSecure: Bool = false
    ) -> NSTextField {
        let textField: NSTextField
        if isSecure {
            textField = NSSecureTextField(frame: frame)
        } else {
            textField = NSTextField(frame: frame)
        }
        textField.placeholderString = placeholder
        if isMonospaced {
            textField.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        } else {
            textField.font = NSFont.systemFont(ofSize: 12)
        }
        textField.maximumNumberOfLines = 1
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byClipping
        if let cell = textField.cell as? NSTextFieldCell {
            cell.wraps = false
            cell.isScrollable = true
            cell.usesSingleLineMode = true
            cell.lineBreakMode = .byClipping
        }
        return textField
    }

    // =========================================================================
    // PENCERE AÇILIŞ VE KONUMLANDIRMA (True Screen Centering)
    // =========================================================================
    public override func showWindow(_ sender: Any?) {
        refreshPermissionStatuses()
        loadValues()

        super.showWindow(sender)

        // Ekranın tam ortasında (visibleFrame merkezinde) konumlandır
        if let window = window, let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let winFrame = window.frame
            let x = visible.origin.x + (visible.width - winFrame.width) / 2.0
            let y = visible.origin.y + (visible.height - winFrame.height) / 2.0
            window.setFrameOrigin(NSPoint(x: x, y: y))
        }

        window?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
        // Pencere ilk açıldığında metin kutularının otomatik seçilmesini (mavi odak çerçevesi ve metin vurgusu) önle
        DispatchQueue.main.async { [weak self] in
            self?.window?.makeFirstResponder(nil)
        }
        startPermissionPollTimer()
    }

    public func windowWillClose(_ notification: Notification) {
        autoSaveDebounceTimer?.invalidate()
        autoSaveDebounceTimer = nil
        statusResetTimer?.invalidate()
        statusResetTimer = nil
        stopTranslationDownloadPolling()
        AppleTranslationDownloadWindowController.cleanup()
        autoSave(showMessage: false)

        stopPermissionPollTimer()
        if isCapturingKey {
            stopCapturingKey(cancelled: true)
        }
        if isTestRecordingActive {
            isTestRecordingActive = false
            AudioRecorder.shared.stopAsync { _, _ in }
        }
    }

    private func startPermissionPollTimer() {
        stopPermissionPollTimer()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshPermissionStatuses()
        }
    }

    private func stopPermissionPollTimer() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    // =========================================================================
    // VERİ YÜKLEME VE SENKRONİZASYON
    // =========================================================================
    @objc public func refreshPermissionStatuses() {
        let wasMicAuthorized = lastKnownMicStatus
        let wasSpeechAuthorized = lastKnownSpeechStatus
        let wasAccAuthorized = lastKnownAccStatus
        let speechRequired = TranscriptionProviderRegistry
            .supports(.requiresSpeechPermission, providerID: ConfigManager.shared.config.provider)
        let mic = PermissionManager.shared.getMicrophoneStatus()
        micStatusLabel.stringValue = "\(mic.badge) \(mic.description)"
        switch mic.status {
        case .authorized:
            micStatusLabel.textColor = .systemGreen
            micActionButton?.title = "Sistem Ayarları"
            lastKnownMicStatus = true
        case .denied:
            micStatusLabel.textColor = .systemRed
            micActionButton?.title = "Sistem Ayarlarını Aç"
            lastKnownMicStatus = false
        case .notDetermined:
            micStatusLabel.textColor = .systemOrange
            micActionButton?.title = "İzin Ver"
            lastKnownMicStatus = false
        default:
            micStatusLabel.textColor = .systemOrange
            micActionButton?.title = "İzin Ver"
            lastKnownMicStatus = false
        }

        let speech = PermissionManager.shared.getSpeechRecognitionStatus()
        if !speechRequired {
            speechStatusLabel.stringValue = "⚪ Gerekli değil (Apple Speech seçili değil)"
            speechStatusLabel.textColor = .secondaryLabelColor
            speechActionButton?.title = "Apple Speech'i seç"
            speechActionButton?.isEnabled = false
            lastKnownSpeechStatus = true
        } else {
            speechStatusLabel.stringValue = "\(speech.badge) \(speech.description)"
            speechActionButton?.isEnabled = true
            switch speech.status {
            case .authorized:
                speechStatusLabel.textColor = .systemGreen
                speechActionButton?.title = "Sistem Ayarları"
                lastKnownSpeechStatus = true
            case .denied:
                speechStatusLabel.textColor = .systemRed
                speechActionButton?.title = "Sistem Ayarlarını Aç"
                lastKnownSpeechStatus = false
            case .notDetermined:
                speechStatusLabel.textColor = .systemOrange
                speechActionButton?.title = "İzin Ver"
                lastKnownSpeechStatus = false
            default:
                speechStatusLabel.textColor = .systemOrange
                speechActionButton?.title = "İzin Ver"
                lastKnownSpeechStatus = false
            }
        }

        let acc = PermissionManager.shared.getAccessibilityStatus()
        accStatusLabel.stringValue = "\(acc.badge) \(acc.description)"
        switch acc.status {
        case .authorized:
            accStatusLabel.textColor = .systemGreen
            accActionButton?.title = "Sistem Ayarları"
            accProgressIndicator?.stopAnimation(nil)
            if !lastKnownAccStatus && permissionPollTimer != nil {
                accGuideLabel?.stringValue = "✅ Yetki verildi! Voice Typing kullanıma hazır."
                accGuideLabel?.textColor = .systemGreen
            }
            lastKnownAccStatus = true
        case .denied:
            accStatusLabel.textColor = .systemRed
            accActionButton?.title = "Sistem Ayarlarını Aç"
            lastKnownAccStatus = false
        default:
            accStatusLabel.textColor = .systemOrange
            accActionButton?.title = "İzin Ver"
            lastKnownAccStatus = false
        }

        let allRequiredPermissionsGranted = mic.status == .authorized &&
            acc.status == .authorized &&
            (!speechRequired || speech.status == .authorized)
        let becameReady = permissionPollTimer != nil &&
            allRequiredPermissionsGranted &&
            (!wasMicAuthorized || !wasAccAuthorized || (speechRequired && !wasSpeechAuthorized))
        if becameReady {
            SoundManager.shared.playSuccess()
            PermissionManager.shared.closeSystemSettings()
        }
    }

    public func loadValues() {
        autoSaveDebounceTimer?.invalidate()
        autoSaveDebounceTimer = nil
        statusResetTimer?.invalidate()
        statusResetTimer = nil

        let cfg = ConfigManager.shared.config

        // Provider — görünür segmentler kurulum durumuna göre yenilenir.
        // Gizli yedek açılır menü, kayıt defterindeki tam sırayı korur.
        refreshSelectableProviders()
        let selectedProvider = TranscriptionProviderRegistry.normalize(cfg.provider)
        if let registryIndex = TranscriptionProviderRegistry.all.firstIndex(where: { $0.id == selectedProvider }) {
            providerPopUp.selectItem(at: registryIndex)
        }
        providerSegmentedControl.selectedSegment = providerSegmentIndex(for: selectedProvider)
        updateProviderNote(for: selectedProvider)

        // Groq
        groqKeyField.stringValue = cfg.groq_api_key
        if let idx = ConfigManager.availableGroqModels.firstIndex(where: { $0.id == cfg.groq_model }) {
            groqModelPopUp.selectItem(at: idx)
        } else {
            groqModelPopUp.selectItem(at: 0)
        }

        // AssemblyAI
        assemblyAIKeyField.stringValue = cfg.assemblyai_api_key
        if let idx = ConfigManager.availableAssemblyAIModels.firstIndex(where: { $0.id == cfg.assemblyai_model }) {
            assemblyAIModelPopUp.selectItem(at: idx)
        } else {
            assemblyAIModelPopUp.selectItem(at: 0)
        }

        // Gemini
        geminiKeyField.stringValue = cfg.gemini_api_key
        if let idx = geminiModelOptions.firstIndex(where: { $0.id == cfg.gemini_model }) {
            geminiModelPopUp.selectItem(at: idx)
        } else {
            geminiModelPopUp.selectItem(at: 0)
        }

        // Qwen3-ASR
        let qwenModel = QwenASRTranscriber.effectiveModel(cfg.qwen_model)
        if let qIdx = qwenModelPopUp?.itemArray.firstIndex(where: {
            ($0.representedObject as? String) == qwenModel
        }) {
            qwenModelPopUp.selectItem(at: qIdx)
        } else {
            qwenModelPopUp?.selectItem(at: 0)
        }

        // TinyASR dil paketi görünümünü aktif dile hizala
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: true)

        updateProviderStatusLabels()

        // Language
        languageField.stringValue = cfg.language
        syncSpokenLanguagePopUp(with: cfg.language)

        // Translation
        translationCheckbox.state = cfg.enable_translation ? .on : .off
        switch cfg.translation_target_language.lowercased() {
        case "de":
            targetLanguagePopUp.selectItem(at: 1)
        case "es":
            targetLanguagePopUp.selectItem(at: 2)
        case "fr":
            targetLanguagePopUp.selectItem(at: 3)
        case "nl":
            targetLanguagePopUp.selectItem(at: 4)
        default:
            targetLanguagePopUp.selectItem(at: 0) // "en"
        }
        let targetTransProv = cfg.translation_provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = translationProviderPopUp?.itemArray.firstIndex(where: {
            ($0.representedObject as? String)?.lowercased() == targetTransProv
        }) {
            translationProviderPopUp.selectItem(at: match)
        } else {
            translationProviderPopUp?.selectItem(at: 0)
        }
        refreshAppleTranslationStatus()

        // Trigger Key
        selectedTriggerKeyCode = cfg.trigger_key
        updateTriggerKeyUI()

        // Trigger Mode
        let modeIdx: Int
        switch cfg.trigger_mode.lowercased() {
        case "smart":
            modeIdx = 1
        case "toggle":
            modeIdx = 2
        default:
            modeIdx = 0
        }
        modePopUp.selectItem(at: modeIdx)
        modeSegmentedControl.selectedSegment = modeIdx
        updateModeInfoText(for: modeIdx)

        // Gemini Sistem İstemi (System Prompt)
        let currentPrompt = cfg.gemini_system_prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptToDisplay = currentPrompt.isEmpty ? AppConfig.defaultGeminiSystemPrompt : currentPrompt
        geminiPromptTextView.string = promptToDisplay
        if let matchIdx = promptPresets.firstIndex(where: { $0.prompt == promptToDisplay }) {
            geminiPromptPresetPopUp.selectItem(at: matchIdx)
        } else {
            geminiPromptPresetPopUp.selectItem(at: promptPresets.count - 1)
        }

        // Özel Sözlük
        customVocabField.stringValue = cfg.custom_vocabulary

        // Onay Kutuları
        hapticFeedbackCheckbox.state = cfg.haptic_feedback ? .on : .off
        removeFillerWordsCheckbox.state = cfg.remove_filler_words ? .on : .off
        saveHistoryCheckbox.state = cfg.save_history ? .on : .off
        playSoundsCheckbox.state = cfg.play_sounds ? .on : .off
        micBoostCheckbox.state = cfg.enable_microphone_boost ? .on : .off
        muteSystemAudioCheckbox.state = (cfg.pause_media_playback || cfg.mute_system_audio) ? .on : .off
        launchAtLoginCheckbox.state = LaunchAtLoginManager.shared.isEnabled ? .on : .off
        showDockIconCheckbox.state = cfg.show_dock_icon ? .on : .off
        onlyInTextFieldsCheckbox.state = cfg.only_in_text_fields ? .on : .off
        targetFocusPopUp.selectItem(at: cfg.restore_target_focus ? 0 : 1)

        // Arka Plan Ses Yönetimi
        switch cfg.background_audio_mode.lowercased() {
        case "ducking":
            backgroundAudioPopUp.selectItem(at: 0)
        case "pause":
            backgroundAudioPopUp.selectItem(at: 1)
        default:
            backgroundAudioPopUp.selectItem(at: 2)
        }

        // Gelişmiş: Auto-Submit
        autoSubmitCheckbox.state = cfg.enable_auto_submit ? .on : .off
        switch cfg.auto_submit_key.lowercased() {
        case "cmd_return", "cmd+return":
            autoSubmitKeyPopUp.selectItem(at: 1)
        case "shift_return", "shift+return":
            autoSubmitKeyPopUp.selectItem(at: 2)
        case "tab":
            autoSubmitKeyPopUp.selectItem(at: 3)
        default:
            autoSubmitKeyPopUp.selectItem(at: 0)
        }

        // Gelişmiş: App Profiles
        appProfilesCheckbox.state = cfg.enable_app_profiles ? .on : .off

        // Gelişmiş: Sound Theme & Volume
        switch cfg.sound_theme.lowercased() {
        case "subtle":
            soundThemePopUp.selectItem(at: 1)
        case "tactile":
            soundThemePopUp.selectItem(at: 2)
        case "chimes":
            soundThemePopUp.selectItem(at: 3)
        default:
            soundThemePopUp.selectItem(at: 0)
        }
        soundVolumeSlider.doubleValue = cfg.sound_volume
        soundVolumeLabel.stringValue = "Ses: \(Int(cfg.sound_volume * 100))%"

        // Gösterge stili ve efekt: yazı boyutu otomatik hesaplanır.
        switch HUDPlacement.resolve(cfg.hud_style) {
        case .notch: hudStylePopUp.selectItem(at: 1)
        case .compact: hudStylePopUp.selectItem(at: 2)
        case .pill: hudStylePopUp.selectItem(at: 0)
        }
        switch DotScopeProcessingStyle.resolve(cfg.hud_processing_effect) {
        case .pulse: hudProcessingEffectPopUp.selectItem(at: 1)
        case .sweep: hudProcessingEffectPopUp.selectItem(at: 2)
        case .flow: hudProcessingEffectPopUp.selectItem(at: 0)
        }
        updateHudControls()

        // Gelişmiş: Voice Snippets. Alanı örnek metinle doldurmak yerine boş
        // bırakıyoruz; böylece kullanıcı ayarlarda dolaşırken örnek bir snippet
        // istemeden etkinleşmez. Örnek için "+ Örnek Ekle" kullanılabilir.
        voiceSnippetsTextView.string = AppConfig.formatVoiceSnippets(cfg.voice_snippets)

        // Gelişmiş: Pano & Kısayol
        restoreClipboardCheckbox.state = cfg.restore_clipboard ? .on : .off
        repasteShortcutCheckbox.state = cfg.enable_repaste_shortcut ? .on : .off

        // Gelişmiş: Ek Tetikleyiciler
        capsLockDictationCheckbox.state = cfg.enable_caps_lock_dictation ? .on : .off
        switch cfg.mouse_trigger_button {
        case 3: mouseTriggerPopUp.selectItem(at: 1)
        case 4: mouseTriggerPopUp.selectItem(at: 2)
        default: mouseTriggerPopUp.selectItem(at: 0)
        }

        let micMode = MicrophoneProcessingMode.resolve(cfg.microphone_processing_mode).rawValue
        if let idx = (0..<micProcessingPopUp.numberOfItems).first(where: {
            (micProcessingPopUp.item(at: $0)?.representedObject as? String) == micMode
        }) {
            micProcessingPopUp.selectItem(at: idx)
        } else {
            micProcessingPopUp.selectItem(at: 0)
        }
        highPassFilterCheckbox.state = cfg.enable_high_pass_filter ? .on : .off
        neuralDenoiserCheckbox.state = cfg.enable_neural_denoiser ? .on : .off
        let denoiserModel = NeuralDenoiserModel.resolve(cfg.neural_denoiser_model).rawValue
        if let idx = (0..<neuralDenoiserModelPopUp.numberOfItems).first(where: {
            (neuralDenoiserModelPopUp.item(at: $0)?.representedObject as? String) == denoiserModel
        }) {
            neuralDenoiserModelPopUp.selectItem(at: idx)
        } else {
            neuralDenoiserModelPopUp.selectItem(at: 0)
        }
        neuralVADCheckbox.state = cfg.enable_neural_vad ? .on : .off
        updateMicProcessingControls()
        refreshMicHardwareReadout()

        updateSystemPromptVisibility()

        statusMessageLabel.stringValue = "Değişiklikler anında kaydedilir."
        statusMessageLabel.textColor = .secondaryLabelColor
        refreshPermissionStatuses()
    }

    // =========================================================================
    // KISAYOL TUŞU YAKALAMA (KEY CAPTURE)
    // =========================================================================
    @objc private func triggerKeyPopUpChanged(_ sender: NSPopUpButton) {
        let tag = sender.selectedTag()
        if tag == -1 {
            startCapturingKey()
        } else if tag > 0 {
            selectedTriggerKeyCode = tag
            updateTriggerKeyHint()
            autoSave()
        }
    }

    @objc private func recordKeyButtonClicked() {
        if isCapturingKey {
            stopCapturingKey(cancelled: true)
        } else {
            startCapturingKey()
        }
    }

    private func startCapturingKey() {
        guard !isCapturingKey else { return }
        isCapturingKey = true
        recordKeyButton.title = "Tuşa Basın (Esc)..."
        recordKeyButton.highlight(true)
        triggerKeyHintLabel.stringValue = "Klavyenizden herhangi bir tuşa basın..."
        triggerKeyHintLabel.textColor = .systemBlue

        keyCaptureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self = self, self.isCapturingKey else { return event }

            let code = Int(event.keyCode)

            if event.type == .keyDown && code == 53 {
                self.stopCapturingKey(cancelled: true)
                return nil
            }

            if event.type == .flagsChanged {
                let isMod = KeyListener.isModifier(keyCode: Int64(code))
                if isMod {
                    let isPressed = !event.modifierFlags.intersection([.command, .option, .control, .shift, .function, .capsLock]).isEmpty || (event.modifierFlags.rawValue & 0x0080207F) != 0
                    if isPressed {
                        self.stopCapturingKey(capturedKeyCode: code)
                        return nil
                    }
                }
            } else if event.type == .keyDown {
                if !event.isARepeat {
                    self.stopCapturingKey(capturedKeyCode: code)
                    return nil
                }
            }

            return event
        }
    }

    private func stopCapturingKey(capturedKeyCode: Int? = nil, cancelled: Bool = false) {
        if let monitor = keyCaptureMonitor {
            NSEvent.removeMonitor(monitor)
            keyCaptureMonitor = nil
        }
        isCapturingKey = false
        recordKeyButton.title = "Özel Tuş Yakala"
        recordKeyButton.highlight(false)

        if let code = capturedKeyCode, !cancelled {
            selectedTriggerKeyCode = code
            SoundManager.shared.playSuccess()
            updateTriggerKeyUI()
            autoSave()
        } else {
            updateTriggerKeyUI()
        }
    }

    private func updateTriggerKeyUI() {
        let standardKeyCodes = Set(TriggerKeyOption.standardKeys.map { $0.keyCode })
        if let menu = triggerKeyPopUp.menu {
            for item in menu.items where item.tag != -1 && !standardKeyCodes.contains(item.tag) {
                menu.removeItem(item)
            }
        }

        if let item = triggerKeyPopUp.itemArray.first(where: { $0.tag == selectedTriggerKeyCode }) {
            triggerKeyPopUp.select(item)
        } else {
            let title = "Özel: \(TriggerKeyOption.name(for: selectedTriggerKeyCode))"
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.tag = selectedTriggerKeyCode
            let insertIdx = max(0, triggerKeyPopUp.numberOfItems - 1)
            triggerKeyPopUp.menu?.insertItem(item, at: insertIdx)
            triggerKeyPopUp.select(item)
        }
        updateTriggerKeyHint()
    }

    private func updateTriggerKeyHint() {
        let name = TriggerKeyOption.name(for: selectedTriggerKeyCode)
        triggerKeyHintLabel.stringValue = "Aktif Kısayol: \(name)"
        triggerKeyHintLabel.textColor = .secondaryLabelColor
    }

    // =========================================================================
    // TEST EYLEMLERİ (BAĞLANTI & SES)
    // =========================================================================
    @objc private func testGroqConnectionClicked() {
        let key = groqKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            groqStatusLabel.stringValue = "⚠️ Lütfen önce Groq API anahtarını girin."
            groqStatusLabel.textColor = .systemOrange
            SoundManager.shared.playCancel()
            return
        }

        groqStatusLabel.stringValue = "⏳ Groq bağlantısı test ediliyor..."
        groqStatusLabel.textColor = .systemBlue

        Transcriber.shared.testGroqConnection(apiKey: key) { [weak self] success, message in
            DispatchQueue.main.async {
                self?.groqStatusLabel.stringValue = message
                self?.groqStatusLabel.textColor = success ? .systemGreen : .systemRed
                if success {
                    SoundManager.shared.playSuccess()
                } else {
                    SoundManager.shared.playCancel()
                }
            }
        }
    }

    @objc private func testAssemblyAIConnectionClicked() {
        let key = assemblyAIKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            assemblyAIStatusLabel.stringValue = "⚠️ Lütfen önce AssemblyAI API anahtarını girin."
            assemblyAIStatusLabel.textColor = .systemOrange
            SoundManager.shared.playCancel()
            return
        }

        assemblyAIStatusLabel.stringValue = "⏳ Dictation API anahtarı doğrulanıyor..."
        assemblyAIStatusLabel.textColor = .systemBlue

        Transcriber.shared.testAssemblyAIConnection(apiKey: key) { [weak self] success, message in
            DispatchQueue.main.async {
                self?.assemblyAIStatusLabel.stringValue = message
                self?.assemblyAIStatusLabel.textColor = success ? .systemGreen : .systemRed
                if success {
                    SoundManager.shared.playSuccess()
                } else {
                    SoundManager.shared.playCancel()
                }
            }
        }
    }

    @objc private func testGeminiConnectionClicked() {
        let key = geminiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            geminiStatusLabel.stringValue = "⚠️ Lütfen önce Gemini API anahtarını girin."
            geminiStatusLabel.textColor = .systemOrange
            SoundManager.shared.playCancel()
            return
        }

        geminiStatusLabel.stringValue = "⏳ Gemini bağlantısı test ediliyor..."
        geminiStatusLabel.textColor = .systemBlue

        Transcriber.shared.testGeminiConnection(apiKey: key) { [weak self] success, message in
            DispatchQueue.main.async {
                self?.geminiStatusLabel.stringValue = message
                self?.geminiStatusLabel.textColor = success ? .systemGreen : .systemRed
                if success {
                    SoundManager.shared.playSuccess()
                } else {
                    SoundManager.shared.playCancel()
                }
            }
        }
    }

    private func refreshAppleANEDiagnostics(selectCurrentConfigLocale: Bool = false) {
        let rawLang = (languageField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ConfigManager.shared.config.language
        AppleSpeechAnalyzerSupport.fetchDiagnostics(for: rawLang) { [weak self] diag in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastAppleDiagnostics = diag
                let activeHumanName = Self.turkishLanguageDisplayName(diag.activeLocale)
                if diag.activeLocaleInstalled {
                    self.appleStatusLabel.stringValue = "🟢 Hazır · \(activeHumanName) (Çevrimdışı, ücretsiz)"
                    self.appleStatusLabel.textColor = .systemGreen
                } else {
                    self.appleStatusLabel.stringValue = "🟡 \(activeHumanName) dil paketi indirilmeli"
                    self.appleStatusLabel.textColor = .systemOrange
                }

                // Açılır listedeki her dilin yanında sade kurulum simgesi göster
                let currentSelectedCode = self.appleLocalePopUp.selectedItem?.representedObject as? String
                for i in 0..<self.appleQuickLocales.count {
                    let q = self.appleQuickLocales[i]
                    let key = q.code.lowercased()
                    let isInst = diag.speechInstalled.contains(key) || diag.dictationInstalled.contains(key)
                    let icon = isInst ? "✅" : "⬇️"
                    self.appleLocalePopUp.item(at: i)?.title = "\(icon) \(q.name)"
                }

                if selectCurrentConfigLocale {
                    let activeKey = diag.activeLocale.lowercased()
                    if let idx = self.appleQuickLocales.firstIndex(where: { $0.code.lowercased() == activeKey }) {
                        self.appleLocalePopUp.selectItem(at: idx)
                    }
                } else if let cur = currentSelectedCode,
                          let idx = self.appleQuickLocales.firstIndex(where: { $0.code == cur }) {
                    self.appleLocalePopUp.selectItem(at: idx)
                }

                self.appleTechDetailLabel?.stringValue =
                    "Mac'inizde çevrimdışı çalışır · İnternet gerekmez · Ücretsiz\n" +
                    "Kurulu diller: \(diag.installedLocales.count) dil hazır (\(diag.supportedCount) dil destekleniyor)"
                self.appleTechDetailLabel?.toolTip =
                    "SpeechAnalyzer (\(diag.activeEngine)) · macOS \(diag.osVersionString) · UAF Slotları: \(diag.reservedLocales.count)/\(diag.maxReservedLocales)"

                self.updateAppleDownloadButtonTitle()
            }
        }
    }

    private func updateAppleDownloadButtonTitle() {
        guard let diag = lastAppleDiagnostics,
              let selCode = appleLocalePopUp?.selectedItem?.representedObject as? String else { return }
        let key = selCode.lowercased()
        let isInst = diag.speechInstalled.contains(key) || diag.dictationInstalled.contains(key)
        appleDownloadModelButton?.title = isInst ? "Doğrula ✓" : "İndir / Kur"
    }

    @objc private func appleLocalePopUpChanged(_ sender: NSPopUpButton) {
        updateAppleDownloadButtonTitle()
    }

    @objc private func useSelectedAppleLocaleClicked() {
        let idx = appleLocalePopUp.indexOfSelectedItem
        guard idx >= 0, idx < appleQuickLocales.count else { return }
        let chosen = appleQuickLocales[idx]
        ConfigManager.shared.update { $0.language = chosen.shortCode }
        languageField?.stringValue = chosen.shortCode
        syncSpokenLanguagePopUp(with: chosen.shortCode)
        Transcriber.shared.warmAppleSpeech(language: chosen.shortCode)
        SoundManager.shared.playSuccess()
        refreshAppleANEDiagnostics(selectCurrentConfigLocale: true)
        refreshAppleTranslationStatus()
    }

    @objc private func downloadAppleOfflineModelClicked() {
        let selectedCode = (appleLocalePopUp?.selectedItem?.representedObject as? String)
        let rawField = languageField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetLang = selectedCode ?? (rawField.isEmpty ? ConfigManager.shared.config.language : rawField)

        appleStatusLabel.stringValue = "⏳ \(targetLang) Apple ANE modeli indiriliyor / doğrulanıyor..."
        appleStatusLabel.textColor = .systemBlue
        appleDownloadModelButton?.isEnabled = false
        appleUseLocaleButton?.isEnabled = false
        appleDownloadProgressBar?.doubleValue = 5
        appleDownloadProgressBar?.isHidden = false
        appleDownloadProgressLabel?.stringValue = "Başlıyor..."
        appleDownloadProgressLabel?.isHidden = false

        AppleSpeechAnalyzerSupport.prewarmAndEnsureLocale(
            targetLang,
            onProgress: { [weak self] fraction, label in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.appleDownloadProgressBar?.doubleValue = max(2, min(100, fraction * 100.0))
                    self.appleDownloadProgressLabel?.stringValue = label
                }
            },
            completion: { [weak self] ok, msg in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.appleDownloadModelButton?.isEnabled = true
                    self.appleUseLocaleButton?.isEnabled = true
                    self.appleDownloadProgressBar?.doubleValue = ok ? 100 : 0
                    self.appleDownloadProgressLabel?.stringValue = ok ? "%100 ✓" : "Hata"
                    self.appleStatusLabel.stringValue = msg
                    self.appleStatusLabel.textColor = ok ? .systemGreen : .systemOrange
                    if ok {
                        SoundManager.shared.playSuccess()
                    } else {
                        SoundManager.shared.playCancel()
                    }
                    self.refreshAppleANEDiagnostics(selectCurrentConfigLocale: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                        self?.appleDownloadProgressBar?.isHidden = true
                        self?.appleDownloadProgressLabel?.isHidden = true
                    }
                }
            }
        )
    }

    @objc private func openGroqConsoleClicked() {
        if let url = URL(string: "https://console.groq.com/keys") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openGeminiConsoleClicked() {
        if let url = URL(string: "https://aistudio.google.com/app/apikey") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAssemblyAIConsoleClicked() {
        if let url = URL(string: "https://www.assemblyai.com/dashboard/api-keys") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func testRecordClicked() {
        guard !AudioRecorder.shared.isRecording, !AudioRecorder.shared.isStoppingRecording else {
            testStatusLabel.stringValue = "⚠️ Başka bir kayıt devam ediyor. Önce onu bitirin."
            testStatusLabel.textColor = .systemOrange
            return
        }

        testStatusLabel.stringValue = "🔴 2 saniyelik test kaydı yapılıyor, lütfen konuşun..."
        testStatusLabel.textColor = .systemRed
        testAudioResultLabel.stringValue = ""
        SoundManager.shared.playStart()

        let started = AudioRecorder.shared.start()
        guard started else {
            testStatusLabel.stringValue = "❌ Kayıt başlatılamadı (Mikrofon erişimini kontrol edin)."
            testStatusLabel.textColor = .systemRed
            SoundManager.shared.playCancel()
            return
        }

        testRecordButton.isEnabled = false
        testRecordButton.title = "Kaydediliyor..."
        isTestRecordingActive = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            guard self.isTestRecordingActive else {
                // Pencere kapatılırken test kaydı zaten durduruldu.
                self.testRecordButton.isEnabled = true
                self.testRecordButton.title = "2 Sn Test Kaydı Yap"
                self.testStatusLabel.stringValue = "⚠️ Test kaydı durduruldu (pencere kapatıldı)."
                self.testStatusLabel.textColor = .systemOrange
                return
            }
            self.isTestRecordingActive = false

            // Motor kapatma ve WAV finalizasyonu ana thread'i bloklamadan arka planda yapılır.
            AudioRecorder.shared.stopAsync { [weak self] data, dur in
                guard let self = self else { return }
                SoundManager.shared.playStop()
                self.testRecordButton.title = "Deşifre ediliyor..."

                guard let audioData = data, !audioData.isEmpty else {
                    self.testRecordButton.isEnabled = true
                    self.testRecordButton.title = "2 Sn Test Kaydı Yap"
                    self.testStatusLabel.stringValue = "⚠️ Ses yakalanamadı (Sessizlik veya mikrofon kapalı)."
                    self.testStatusLabel.textColor = .systemOrange
                    SoundManager.shared.playCancel()
                    return
                }

                self.testStatusLabel.stringValue = "⏳ Deşifre ediliyor (\(String(format: "%.1f", dur)) sn ses)..."
                self.testStatusLabel.textColor = .systemBlue

                var testConfig = ConfigManager.shared.config
                testConfig.provider = self.selectedProviderID
                testConfig.groq_api_key = self.groqKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                testConfig.gemini_api_key = self.geminiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

                let groqIdx = max(0, self.groqModelPopUp.indexOfSelectedItem)
                if groqIdx < ConfigManager.availableGroqModels.count {
                    testConfig.groq_model = ConfigManager.availableGroqModels[groqIdx].id
                } else {
                    testConfig.groq_model = "whisper-large-v3"
                }

                let geminiIdx = max(0, self.geminiModelPopUp.indexOfSelectedItem)
                if geminiIdx < geminiModelOptions.count {
                    testConfig.gemini_model = geminiModelOptions[geminiIdx].id
                } else {
                    testConfig.gemini_model = AppConfig.defaultConfig.gemini_model
                }
                testConfig.qwen_model = self.selectedQwenModelID

                let lang = self.languageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !lang.isEmpty { testConfig.language = lang }

                Transcriber.shared.transcribe(audioData: audioData, config: testConfig) { res in
                    DispatchQueue.main.async {
                        let recognizedText = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.testRecordButton.isEnabled = true
                        self.testRecordButton.title = "2 Sn Test Kaydı Yap"

                        if res.success && !recognizedText.isEmpty {
                            self.testStatusLabel.stringValue = "✅ Deşifre başarılı (\(String(format: "%.2f", res.latency)) sn - \(res.provider))"
                            self.testStatusLabel.textColor = .systemGreen
                            self.testAudioResultLabel.stringValue = "\"\(recognizedText)\""
                            SoundManager.shared.playSuccess()
                        } else if res.success || Transcriber.isNoSpeechMessage(res.error ?? "") {
                            self.testStatusLabel.stringValue = "⚠️ Ses algılanmadı. Lütfen test sırasında konuşun."
                            self.testStatusLabel.textColor = .systemOrange
                            self.testAudioResultLabel.stringValue = "Mikrofon çalışıyor olabilir; ancak deşifre edilecek konuşma bulunamadı."
                            SoundManager.shared.playCancel()
                        } else {
                            self.testStatusLabel.stringValue = "❌ Deşifre hatası (\(res.provider))"
                            self.testStatusLabel.textColor = .systemRed
                            self.testAudioResultLabel.stringValue = res.error ?? "Bilinmeyen hata"
                            SoundManager.shared.playCancel()
                        }
                    }
                }
            }
        }
    }

    // =========================================================================
    // SİSTEM AYARLARI BUTONLARI & KAYDET
    // =========================================================================
    @objc private func openMicSettingsClicked() {
        let mic = PermissionManager.shared.getMicrophoneStatus()
        if mic.status == .notDetermined {
            PermissionManager.shared.requestMicrophonePermission { [weak self] granted in
                self?.refreshPermissionStatuses()
                if granted {
                    SoundManager.shared.playSuccess()
                }
            }
        } else {
            PermissionManager.shared.openMicrophoneSettings()
        }
        startPermissionPollTimer()
    }

    @objc private func openSpeechSettingsClicked() {
        let speech = PermissionManager.shared.getSpeechRecognitionStatus()
        if speech.status == .notDetermined {
            PermissionManager.shared.requestSpeechRecognitionPermission { [weak self] granted in
                self?.refreshPermissionStatuses()
                if granted {
                    SoundManager.shared.playSuccess()
                }
            }
        } else {
            PermissionManager.shared.openSpeechRecognitionSettings()
        }
        startPermissionPollTimer()
    }

    @objc private func openAccSettingsClicked() {
        if !AXIsProcessTrusted() {
            accGuideLabel?.stringValue = "Sistem Ayarları açıldı. 'VoiceTyping' anahtarını açın... (Otomatik algılanıyor)"
            accGuideLabel?.textColor = .systemBlue
            accProgressIndicator?.startAnimation(nil)
            PermissionManager.shared.openAccessibilitySettings()
        } else {
            PermissionManager.shared.openAccessibilitySettings()
        }
        startPermissionPollTimer()
    }

    @objc private func closeClicked() {
        if isCapturingKey {
            stopCapturingKey(cancelled: true)
        }
        window?.close()
    }

    // =========================================================================
    // OTOMATİK KAYIT & METİN DELEGELERİ (Modeless Auto-Save & Debounce)
    // =========================================================================
    @objc private func micProcessingModeChanged(_ sender: NSPopUpButton) {
        updateMicProcessingControls()
        autoSave()
        if !AudioRecorder.shared.isRecording {
            AudioRecorder.shared.cleanTeardown()
            AudioRecorder.shared.warm()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refreshMicHardwareReadout()
        }
    }

    @objc private func neuralDenoiserToggleChanged(_ sender: NSButton) {
        updateMicProcessingControls()
        autoSave()
    }

    @objc private func neuralDenoiserModelChanged(_ sender: NSPopUpButton) {
        updateMicProcessingControls()
        autoSave()
        if !AudioRecorder.shared.isRecording {
            AudioRecorder.shared.warm()
        }
    }

    private func updateMicProcessingControls() {
        let selectedMode = (micProcessingPopUp?.selectedItem?.representedObject as? String) ?? "auto"
        let isRaw = (selectedMode == "raw")
        let isAuto = (selectedMode == "auto")
        let denoiserOn = (neuralDenoiserCheckbox?.state == .on)
        highPassFilterCheckbox?.isEnabled = !isRaw
        highPassFilterCheckbox?.toolTip = isRaw ? "Ham Mikrofon modunda 80 Hz HPF devre dışıdır." : nil
        neuralDenoiserCheckbox?.isEnabled = isAuto
        neuralDenoiserModelPopUp?.isEnabled = isAuto && denoiserOn
        if selectedMode == "raw" {
            neuralDenoiserCheckbox?.toolTip = "Ham Mikrofon modunda stüdyo sinyali korunur; sinirsel temizleyici devre dışıdır."
        } else if selectedMode == "apple_voice_processing" {
            neuralDenoiserCheckbox?.toolTip = "Apple Voice Processing zaten donanım gürültü bastırma uygular; çift işlemeyi önlemek için sinirsel temizleyici devre dışıdır."
        } else {
            neuralDenoiserCheckbox?.toolTip = "Yerel CoreML gürültü temizleyici: DPDFNet (fast-dpdfnet) kafe/trafik/fan seslerini güçlü temizler; GTCRN ultra hafiftir."
        }
        neuralDenoiserModelPopUp?.toolTip = "DPDFNet (2.4 MB, ~1% CPU): arka plan konuşması, trafik/korna ve fanda en yüksek netlik. GTCRN (520 KB): en düşük gecikme (16 ms)."
        neuralVADCheckbox?.toolTip = "CoreML Silero VAD v6: 32 ms karelerle insan sesini gürültüden ayırır ve tuş bırakma son-kuyruğunu akıllı yönetir."
    }

    @objc private func optimizeMicGainClicked() {
        let ok = AudioRecorder.shared.setDefaultInputHardwareGain(0.75)
        refreshMicHardwareReadout()
        if ok {
            SoundManager.shared.playSuccess()
        } else {
            SoundManager.shared.playCancel()
        }
    }

    private func refreshMicHardwareReadout() {
        guard let label = micHardwareReadoutLabel else { return }
        let info = AudioRecorder.shared.currentInputHardwareInfo()
        let srText: String
        if info.sampleRate > 0 {
            let kHz = info.sampleRate / 1000.0
            if abs(kHz.rounded() - kHz) < 0.05 {
                srText = "\(Int(kHz.rounded())) kHz"
            } else {
                srText = String(format: "%.1f kHz", kHz)
            }
        } else {
            srText = "?"
        }
        let gainText: String
        if let g = info.hardwareGainScalar {
            let pct = Int((g * 100.0).rounded())
            gainText = info.isGainCriticallyLow ? "%\(pct) (⚠️ Düşük)" : "%\(pct) (İyi)"
        } else {
            gainText = "Otomatik"
        }
        let selectedMode = MicrophoneProcessingMode.resolve(
            (micProcessingPopUp?.selectedItem?.representedObject as? String) ?? ConfigManager.shared.config.microphone_processing_mode
        )
        let vpText: String
        if info.voiceProcessingActive {
            vpText = "Apple VP Aktif"
        } else if selectedMode == .raw {
            vpText = "Ham Mod"
        } else if info.isBluetooth {
            vpText = "Bluetooth Modu"
        } else {
            vpText = "Standart"
        }
        label.stringValue = "\(info.name) · \(info.transportLabel) · \(srText)\nKazanç: \(gainText) · \(vpText)"
        if info.isGainCriticallyLow {
            label.textColor = .systemOrange
        } else {
            label.textColor = .secondaryLabelColor
        }
        optimizeMicGainButton?.isEnabled = info.hardwareGainScalar != nil
    }

    @objc private func checkboxChanged(_ sender: NSButton) {
        if sender === translationCheckbox {
            refreshAppleTranslationStatus()
        }
        autoSave()
    }

    public func controlTextDidChange(_ obj: Notification) {
        // TinyASR dil paketi görünümünü aktif dile hizala
        refreshTinyASRStatusUI(selectPackForCurrentLanguage: true)

        updateProviderStatusLabels()
        scheduleAutoSave()
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        autoSaveDebounceTimer?.invalidate()
        autoSaveDebounceTimer = nil
        autoSave()
        if (obj.object as? NSTextField) === languageField {
            refreshAppleTranslationStatus()
        }
    }

    public func textDidChange(_ notification: Notification) {
        scheduleAutoSave()
    }

    private func scheduleAutoSave() {
        autoSaveDebounceTimer?.invalidate()
        autoSaveDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            self?.autoSave()
        }
    }

    /// Segment denetiminde seçili sağlayıcının kimliği.
    /// Segment→kimlik eşlemesi tek yerde tutulur; daha önce iki ayrı switch
    /// birbiriyle tutarsızdı ve canlı test akışı AssemblyAI'yi yanlış
    /// sağlayıcıya eşliyordu.
    private var selectedProviderID: String {
        // Kurulumu sonradan kaldırılan seçimi sessizce başka sağlayıcıya çevirmeyin.
        TranscriptionProviderRegistry.selectedID(
            at: providerSegmentedControl.selectedSegment,
            in: selectableProviders,
            preserving: ConfigManager.shared.config.provider
        )
    }

    @objc public func autoSave(showMessage: Bool = true) {
        let selectedProvider = selectedProviderID

        let groqKey = groqKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let geminiKey = geminiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let assemblyAIKey = assemblyAIKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        let groqIdx = max(0, groqModelPopUp.indexOfSelectedItem)
        let groqModel = (groqIdx < ConfigManager.availableGroqModels.count)
            ? ConfigManager.availableGroqModels[groqIdx].id
            : "whisper-large-v3"

        let geminiIdx = max(0, geminiModelPopUp.indexOfSelectedItem)
        let geminiModel = (geminiIdx < geminiModelOptions.count)
            ? geminiModelOptions[geminiIdx].id
            : AppConfig.defaultConfig.gemini_model

        let assemblyIdx = max(0, assemblyAIModelPopUp.indexOfSelectedItem)
        let assemblyModel = (assemblyIdx < ConfigManager.availableAssemblyAIModels.count)
            ? ConfigManager.availableAssemblyAIModels[assemblyIdx].id
            : ConfigManager.defaultAssemblyAIModel

        let qwenModel = selectedQwenModelID

        let language = languageField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let enableTranslation = translationCheckbox.state == .on
        let targetLanguage = selectedTargetLanguageCode()
        let translationProvider = selectedTranslationProviderID()

        let modeStr: String
        switch modePopUp.indexOfSelectedItem {
        case 1: modeStr = "smart"
        case 2: modeStr = "toggle"
        default: modeStr = "hold"
        }

        let rawPrompt = geminiPromptTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let geminiPrompt = rawPrompt.isEmpty ? AppConfig.defaultGeminiSystemPrompt : rawPrompt

        let customVocab = customVocabField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let hapticOn = hapticFeedbackCheckbox.state == .on
        let removeFillerOn = removeFillerWordsCheckbox.state == .on
        let saveHistOn = saveHistoryCheckbox.state == .on
        let onlyInTextFieldsOn = onlyInTextFieldsCheckbox.state == .on
        let restoreTargetFocus = targetFocusPopUp.indexOfSelectedItem == 0

        let playSounds = playSoundsCheckbox.state == .on
        let micBoostOn = micBoostCheckbox.state == .on
        let launchLogin = launchAtLoginCheckbox.state == .on
        let showDock = showDockIconCheckbox.state == .on
        let triggerKey = selectedTriggerKeyCode

        let bgAudioIdx = backgroundAudioPopUp.indexOfSelectedItem
        let bgAudioMode: String
        switch bgAudioIdx {
        case 0: bgAudioMode = "ducking"
        case 1: bgAudioMode = "pause"
        default: bgAudioMode = "none"
        }

        // Gelişmiş Ayarlar
        let autoSubmitOn = autoSubmitCheckbox.state == .on
        let autoSubmitKey: String
        switch autoSubmitKeyPopUp.indexOfSelectedItem {
        case 1: autoSubmitKey = "cmd_return"
        case 2: autoSubmitKey = "shift_return"
        case 3: autoSubmitKey = "tab"
        default: autoSubmitKey = "return"
        }

        let appProfilesOn = appProfilesCheckbox.state == .on

        let soundTheme: String
        switch soundThemePopUp.indexOfSelectedItem {
        case 1: soundTheme = "subtle"
        case 2: soundTheme = "tactile"
        case 3: soundTheme = "chimes"
        default: soundTheme = "modern"
        }

        let soundVolume = soundVolumeSlider.doubleValue
        let snippetsText = voiceSnippetsTextView.string
        let snippets = AppConfig.parseVoiceSnippets(from: snippetsText)

        LaunchAtLoginManager.shared.setEnabled(launchLogin)

        let success = ConfigManager.shared.update { cfg in
            cfg.provider = selectedProvider
            cfg.groq_api_key = groqKey
            cfg.gemini_api_key = geminiKey
            cfg.assemblyai_api_key = assemblyAIKey
            cfg.groq_model = groqModel
            cfg.gemini_model = geminiModel
            cfg.assemblyai_model = assemblyModel
            cfg.qwen_model = qwenModel
            cfg.language = language.isEmpty ? "tr" : language
            cfg.enable_translation = enableTranslation
            cfg.translation_target_language = targetLanguage
            cfg.translation_provider = translationProvider
            cfg.trigger_key = triggerKey
            cfg.trigger_mode = modeStr
            cfg.dictation_mode = "direct"
            cfg.gemini_system_prompt = geminiPrompt
            cfg.custom_vocabulary = customVocab
            cfg.haptic_feedback = hapticOn
            cfg.remove_filler_words = removeFillerOn
            cfg.save_history = saveHistOn
            cfg.play_sounds = playSounds
            cfg.restore_clipboard = restoreClipboardCheckbox.state == .on
            cfg.enable_repaste_shortcut = repasteShortcutCheckbox.state == .on
            cfg.background_audio_mode = bgAudioMode
            cfg.enable_microphone_boost = micBoostOn
            cfg.pause_media_playback = (bgAudioMode == "pause")
            cfg.mute_system_audio = (bgAudioMode == "pause")
            cfg.show_dock_icon = showDock
            cfg.only_in_text_fields = onlyInTextFieldsOn
            cfg.restore_target_focus = restoreTargetFocus
            cfg.enable_auto_submit = autoSubmitOn
            cfg.auto_submit_key = autoSubmitKey
            cfg.enable_app_profiles = appProfilesOn
            cfg.sound_theme = soundTheme
            cfg.sound_volume = soundVolume
            cfg.voice_snippets = snippets
            cfg.hud_style = selectedHudStyleString()
            cfg.hud_processing_effect = selectedProcessingEffectString()
            cfg.keep_microphone_warm_seconds = 0
            cfg.enable_caps_lock_dictation = capsLockDictationCheckbox.state == .on
            cfg.mouse_trigger_button = selectedMouseTriggerButton()
            cfg.microphone_processing_mode = (micProcessingPopUp?.selectedItem?.representedObject as? String) ?? "auto"
            cfg.enable_high_pass_filter = (highPassFilterCheckbox?.state == .on)
            cfg.enable_neural_denoiser = (neuralDenoiserCheckbox?.state == .on)
            cfg.neural_denoiser_model = (neuralDenoiserModelPopUp?.selectedItem?.representedObject as? String) ?? "dpdfnet"
            cfg.enable_neural_vad = (neuralVADCheckbox?.state == .on)
            cfg.enable_pre_roll_buffer = false
        }

        AppDelegate.updateDockVisibility(showDock)
        SoundManager.shared.isEnabled = playSounds
        KeyListener.shared.resetState()
        if selectedProvider == "tinyasr" {
            Transcriber.shared.warmTinyASR(language: ConfigManager.shared.config.language)
            Transcriber.shared.stopQwenASRWorker()
        } else if selectedProvider == "qwen_asr" {
            Transcriber.shared.warmQwenASR(config: ConfigManager.shared.config)
            Transcriber.shared.stopTinyASRWorker()
        } else {
            Transcriber.shared.stopQwenASRWorker()
            Transcriber.shared.stopTinyASRWorker()
        }

        if success {
            onConfigUpdated?()
            if showMessage {
                statusMessageLabel.stringValue = "✓ Kaydedildi"
                statusMessageLabel.textColor = .systemGreen
                statusResetTimer?.invalidate()
                statusResetTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                    self?.statusMessageLabel.stringValue = "Değişiklikler anında kaydedilir."
                    self?.statusMessageLabel.textColor = .secondaryLabelColor
                }
            }
        } else {
            if showMessage {
                statusMessageLabel.stringValue = "❌ Kayıt başarısız oldu! config.json yazılamadı."
                statusMessageLabel.textColor = .systemRed
            }
        }
    }

    @objc public func saveClicked() {
        autoSave(showMessage: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.window?.close()
        }
    }
}
