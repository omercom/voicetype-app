import Foundation

/// Konuşma kapısının durumu.
public enum SpeechGateState: Equatable {
    /// Eşiğin altında, konuşma yok.
    case silent
    /// Konuşma başladı ve sürüyor.
    case speech
    /// Konuşma bitti ama sessizlik henüz `silenceHold` süresini doldurmadı.
    /// Bu durumda segment kapatılmaz: cümle ortasındaki doğal duraklama
    /// konuşmayı ikiye bölmez.
    case holding
}

/// Çift eşikli (hysteresis) konuşma kapısı — saf durum makinesi.
///
/// Tek eşikli bir kapının sorunu: konuşma seviyesi eşiğin etrafında salınırken
/// durum hızla açılıp kapanır ve cümleler hece sınırlarında parçalanır. Çözüm
/// Çift eşikli (hysteresis) konuşma kapısı: konuşmayı **başlatan** eşik yüksek,
/// konuşmayı **sürdüren** eşik onun yarısıdır (`stayRatio = 0.5`).
///
/// Giriş eşiği ayrıca adaptif gürültü tabanına bağlanır
/// (`max(noiseFloor * 4, gateFloor)`): sessiz bir odada fısıltı bile konuşma
/// açar, gürültülü bir odada ise ortam gürültüsü kendiliğinden açmaz.
///
/// Sınıf tamamen deterministiktir: zaman ve güç dışarıdan verilir, içeride
/// duvar saati okunmaz. Bu sayede birim testlerinde `now` doğrudan enjekte
/// edilebilir (RecordingHUD/MicrophoneFeedbackTracker ile aynı yaklaşım).
public struct SpeechGate {

    /// Giriş eşiğinin mutlak tabanı (dBFS).
    /// Uyarı eşikleriyle (lowLevel -52 dB) çakışmaması için -60 dBFS tutulur.
    public static let defaultGateFloorDB: Float = -60.0

    /// Sürdürme eşiği oranı: konuşma başladıktan sonra eşik bu orana iner.
    public static let defaultStayRatio: Float = 0.5

    /// Konuşmanın geçerli sayılması için gereken en kısa süre.
    public static let defaultMinSpeechSeconds: TimeInterval = 0.12

    /// Konuşma bittikten sonra segmenti kapatmadan önce beklenecek sessizlik.
    public static let defaultSilenceHoldSeconds: TimeInterval = 0.4

    /// Kesintisiz konuşmada segmentin zorla kapatılacağı en uzun süre.
    public static let defaultMaxSegmentSeconds: TimeInterval = 8.0

    /// Kayıt başında ortam gürültüsünü öğrenmek için ayrılan süre.
    ///
    /// Konuşma başlamadan önce tabanı ölçer; ancak kalibrasyon sırasında
    /// belirgin konuşma algılanırsa örnek taban hesabına katılmaz ve kapı
    /// normal konuşmayı kaçırmadan açılabilir.
    public static let defaultCalibrationSeconds: TimeInterval = 0.25

    /// Adaptif giriş eşiği payı: `stayRatio = 0.5` (~-6.02 dB) iken
    /// sürdürme eşiğinin gürültü tabanının ~3 dB üstünde kalması için +9 dB.
    private static let adaptiveEnterMarginDB: Float = 9.0
    /// Kalibrasyon penceresinde konuşmayı tabandan ayıran erken konuşma payı.
    private static let calibrationEarlySpeechMarginDB: Float = 10.0
    private static let maxCalibrationSamples = 64

    /// Sinirsel VAD (Silero VAD) çift eşikli (hysteresis) olasılık sınırları.
    public static let defaultNeuralEnterThreshold: Float = 0.45
    public static let defaultNeuralStayThreshold: Float = 0.25
    /// Sinirsel VAD aktifken dijital sıfır/tam sessizlik koruması (dBFS).
    private static let neuralMinimumEnergyDB: Float = -85.0

    /// Gürültü tabanı EMA katsayıları (yalnızca konuşma sayılmayan karelerde).
    private static let noiseFloorAttack: Float = 0.02
    private static let noiseFloorRelease: Float = 0.35

    public let gateFloorDB: Float
    public let stayRatio: Float
    public let minSpeechSeconds: TimeInterval
    public let silenceHoldSeconds: TimeInterval
    public let maxSegmentSeconds: TimeInterval
    public let calibrationSeconds: TimeInterval
    public let neuralEnterThreshold: Float
    public let neuralStayThreshold: Float

    public private(set) var state: SpeechGateState = .silent
    /// Konuşmanın başladığı an (segment başı), yoksa nil.
    public private(set) var speechStartedAt: TimeInterval?
    /// Konuşmanın bittiği an (segment sonu), yoksa nil.
    public private(set) var speechEndedAt: TimeInterval?
    /// Adaptif gürültü tabanı (dBFS).
    public private(set) var noiseFloorDB: Float
    /// Son gözlenen sinirsel VAD konuşma olasılığı (`[0, 1]`), yoksa nil.
    public private(set) var lastSpeechProbability: Float?

    private var lastUpdateAt: TimeInterval?
    /// Kayıt oturumunun başlangıcı (kalibrasyon penceresi için).
    private var sessionStartedAt: TimeInterval?
    /// Kalibrasyon boyunca toplanan gürültü örnekleri (alt yüzdelik tahmini için).
    private var calibrationSamples: [Float] = []
    private var calibrationCompleted: Bool = false

    public init(
        gateFloorDB: Float = SpeechGate.defaultGateFloorDB,
        stayRatio: Float = SpeechGate.defaultStayRatio,
        minSpeechSeconds: TimeInterval = SpeechGate.defaultMinSpeechSeconds,
        silenceHoldSeconds: TimeInterval = SpeechGate.defaultSilenceHoldSeconds,
        maxSegmentSeconds: TimeInterval = SpeechGate.defaultMaxSegmentSeconds,
        calibrationSeconds: TimeInterval = SpeechGate.defaultCalibrationSeconds,
        initialNoiseFloorDB: Float = -70.0,
        neuralEnterThreshold: Float = SpeechGate.defaultNeuralEnterThreshold,
        neuralStayThreshold: Float = SpeechGate.defaultNeuralStayThreshold
    ) {
        self.gateFloorDB = gateFloorDB
        self.stayRatio = stayRatio
        self.minSpeechSeconds = minSpeechSeconds
        self.silenceHoldSeconds = silenceHoldSeconds
        self.maxSegmentSeconds = maxSegmentSeconds
        self.calibrationSeconds = calibrationSeconds
        self.noiseFloorDB = initialNoiseFloorDB
        self.neuralEnterThreshold = min(0.95, max(0.05, neuralEnterThreshold))
        self.neuralStayThreshold = min(self.neuralEnterThreshold, max(0.01, neuralStayThreshold))
    }

    // MARK: - Eşikler

    /// Konuşmayı başlatan eşik: adaptif taban ile mutlak tabanın yükseği.
    public var enterThresholdDB: Float {
        max(noiseFloorDB + Self.adaptiveEnterMarginDB, gateFloorDB)
    }

    /// Konuşmayı sürdüren eşik: giriş eşiğinin `stayRatio` katı, dB uzayında.
    ///
    /// Doğrusal oranı dB'ye çeviriyoruz: `20 * log10(0.5) ≈ -6 dB`. Yani
    /// sürdürme eşiği giriş eşiğinden ~6 dB aşağıdadır — konuşma başladıktan
    /// sonra daha sessiz devam etse de segment kapanmaz.
    public var stayThresholdDB: Float {
        let ratio = min(1.0, max(0.01, stayRatio))
        let offsetDB = 20.0 * log10(ratio)   // stayRatio=0.5 → ~-6.02 dB
        return enterThresholdDB + offsetDB
    }

    private static func lowerPercentile(_ samples: [Float], quantile: Float = 0.20) -> Float {
        guard !samples.isEmpty else { return -70.0 }
        let sorted = samples.sorted()
        let index = max(0, min(sorted.count - 1, Int(Float(sorted.count - 1) * quantile)))
        return min(-20.0, max(-90.0, sorted[index]))
    }

    // MARK: - Güncelleme

    /// Kapıyı yeni bir güç (ve varsa sinirsel VAD olasılığı) örneğiyle ilerletir ve güncel durumu döner.
    ///
    /// - Parameters:
    ///   - powerDB: Anlık mikrofon gücü, dBFS (ör. -160…0). NaN/∞ güvenli:
    ///     sessizlik olarak değerlendirilir.
    ///   - now: Monoton saat okuması (saniye).
    ///   - isRecording: Kayıt aktif değilse kapı sıfırlanır.
    ///   - speechProbability: Opsiyonel Silero VAD konuşma olasılığı `[0, 1]`.
    ///     `nil` verildiğinde saf akustik çift eşikli mod birebir korunur.
    @discardableResult
    public mutating func update(
        powerDB: Float,
        now: TimeInterval,
        isRecording: Bool = true,
        speechProbability: Float? = nil
    ) -> SpeechGateState {
        guard isRecording else {
            reset()
            return state
        }

        let power = powerDB.isFinite ? powerDB : -160.0
        let neuralProb: Float? = speechProbability.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        lastSpeechProbability = neuralProb
        lastUpdateAt = now
        if sessionStartedAt == nil { sessionStartedAt = now }

        let isNeuralEnter = neuralProb.map { $0 >= neuralEnterThreshold && power >= Self.neuralMinimumEnergyDB }
        let isNeuralStay = neuralProb.map { $0 >= neuralStayThreshold && power >= Self.neuralMinimumEnergyDB }

        // Kalibrasyon: kaydın ilk anlarında ortam gürültüsünün alt yüzdeliğini öğren.
        // Konuşma hemen başlarsa veya heceler arasında kısa duraklama varsa
        // yüksek konuşma kareleri tabana eklenmez ve kapı kilitlenmez.
        if !calibrationCompleted {
            if let started = sessionStartedAt, now - started < calibrationSeconds {
                let earlySpeechDetected: Bool
                if let isNeuralEnter {
                    earlySpeechDetected = isNeuralEnter
                } else if !calibrationSamples.isEmpty {
                    let earlyThreshold = max(enterThresholdDB, noiseFloorDB + Self.calibrationEarlySpeechMarginDB)
                    earlySpeechDetected = power >= earlyThreshold
                } else {
                    earlySpeechDetected = false
                }

                if earlySpeechDetected {
                    if speechStartedAt == nil {
                        speechStartedAt = now
                    } else if now - (speechStartedAt ?? now) >= minSpeechSeconds {
                        state = .speech
                        speechEndedAt = nil
                        calibrationCompleted = true
                        calibrationSamples.removeAll(keepingCapacity: false)
                    }
                    return state
                } else {
                    speechStartedAt = nil
                }

                if calibrationSamples.count < Self.maxCalibrationSamples {
                    calibrationSamples.append(power)
                }
                noiseFloorDB = Self.lowerPercentile(calibrationSamples)
                return state
            }
            calibrationCompleted = true
            calibrationSamples.removeAll(keepingCapacity: false)
        }

        switch state {
        case .silent:
            let shouldEnter = isNeuralEnter ?? (power >= enterThresholdDB)
            if shouldEnter {
                // Aday konuşma: minSpeechSeconds dolmadan "speech" demeyiz,
                // böylece tek karelik sıçramalar konuşma sayılmaz.
                // Aday konuşma kareleri gürültü tabanına karıştırılmaz.
                if speechStartedAt == nil {
                    speechStartedAt = now
                } else if now - (speechStartedAt ?? now) >= minSpeechSeconds {
                    state = .speech
                    speechEndedAt = nil
                }
            } else {
                speechStartedAt = nil
                // Sessizken gürültü tabanını öğren (aşağı toparlanma hızlıdır).
                adaptNoiseFloor(towards: power)
            }

        case .speech, .holding:
            let elapsed = speechStartedAt.map { now - $0 } ?? 0
            let shouldStay = isNeuralStay ?? (power >= stayThresholdDB)

            // Kesintisiz konuşmada segmenti zorla kapat (maxSegmentSeconds).
            // Bu kontrol ÖNCE yapılmalı: aksi halde hiç susmayan bir konuşmacı
            // sürdürme eşiğinin üstünde kaldığı sürece tavan hiç tetiklenmez
            // ve tek segment sonsuza kadar büyür.
            if elapsed >= maxSegmentSeconds {
                closeSegment(at: now)
                // Konuşma hâlâ sürüyorsa hemen yeni bir segment aç; böylece
                // cümlenin kalanı kaybolmaz, yalnızca segment bölünür.
                if shouldStay {
                    speechStartedAt = now
                    speechEndedAt = nil
                    state = .speech
                }
                return state
            }

            if shouldStay {
                // Sürdürme eşiğinin üstünde: konuşma devam ediyor.
                state = .speech
                speechEndedAt = nil
            } else {
                if speechEndedAt == nil { speechEndedAt = now }
                let quietFor = now - (speechEndedAt ?? now)
                if quietFor >= silenceHoldSeconds {
                    closeSegment(at: now)
                } else {
                    state = .holding
                }
            }
        }

        return state
    }

    /// Konuşma segmentini kapatır ve durumu sessizliğe döndürür.
    private mutating func closeSegment(at now: TimeInterval) {
        state = .silent
        speechStartedAt = nil
        speechEndedAt = now
    }

    /// Gürültü tabanını yalnızca konuşma yokken EMA ile günceller.
    /// Konuşma sırasında taban güncellenmez; aksi halde konuşmanın kendisi
    /// tabanı yükseltir ve kapı kendi kendini sağırlaştırır.
    private mutating func adaptNoiseFloor(towards power: Float) {
        guard power.isFinite else { return }
        let coefficient = power > noiseFloorDB ? Self.noiseFloorAttack : Self.noiseFloorRelease
        noiseFloorDB += (power - noiseFloorDB) * coefficient
        // Tabanı mantıklı bir aralıkta tut.
        noiseFloorDB = min(-20.0, max(-90.0, noiseFloorDB))
    }

    /// Kapıyı başlangıç durumuna döndürür (yeni kayıt oturumu).
    public mutating func reset() {
        state = .silent
        speechStartedAt = nil
        speechEndedAt = nil
        lastSpeechProbability = nil
        lastUpdateAt = nil
        sessionStartedAt = nil
        calibrationSamples.removeAll(keepingCapacity: false)
        calibrationCompleted = false
        // Gürültü tabanı bilerek korunur: odanın gürültüsü oturumlar arasında
        // değişmez, her kayıtta yeniden öğrenmek gereksiz gecikme yaratır.
        // Yeni oturumun ilk anlarındaki kalibrasyon yine de çalışır ve
        // ortam değiştiyse tabanı hızla günceller.
    }

    /// Kayıt başında gürültü tabanını da sıfırlamak için.
    public mutating func resetFully() {
        reset()
        noiseFloorDB = -70.0
    }

    /// Şu an konuşma var mı (holding dahil: segment henüz kapanmadı).
    public var isSpeechActive: Bool {
        state != .silent
    }

    /// Tuş bırakıldığında (post-roll) hâlâ aktif konuşma olup olmadığını
    /// sinirsel VAD olasılığı (varsa) ve adaptif konuşma kapısıyla değerlendirir.
    /// `.holding` aktif konuşma sayılmaz; böylece `silenceHoldSeconds` ile
    /// `ReleaseTailPolicy.quietSettle` üst üste binmez.
    public func isActivelySpeaking(powerDB: Float, speechProbability: Float? = nil) -> Bool {
        if state == .speech { return true }
        let power = powerDB.isFinite ? powerDB : -160.0
        if let prob = speechProbability ?? lastSpeechProbability, prob.isFinite {
            return prob >= neuralEnterThreshold && power >= Self.neuralMinimumEnergyDB
        }
        guard powerDB.isFinite else { return false }
        return powerDB >= enterThresholdDB
    }

    /// Son güncellemede konuşma henüz hiç başlamadı mı.
    /// HUD'nin "Henüz ses algılanmadı" uyarısı bunu kullanır.
    public var hasNeverSpoken: Bool {
        state == .silent && speechEndedAt == nil
    }
}

// MARK: - Yapılandırmadan oluşturma

extension SpeechGate {
    /// `config.json` içindeki `vad_*` ayarlarıyla kapı oluşturur.
    ///
    /// Önceden bu ayarlar okunuyor ama kapıya hiç aktarılmıyordu; kapı her
    /// zaman sabit varsayılanlarla çalışıyordu. Değerler güvenli aralıklara
    /// sıkıştırılır; geçersiz (NaN/∞) değer varsayılana döner.
    public init(config: AppConfig, initialNoiseFloorDB: Float = -70.0) {
        self.init(
            gateFloorDB: Float(Self.sanitized(Double(config.vad_gate_db), range: -90.0 ... -20.0, fallback: Double(Self.defaultGateFloorDB))),
            stayRatio: Float(Self.sanitized(Double(config.vad_stay_ratio), range: 0.05 ... 1.0, fallback: Double(Self.defaultStayRatio))),
            silenceHoldSeconds: Self.sanitized(Double(config.vad_silence_hold_sec), range: 0.1 ... 3.0, fallback: Self.defaultSilenceHoldSeconds),
            maxSegmentSeconds: Self.sanitized(Double(config.vad_max_segment_sec), range: 1.0 ... 60.0, fallback: Self.defaultMaxSegmentSeconds),
            initialNoiseFloorDB: initialNoiseFloorDB
        )
    }

    static func sanitized(_ value: Double, range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}
