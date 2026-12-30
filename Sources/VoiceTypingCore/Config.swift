import Foundation

public struct ModelOption: Identifiable, Codable {
    public var id: String
    public var name: String
    public var price: String
    public var speed: String

    public init(id: String, name: String, price: String, speed: String) {
        self.id = id
        self.name = name
        self.price = price
        self.speed = speed
    }
}

public struct TriggerKeyOption: Identifiable, Equatable {
    public var id: Int { return keyCode }
    public var keyCode: Int
    public var name: String
    public var shortName: String
    public var isModifier: Bool

    public init(keyCode: Int, name: String, shortName: String, isModifier: Bool) {
        self.keyCode = keyCode
        self.name = name
        self.shortName = shortName
        self.isModifier = isModifier
    }

    public static let standardKeys: [TriggerKeyOption] = [
        TriggerKeyOption(keyCode: 54, name: "Sağ Command (Right ⌘) - Varsayılan", shortName: "Sağ Cmd", isModifier: true),
        TriggerKeyOption(keyCode: 58, name: "Sol Option (Left ⌥)", shortName: "Sol Option", isModifier: true),
        TriggerKeyOption(keyCode: 61, name: "Sağ Option (Right ⌥)", shortName: "Sağ Option", isModifier: true),
        TriggerKeyOption(keyCode: 62, name: "Sağ Control (Right ⌃)", shortName: "Sağ Ctrl", isModifier: true),
        TriggerKeyOption(keyCode: 59, name: "Sol Control (Left ⌃)", shortName: "Sol Ctrl", isModifier: true),
        TriggerKeyOption(keyCode: 63, name: "Fn / Globe (Fonksiyon / 🌐 fn)", shortName: "Fn/Globe", isModifier: true),
        TriggerKeyOption(keyCode: 55, name: "Sol Command (Left ⌘)", shortName: "Sol Cmd", isModifier: true),
        TriggerKeyOption(keyCode: 96, name: "F5 Tuşu", shortName: "F5", isModifier: false),
        TriggerKeyOption(keyCode: 97, name: "F6 Tuşu", shortName: "F6", isModifier: false),
        TriggerKeyOption(keyCode: 98, name: "F7 Tuşu", shortName: "F7", isModifier: false),
        TriggerKeyOption(keyCode: 100, name: "F8 Tuşu", shortName: "F8", isModifier: false),
        TriggerKeyOption(keyCode: 176, name: "MacBook Mikrofon Tuşu (Dictation / F5)", shortName: "Mikrofon", isModifier: false)
    ]

    public static func name(for keyCode: Int) -> String {
        if let found = standardKeys.first(where: { $0.keyCode == keyCode }) {
            return found.name
        }
        switch keyCode {
        case 49: return "Boşluk (Space)"
        case 36: return "Return / Enter (⏎)"
        case 53: return "Escape (Esc)"
        case 56: return "Sol Shift (Left ⇧)"
        case 60: return "Sağ Shift (Right ⇧)"
        case 122: return "F1 Tuşu"
        case 120: return "F2 Tuşu"
        case 99: return "F3 Tuşu"
        case 118: return "F4 Tuşu"
        case 101: return "F9 Tuşu"
        case 109: return "F10 Tuşu"
        case 103: return "F11 Tuşu"
        case 111: return "F12 Tuşu"
        default: return "Özel Tuş (KeyCode: \(keyCode))"
        }
    }

    public static func shortName(for keyCode: Int) -> String {
        if let found = standardKeys.first(where: { $0.keyCode == keyCode }) {
            return found.shortName
        }
        switch keyCode {
        case 49: return "Space"
        case 36: return "Enter"
        case 56: return "Sol Shift"
        case 60: return "Sağ Shift"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default: return "Tuş #\(keyCode)"
        }
    }
}

public struct AppConfig: Codable {
    public var provider: String
    public var groq_api_key: String
    public var gemini_api_key: String
    public var assemblyai_api_key: String
    public var groq_model: String
    public var gemini_model: String
    public var assemblyai_model: String
    public var qwen_model: String
    public var language: String
    public var trigger_key: Int
    public var trigger_mode: String
    public var play_sounds: Bool
    public var restore_clipboard: Bool
    public var paste_delay_ms: Int
    public var min_record_duration: Double
    public var mute_system_audio: Bool
    public var pause_media_playback: Bool
    public var background_audio_mode: String // "ducking" (varsayılan), "pause", "none"
    public var enable_microphone_boost: Bool // AGC + Tanh Limiter
    public var show_dock_icon: Bool
    public var haptic_feedback: Bool
    public var remove_filler_words: Bool
    public var custom_vocabulary: String
    public var dictation_mode: String
    public var save_history: Bool
    public var gemini_system_prompt: String
    public var only_in_text_fields: Bool
    /// Odak değişirse kayıt başındaki alanı yeniden odaklamayı dene.
    public var restore_target_focus: Bool
    public var enable_auto_submit: Bool
    public var auto_submit_key: String // "return", "cmd_return", "shift_return", "tab"
    /// Desteklenen alanlarda seçili metni erişilebilirlik API'siyle değiştirir.
    /// Desteklenmiyorsa pano + Cmd+V kullanılır. Varsayılan kapalıdır.
    public var type_text_directly: Bool
    public var enable_app_profiles: Bool
    public var voice_snippets: [String: String]
    public var sound_theme: String // "modern", "subtle", "tactile", "chimes"
    public var sound_volume: Double // 0.0 - 1.0
    // Gösterge stili: "pill" (alt-ortada kapsül, varsayılan) veya
    // "notch" (MacBook çentiğine yapışan Dynamic Island).
    public var hud_style: String
    public var hud_processing_effect: String
    public var enable_repaste_shortcut: Bool
    // NOT: Yazı boyutu ayarı kaldırıldı. Çentik modunda yazı boyutu
    // TAMAMEN OTOMATİKTİR: sabit ada genişliğine sığacak şekilde küçülür
    // ve okunabilirlik tabanının altına inmez (bkz. NotchTypography).
    // Deşifre bütçesi: modele tek seferde üretilebilecek en fazla token.
    // 0 = tavan yok (eski davranış).
    public var decode_tokens_per_sec: Int
    public var decode_token_base: Int
    // Konuşma kapısı (VAD) eşikleri.
    public var vad_gate_db: Double
    public var vad_stay_ratio: Double
    public var vad_silence_hold_sec: Double
    public var vad_max_segment_sec: Double
    public var enable_translation: Bool
    public var translation_target_language: String
    public var translation_provider: String // "apple", "gemini", "groq", "auto"
    public var keep_microphone_warm_seconds: Int
    public var enable_caps_lock_dictation: Bool
    public var mouse_trigger_button: Int // 0=kapalı, 3=Mouse 4, 4=Mouse 5
    public var microphone_processing_mode: String // "auto", "apple_voice_processing", "raw"
    public var enable_high_pass_filter: Bool // 80 Hz alt-ses/uğultu filtresi
    public var enable_neural_denoiser: Bool // Gerçek zamanlı CoreML sinirsel gürültü temizleyici (Standart mod)
    public var neural_denoiser_model: String // "dpdfnet" (varsayılan, fast-dpdfnet) veya "gtcrn" (hafif)
    public var enable_neural_vad: Bool // Silero VAD v6 gerçek zamanlı CoreML insan sesi algılama
    public var enable_pre_roll_buffer: Bool // Sıcak bekleme sırasında 250 ms ön-tampon (ilk hece koruması)

    public static let defaultGeminiSystemPrompt = "Sen profesyonel bir ses deşifre asistanısın. Kullanıcının konuşmasını dinle ve doğrudan yazıya dök. Asla selamlama, özet, onaylama ('Tabii ki', 'Anladım' gibi) veya fazladan yorum ekleme; sadece konuşulan metni temiz, doğru imla ve akıcı bir dille yaz."

    public static let defaultConfig = AppConfig(
        provider: "tinyasr",
        groq_api_key: "",
        gemini_api_key: "",
        assemblyai_api_key: "",
        groq_model: "whisper-large-v3",
        gemini_model: ConfigManager.defaultGeminiLiveModel,
        assemblyai_model: ConfigManager.defaultAssemblyAIModel,
        qwen_model: QwenASRTranscriber.defaultModelID,
        language: "tr",
        trigger_key: 54,
        trigger_mode: "hold",
        play_sounds: true,
        restore_clipboard: true,
        paste_delay_ms: 20,
        min_record_duration: 0.20,
        mute_system_audio: false,
        pause_media_playback: true,
        background_audio_mode: "ducking",
        enable_microphone_boost: true,
        show_dock_icon: false,
        haptic_feedback: true,
        remove_filler_words: true,
        custom_vocabulary: "",
        dictation_mode: "direct",
        save_history: true,
        gemini_system_prompt: AppConfig.defaultGeminiSystemPrompt,
        only_in_text_fields: true,
        restore_target_focus: true,
        enable_auto_submit: false,
        auto_submit_key: "return",
        type_text_directly: false,
        enable_app_profiles: true,
        voice_snippets: ["kısayol mail": "ornek@sirket.com"],
        sound_theme: "modern",
        sound_volume: 0.8,
        hud_style: "pill",
        hud_processing_effect: "flow",
        enable_repaste_shortcut: true,
        decode_tokens_per_sec: 16,
        decode_token_base: 32,
        vad_gate_db: -60.0,
        vad_stay_ratio: 0.5,
        vad_silence_hold_sec: 0.4,
        vad_max_segment_sec: 8.0,
        enable_translation: false,
        translation_target_language: "en",
        translation_provider: "auto",
        keep_microphone_warm_seconds: 0,
        enable_caps_lock_dictation: false,
        mouse_trigger_button: 0,
        microphone_processing_mode: "auto",
        enable_high_pass_filter: true,
        enable_neural_denoiser: true,
        neural_denoiser_model: "dpdfnet",
        enable_neural_vad: true,
        enable_pre_roll_buffer: true
    )

    enum CodingKeys: String, CodingKey {
        case provider, groq_api_key, gemini_api_key, assemblyai_api_key, groq_model, gemini_model, assemblyai_model, qwen_model
        case language, trigger_key, trigger_mode, play_sounds, restore_clipboard
        case paste_delay_ms, min_record_duration, mute_system_audio, pause_media_playback
        case background_audio_mode, enable_microphone_boost, show_dock_icon
        case haptic_feedback, remove_filler_words, custom_vocabulary, dictation_mode, save_history
        case gemini_system_prompt, only_in_text_fields, restore_target_focus
        case enable_auto_submit, auto_submit_key, type_text_directly, enable_app_profiles, voice_snippets
        case sound_theme, sound_volume
        case hud_style, hud_processing_effect, enable_repaste_shortcut
        case decode_tokens_per_sec, decode_token_base
        case vad_gate_db, vad_stay_ratio, vad_silence_hold_sec, vad_max_segment_sec
        case enable_translation, translation_target_language, translation_provider
        case keep_microphone_warm_seconds, enable_caps_lock_dictation, mouse_trigger_button
        case microphone_processing_mode, enable_high_pass_filter
        case enable_neural_denoiser, neural_denoiser_model, enable_neural_vad, enable_pre_roll_buffer
    }

    public init(
        provider: String,
        groq_api_key: String,
        gemini_api_key: String,
        assemblyai_api_key: String = "",
        groq_model: String,
        gemini_model: String,
        assemblyai_model: String = ConfigManager.defaultAssemblyAIModel,
        qwen_model: String = QwenASRTranscriber.defaultModelID,
        language: String,
        trigger_key: Int,
        trigger_mode: String,
        play_sounds: Bool,
        restore_clipboard: Bool,
        paste_delay_ms: Int,
        min_record_duration: Double,
        mute_system_audio: Bool = false,
        pause_media_playback: Bool = true,
        background_audio_mode: String = "ducking",
        enable_microphone_boost: Bool = true,
        show_dock_icon: Bool = false,
        haptic_feedback: Bool = true,
        remove_filler_words: Bool = true,
        custom_vocabulary: String = "",
        dictation_mode: String = "direct",
        save_history: Bool = true,
        gemini_system_prompt: String = AppConfig.defaultGeminiSystemPrompt,
        only_in_text_fields: Bool = true,
        restore_target_focus: Bool = true,
        enable_auto_submit: Bool = false,
        auto_submit_key: String = "return",
        type_text_directly: Bool = false,
        enable_app_profiles: Bool = true,
        voice_snippets: [String: String] = [:],
        sound_theme: String = "modern",
        sound_volume: Double = 0.8,
        hud_style: String = "pill",
        hud_processing_effect: String = "flow",
        enable_repaste_shortcut: Bool = true,
        decode_tokens_per_sec: Int = 16,
        decode_token_base: Int = 32,
        vad_gate_db: Double = -60.0,
        vad_stay_ratio: Double = 0.5,
        vad_silence_hold_sec: Double = 0.4,
        vad_max_segment_sec: Double = 8.0,
        enable_translation: Bool = false,
        translation_target_language: String = "en",
        translation_provider: String = "auto",
        keep_microphone_warm_seconds: Int = 0,
        enable_caps_lock_dictation: Bool = false,
        mouse_trigger_button: Int = 0,
        microphone_processing_mode: String = "auto",
        enable_high_pass_filter: Bool = true,
        enable_neural_denoiser: Bool = true,
        neural_denoiser_model: String = "dpdfnet",
        enable_neural_vad: Bool = true,
        enable_pre_roll_buffer: Bool = true
    ) {
        self.provider = provider
        self.groq_api_key = groq_api_key
        self.gemini_api_key = gemini_api_key
        self.assemblyai_api_key = assemblyai_api_key
        self.groq_model = groq_model
        self.gemini_model = gemini_model
        self.assemblyai_model = assemblyai_model
        self.qwen_model = qwen_model
        self.language = language
        self.trigger_key = trigger_key
        self.trigger_mode = trigger_mode
        self.play_sounds = play_sounds
        self.restore_clipboard = restore_clipboard
        self.paste_delay_ms = paste_delay_ms
        self.min_record_duration = min_record_duration
        self.mute_system_audio = mute_system_audio
        self.pause_media_playback = pause_media_playback
        self.background_audio_mode = background_audio_mode
        self.enable_microphone_boost = enable_microphone_boost
        self.show_dock_icon = show_dock_icon
        self.haptic_feedback = haptic_feedback
        self.remove_filler_words = remove_filler_words
        self.custom_vocabulary = custom_vocabulary
        self.dictation_mode = dictation_mode
        self.save_history = save_history
        self.gemini_system_prompt = gemini_system_prompt
        self.only_in_text_fields = only_in_text_fields
        self.restore_target_focus = restore_target_focus
        self.enable_auto_submit = enable_auto_submit
        self.auto_submit_key = auto_submit_key
        self.type_text_directly = type_text_directly
        self.enable_app_profiles = enable_app_profiles
        self.voice_snippets = voice_snippets
        self.sound_theme = sound_theme
        self.sound_volume = sound_volume
        self.hud_style = hud_style
        self.hud_processing_effect = hud_processing_effect
        self.enable_repaste_shortcut = enable_repaste_shortcut
        self.decode_tokens_per_sec = decode_tokens_per_sec
        self.decode_token_base = decode_token_base
        self.vad_gate_db = vad_gate_db
        self.vad_stay_ratio = vad_stay_ratio
        self.vad_silence_hold_sec = vad_silence_hold_sec
        self.vad_max_segment_sec = vad_max_segment_sec
        self.enable_translation = enable_translation
        self.translation_target_language = translation_target_language
        self.translation_provider = translation_provider
        self.keep_microphone_warm_seconds = keep_microphone_warm_seconds
        self.enable_caps_lock_dictation = enable_caps_lock_dictation
        self.mouse_trigger_button = mouse_trigger_button
        self.microphone_processing_mode = microphone_processing_mode
        self.enable_high_pass_filter = enable_high_pass_filter
        self.enable_neural_denoiser = enable_neural_denoiser
        self.neural_denoiser_model = neural_denoiser_model
        self.enable_neural_vad = enable_neural_vad
        self.enable_pre_roll_buffer = enable_pre_roll_buffer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decodeIfPresent(String.self, forKey: .provider) ?? "apple"
        groq_api_key = try container.decodeIfPresent(String.self, forKey: .groq_api_key) ?? ""
        gemini_api_key = try container.decodeIfPresent(String.self, forKey: .gemini_api_key) ?? ""
        assemblyai_api_key = try container.decodeIfPresent(String.self, forKey: .assemblyai_api_key) ?? ""
        groq_model = try container.decodeIfPresent(String.self, forKey: .groq_model) ?? "whisper-large-v3"
        gemini_model = try container.decodeIfPresent(String.self, forKey: .gemini_model) ?? ConfigManager.defaultGeminiLiveModel
        assemblyai_model = try container.decodeIfPresent(String.self, forKey: .assemblyai_model) ?? ConfigManager.defaultAssemblyAIModel
        let decodedQwen = try container.decodeIfPresent(String.self, forKey: .qwen_model) ?? QwenASRTranscriber.defaultModelID
        qwen_model = QwenASRTranscriber.effectiveModelID(decodedQwen)
        language = try container.decodeIfPresent(String.self, forKey: .language) ?? "tr"
        trigger_key = try container.decodeIfPresent(Int.self, forKey: .trigger_key) ?? 54
        trigger_mode = try container.decodeIfPresent(String.self, forKey: .trigger_mode) ?? "hold"
        play_sounds = try container.decodeIfPresent(Bool.self, forKey: .play_sounds) ?? true
        restore_clipboard = try container.decodeIfPresent(Bool.self, forKey: .restore_clipboard) ?? true
        paste_delay_ms = try container.decodeIfPresent(Int.self, forKey: .paste_delay_ms) ?? 20
        min_record_duration = try container.decodeIfPresent(Double.self, forKey: .min_record_duration) ?? 0.20
        mute_system_audio = try container.decodeIfPresent(Bool.self, forKey: .mute_system_audio) ?? false
        pause_media_playback = try container.decodeIfPresent(Bool.self, forKey: .pause_media_playback) ?? true
        background_audio_mode = try container.decodeIfPresent(String.self, forKey: .background_audio_mode) ?? "ducking"
        enable_microphone_boost = try container.decodeIfPresent(Bool.self, forKey: .enable_microphone_boost) ?? true
        show_dock_icon = try container.decodeIfPresent(Bool.self, forKey: .show_dock_icon) ?? false
        haptic_feedback = try container.decodeIfPresent(Bool.self, forKey: .haptic_feedback) ?? true
        remove_filler_words = try container.decodeIfPresent(Bool.self, forKey: .remove_filler_words) ?? true
        custom_vocabulary = try container.decodeIfPresent(String.self, forKey: .custom_vocabulary) ?? ""
        dictation_mode = try container.decodeIfPresent(String.self, forKey: .dictation_mode) ?? "direct"
        save_history = try container.decodeIfPresent(Bool.self, forKey: .save_history) ?? true
        gemini_system_prompt = try container.decodeIfPresent(String.self, forKey: .gemini_system_prompt) ?? AppConfig.defaultGeminiSystemPrompt
        only_in_text_fields = try container.decodeIfPresent(Bool.self, forKey: .only_in_text_fields) ?? true
        restore_target_focus = try container.decodeIfPresent(Bool.self, forKey: .restore_target_focus) ?? true
        enable_auto_submit = try container.decodeIfPresent(Bool.self, forKey: .enable_auto_submit) ?? false
        auto_submit_key = try container.decodeIfPresent(String.self, forKey: .auto_submit_key) ?? "return"
        type_text_directly = try container.decodeIfPresent(Bool.self, forKey: .type_text_directly) ?? false
        enable_app_profiles = try container.decodeIfPresent(Bool.self, forKey: .enable_app_profiles) ?? true
        voice_snippets = try container.decodeIfPresent([String: String].self, forKey: .voice_snippets) ?? [:]
        sound_theme = try container.decodeIfPresent(String.self, forKey: .sound_theme) ?? "modern"
        sound_volume = try container.decodeIfPresent(Double.self, forKey: .sound_volume) ?? 0.8
        hud_style = try container.decodeIfPresent(String.self, forKey: .hud_style) ?? "pill"
        hud_processing_effect = try container.decodeIfPresent(String.self, forKey: .hud_processing_effect) ?? "flow"
        enable_repaste_shortcut = try container.decodeIfPresent(Bool.self, forKey: .enable_repaste_shortcut) ?? true
        decode_tokens_per_sec = try container.decodeIfPresent(Int.self, forKey: .decode_tokens_per_sec) ?? 16
        decode_token_base = try container.decodeIfPresent(Int.self, forKey: .decode_token_base) ?? 32
        vad_gate_db = try container.decodeIfPresent(Double.self, forKey: .vad_gate_db) ?? -60.0
        vad_stay_ratio = try container.decodeIfPresent(Double.self, forKey: .vad_stay_ratio) ?? 0.5
        vad_silence_hold_sec = try container.decodeIfPresent(Double.self, forKey: .vad_silence_hold_sec) ?? 0.4
        vad_max_segment_sec = try container.decodeIfPresent(Double.self, forKey: .vad_max_segment_sec) ?? 8.0
        enable_translation = try container.decodeIfPresent(Bool.self, forKey: .enable_translation) ?? false
        translation_target_language = try container.decodeIfPresent(String.self, forKey: .translation_target_language) ?? "en"
        translation_provider = try container.decodeIfPresent(String.self, forKey: .translation_provider) ?? "auto"
        keep_microphone_warm_seconds = try container.decodeIfPresent(Int.self, forKey: .keep_microphone_warm_seconds) ?? 0
        enable_caps_lock_dictation = try container.decodeIfPresent(Bool.self, forKey: .enable_caps_lock_dictation) ?? false
        mouse_trigger_button = try container.decodeIfPresent(Int.self, forKey: .mouse_trigger_button) ?? 0
        microphone_processing_mode = try container.decodeIfPresent(String.self, forKey: .microphone_processing_mode) ?? "auto"
        enable_high_pass_filter = try container.decodeIfPresent(Bool.self, forKey: .enable_high_pass_filter) ?? true
        enable_neural_denoiser = try container.decodeIfPresent(Bool.self, forKey: .enable_neural_denoiser) ?? true
        neural_denoiser_model = try container.decodeIfPresent(String.self, forKey: .neural_denoiser_model) ?? "dpdfnet"
        enable_neural_vad = try container.decodeIfPresent(Bool.self, forKey: .enable_neural_vad) ?? true
        enable_pre_roll_buffer = try container.decodeIfPresent(Bool.self, forKey: .enable_pre_roll_buffer) ?? true
    }

    public static func parseVoiceSnippets(from text: String) -> [String: String] {
        var map: [String: String] = [:]
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            let parts = trimmed.components(separatedBy: "=")
            if parts.count >= 2 {
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                let val = parts.dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces)
                if !key.isEmpty && !val.isEmpty {
                    map[key] = val
                }
            }
        }
        return map
    }

    public static func formatVoiceSnippets(_ map: [String: String]) -> String {
        return map.map { "\($0.key) = \($0.value)" }.sorted().joined(separator: "\n")
    }

    /// Gemini sistem istemini otomatik değişkenlerle çözümler.
    ///
    /// Gemini'nin `generateContent` API'sinde ayrı bir hotword/prompt alanı
    /// yoktur; bu yüzden özel sözlük metnini modele ulaştırmanın tek yolu
    /// sistem istemidir. Kullanıcı istemine `{{sozluk}}`, `{{dil}}`,
    /// `{{model}}`, `{{saglayici}}`, `{{uygulama}}`, `{{profil}}` veya
    /// `{{bundle_id}}` yazarsa ilgili değer otomatik dolar.
    /// Değişken içermeyen istemler eskisi gibi aynen döner.
    public func resolvedGeminiSystemPrompt(targetContext: TargetContext? = nil) -> String {
        let template = gemini_system_prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTemplate = template.isEmpty ? AppConfig.defaultGeminiSystemPrompt : template

        // Değişken yoksa gereksiz çözümleme ve kırpma yapmadan doğrudan dön;
        // varsayılan istemin biçimi birebir korunsun.
        guard !PromptTemplate.extractVariables(from: effectiveTemplate).isEmpty else {
            return effectiveTemplate
        }

        var values: [String: String] = [
            "dil": language,
            "model": gemini_model,
            "saglayici": TranscriptionProviderRegistry.descriptor(for: provider).displayName,
            "sozluk": custom_vocabulary
        ]

        if let target = targetContext {
            values["uygulama"] = target.appName
            values["bundle_id"] = target.bundleIdentifier
            values["rol"] = target.role
            let category = AppProfileFormatter.shared.detectCategory(
                bundleIdentifier: target.bundleIdentifier,
                appName: target.appName
            )
            values["profil"] = category.rawValue
        }

        let rendered = PromptTemplate.render(effectiveTemplate, values: values)
        return rendered.isEmpty ? effectiveTemplate : rendered
    }
}

public class ConfigManager {
    public static let shared = ConfigManager()

    public private(set) var config: AppConfig
    public private(set) var configURL: URL
    private var pendingCorruptBackupData: Data?

    public static let availableAppleModels: [ModelOption] = [
        ModelOption(
            id: "apple-speech-on-device",
            name: "Apple Speech (Canlı Akış / Sıfır Kota)",
            price: "Ücretsiz (0 USD)",
            speed: "Canlı Akış"
        )
    ]

    public static let availableGroqModels: [ModelOption] = [
        ModelOption(
            id: "whisper-large-v3",
            name: "Whisper Large v3 (Saf Ses Deşifre)",
            price: "0.111 USD / saat",
            speed: "Standart"
        )
    ]

    public static let defaultGeminiLiveModel = "gemini-transcribe-live-1"
    public static let defaultGeminiRESTModel = "gemini-transcribe-1"

    public static let availableGeminiModels: [ModelOption] = [
        ModelOption(
            id: defaultGeminiLiveModel,
            name: "Gemini Transcribe Live 1 (Canlı Akış · Saf Ses)",
            price: "Maliyet: Google API",
            speed: "Canlı Akış"
        ),
        ModelOption(
            id: defaultGeminiRESTModel,
            name: "Gemini Transcribe 1 (REST · Saf Ses)",
            price: "Maliyet: Google API",
            speed: "Standart"
        )
    ]

    public static func upgradedGeminiModelID(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultGeminiLiveModel }
        switch normalizedGeminiModelID(trimmed) {
        case "gemini-3.5-transcribe-live":
            return defaultGeminiLiveModel
        case "gemini-3.5-transcribe":
            return defaultGeminiRESTModel
        default:
            return trimmed
        }
    }

    public static let defaultAssemblyAIModel = "assemblyai-stt-3-7-realtime"
    public static let assemblyAIDictationModel = "dictation-universal-3.6-pro"

    public static let availableAssemblyAIModels: [ModelOption] = [
        ModelOption(
            id: defaultAssemblyAIModel,
            name: "AssemblyAI STT 3.7 Realtime (Canlı Akış · En Yeni)",
            price: "Maliyet: AssemblyAI API",
            speed: "Canlı Akış"
        ),
        ModelOption(
            id: assemblyAIDictationModel,
            name: "AssemblyAI Dictation API (Universal-3.6 Pro · Akıllı Temizleme)",
            price: "0.62 USD / saat",
            speed: "Çok Hızlı (~134 ms)"
        )
    ]

    public static func isAssemblyAILiveModel(_ model: String) -> Bool {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty || normalized.contains("realtime")
    }

    public static let availableQwenModels: [ModelOption] = [
        ModelOption(
            id: QwenASRTranscriber.fastModelID,
            name: "Qwen3-ASR 0.6B Türkçe · ANE (Hızlı)",
            price: "Ücretsiz (Yerel ANE)",
            speed: "Çok Hızlı · Apple Neural Engine"
        ),
        ModelOption(
            id: QwenASRTranscriber.defaultModelID,
            name: "Qwen3-ASR 1.7B Türkçe · ANE (Yüksek Doğruluk)",
            price: "Ücretsiz (Yerel ANE)",
            speed: "Dengeli · Apple Neural Engine"
        )
    ]

    public static func normalizedGeminiModelID(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("models/") ? String(trimmed.dropFirst("models/".count)) : trimmed
    }

    public static func isGeminiLiveModel(_ model: String) -> Bool {
        let normalized = normalizedGeminiModelID(model)
        return normalized.contains("live") && !normalized.contains("tts")
    }

    public static func isGeminiExtendedThinkingModel(_ model: String) -> Bool {
        normalizedGeminiModelID(model).contains("live-extended-thinking")
    }

    public static func isGeminiNativeAudioLiveModel(_ model: String) -> Bool {
        let normalized = normalizedGeminiModelID(model)
        return isGeminiLiveModel(normalized) && !normalized.contains("transcribe")
    }

    public static func supportsGeminiGenerateContent(model: String) -> Bool {
        !isGeminiLiveModel(model)
    }

    public static func supportsSystemPrompt(model: String) -> Bool {
        let m = normalizedGeminiModelID(model)
        if m.contains("transcribe") || m.contains("whisper") {
            return false
        }
        return m.contains("flash") || m.contains("pro") || isGeminiNativeAudioLiveModel(m)
    }

    private init() {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let userConfigDir = homeDir.appendingPathComponent(".voice_typing")
        try? FileManager.default.createDirectory(at: userConfigDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: userConfigDir.path)
        let primaryConfigURL = userConfigDir.appendingPathComponent("config.json")
        let legacyConfigURL = homeDir.appendingPathComponent(".voice_typing_config.json")

        let potentialPaths = [
            primaryConfigURL.path,
            legacyConfigURL.path,
            FileManager.default.currentDirectoryPath + "/config.json",
            Bundle.main.bundlePath + "/Contents/Resources/config.json",
            Bundle.main.bundleURL.deletingLastPathComponent().path + "/config.json"
        ]

        var bestConfig: AppConfig? = nil
        var primaryCorruptData: Data? = nil

        for path in potentialPaths {
            let url = URL(fileURLWithPath: path)
            let outcome = ConfigPersistenceGuard.load(from: url)
            if path == primaryConfigURL.path, let corrupt = outcome.unreadableOriginalData {
                primaryCorruptData = corrupt
                print("[Config] ⚠️ config.json okunamadı (\(outcome.errorDescription ?? "bilinmeyen hata")); kaydederken yedeği alınacak.")
            }
            if let decoded = outcome.config {
                // Eğer daha önce config bulunmadıysa veya bu config dolu API anahtarlarına sahipse seç
                if bestConfig == nil {
                    bestConfig = decoded
                } else if (!decoded.gemini_api_key.isEmpty || !decoded.groq_api_key.isEmpty || !decoded.assemblyai_api_key.isEmpty) &&
                          (bestConfig!.gemini_api_key.isEmpty && bestConfig!.groq_api_key.isEmpty && bestConfig!.assemblyai_api_key.isEmpty) {
                    bestConfig = decoded
                }
            }
        }
        self.pendingCorruptBackupData = primaryCorruptData

        var finalConfig = bestConfig ?? AppConfig.defaultConfig

        // Eski turbo modelini kaldır ve whisper-large-v3'e yükselt
        if finalConfig.groq_model == "whisper-large-v3-turbo" {
            finalConfig.groq_model = "whisper-large-v3"
        }
        var upgradedGeminiModel = false
        let resolvedGeminiModel = Self.upgradedGeminiModelID(finalConfig.gemini_model)
        if resolvedGeminiModel != finalConfig.gemini_model {
            finalConfig.gemini_model = resolvedGeminiModel
            upgradedGeminiModel = true
        }
        var cleanedLegacyLinger = false
        if finalConfig.keep_microphone_warm_seconds != 0 {
            finalConfig.keep_microphone_warm_seconds = 0
            cleanedLegacyLinger = true
        }
        if finalConfig.provider.lowercased() == "openai" {
            finalConfig.provider = TranscriptionProviderRegistry.defaultProviderID
        }
        var cleanedDuckingMute = false
        if finalConfig.background_audio_mode.lowercased() == "ducking" && finalConfig.mute_system_audio {
            finalConfig.mute_system_audio = false
            cleanedDuckingMute = true
        }

        self.configURL = primaryConfigURL
        self.config = finalConfig
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: primaryConfigURL.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacyConfigURL.path)

        // Eğer birincil dosyada henüz kayıt yoksa veya API anahtarları olan yapılandırma varsa hemen senkronize et
        if upgradedGeminiModel || cleanedLegacyLinger || cleanedDuckingMute || !FileManager.default.fileExists(atPath: primaryConfigURL.path) || !finalConfig.gemini_api_key.isEmpty || !finalConfig.groq_api_key.isEmpty || !finalConfig.assemblyai_api_key.isEmpty {
            _ = save()
        }

        // Dosya izlemeyi başlat: dışarıdan yapılan değişiklikler uygulama
        // yeniden başlatılmadan etkili olsun. (Test sırasında gereksiz.)
        if !ConfigManager.isRunningTests {
            startWatchingConfig()
        }
    }

    /// Config dosyasını izler ve dışarıdan değiştirilirse yeniden okur.
    ///
    /// Neden gerekli: config başlangıçta bir kez okunup bellekte tutulur ve
    /// eskiden `reload()` hiçbir yerden çağrılmıyordu. Bu yüzden dosyayı elle
    /// düzenlemek (ya da başka bir araçla değiştirmek) uygulama yeniden
    /// başlatılana kadar ETKİSİZ kalıyordu — kullanıcı "hiç değişiklik yok"
    /// diyordu çünkü gerçekten yoktu.
    private var configWatcher: DispatchSourceFileSystemObject?
    private var watcherFD: CInt = -1

    private func startWatchingConfig() {
        stopWatchingConfig()
        // Yazma olaylarını izle; dosya değişince yeniden oku.
        watcherFD = open(configURL.path, O_EVTONLY)
        guard watcherFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: watcherFD,
            eventMask: [.write, .rename, .delete],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // Yazma tamamlanana kadar çok kısa bekle (kısmi okuma olmasın).
            Thread.sleep(forTimeInterval: 0.15)
            DispatchQueue.main.async {
                self.reload()
                NotificationCenter.default.post(name: .configDidReload, object: nil)
            }
        }
        source.setCancelHandler { [weak self] in
            guard let self, self.watcherFD >= 0 else { return }
            close(self.watcherFD)
            self.watcherFD = -1
        }
        configWatcher = source
        source.resume()
    }

    private func stopWatchingConfig() {
        configWatcher?.cancel()
        configWatcher = nil
    }

    public func reload() {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let legacyURL = homeDir.appendingPathComponent(".voice_typing_config.json")
        let candidateURLs = [configURL, legacyURL]

        for url in candidateURLs {
            let outcome = ConfigPersistenceGuard.load(from: url)
            if url == configURL, let corrupt = outcome.unreadableOriginalData {
                pendingCorruptBackupData = corrupt
                print("[Config] ⚠️ Güncel config.json geçersiz (\(outcome.errorDescription ?? "hata")); bellek ayarları korundu.")
                return
            }
            if var decoded = outcome.config {
                if decoded.groq_model == "whisper-large-v3-turbo" {
                    decoded.groq_model = "whisper-large-v3"
                }
                decoded.gemini_model = Self.upgradedGeminiModelID(decoded.gemini_model)
                decoded.keep_microphone_warm_seconds = 0
                if decoded.provider.lowercased() == "openai" {
                    decoded.provider = TranscriptionProviderRegistry.defaultProviderID
                }
                pendingCorruptBackupData = nil
                self.config = decoded
                return
            }
        }
    }

    @discardableResult
    public func update(_ block: (inout AppConfig) -> Void) -> Bool {
        block(&config)
        return save()
    }

    /// Test sürecinde miyiz?
    ///
    /// Neden gerekli: testler üretimdeki `ConfigManager.shared` ile aynı
    /// singleton'ı kullanır. Her `update()` çağrısı diske yazdığı için
    /// testler kullanıcının GERÇEK `~/.voice_typing/config.json` dosyasını
    /// eziyordu — çentik ayarı bu yüzden sürekli `pill`'e geri dönüyordu.
    private static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if env["XCTestBundlePath"] != nil { return true }
        // Test çalıştırıcısı yüklüyse de test sayılır.
        return NSClassFromString("XCTestCase") != nil
    }()

    public func save() -> Bool {
        // Test sırasında diske YAZMA: kullanıcının gerçek ayarlarını bozmasın.
        // Bellekteki `config` yine güncellenir, böylece testler davranışı
        // doğrulayabilir; yalnızca kalıcılaştırma atlanır.
        if Self.isRunningTests { return true }

        do {
            if let corruptData = pendingCorruptBackupData {
                _ = ConfigPersistenceGuard.backupCorruptConfig(originalData: corruptData, nextTo: configURL)
                pendingCorruptBackupData = nil
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)

            // 1. Birincil kullanıcı yapılandırması: ~/.voice_typing/config.json
            try data.write(to: configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

            // 2. Geriye dönük uyumluluk: ~/.voice_typing_config.json
            let homeDir = FileManager.default.homeDirectoryForCurrentUser
            let legacyURL = homeDir.appendingPathComponent(".voice_typing_config.json")
            try? data.write(to: legacyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: legacyURL.path)

            return true
        } catch {
            print("[Hata] Yapılandırma dosyası kaydedilemedi: \(error.localizedDescription)")
            return false
        }
    }
}

public extension Notification.Name {
    /// Config dosyası dışarıdan değişip yeniden okunduğunda yayınlanır.
    ///
    /// Gösterge (HUD) gibi ayara bağlı bileşenler bunu dinleyip kendini
    /// tazeleyebilir; böylece ayar değişikliği için uygulamayı yeniden
    /// başlatmak gerekmez.
    static let configDidReload = Notification.Name("VoiceTyping.configDidReload")
}
