import Foundation
import AVFoundation
import CoreAudio
import AppKit
import Accelerate

public class AudioRecorder: NSObject {
    public static let shared = AudioRecorder()

    private var audioEngine: AVAudioEngine?
    private var audioConverter: AVAudioConverter?
    private var conversionBuffer: AVAudioPCMBuffer?
    private var preparedHardwareFormat: AVAudioFormat?
    private var voiceProcessingActive = false
    private var highPassEnabledForRecording = true
    private let highPassFilter = VoiceHighPassFilter(sampleRate: 48_000.0, cutoffHz: 80.0)
    private var preRollBuffer = PreRollRingBuffer(durationSeconds: PreRollRingBuffer.defaultDurationSeconds, sampleRate: 16_000)
    private var preRollEnabledForLinger = true
    private var neuralDenoiser: (any NeuralAudioDenoiser)?
    private var loadedNeuralDenoiserModel: NeuralDenoiserModel?
    private var neuralVAD: NeuralSpeechVAD?
    private var vadInputNormalizer = VADInputLevelNormalizer()
    private var neuralVADLoaded = false
    private var neuralDenoiserEnabledForRecording = false
    private var neuralVADEnabledForRecording = false
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

    private var startTime: CFAbsoluteTime = 0
    private let lock = NSLock()
    private let converterLock = NSLock()
    private let chunkDeliveryQueue = DispatchQueue(
        label: "com.voicetyping.audio-recorder.chunks",
        qos: .userInteractive
    )
    private let chunkDeliveryQueueKey = DispatchSpecificKey<Void>()
    private let warmupQueue = DispatchQueue(
        label: "com.voicetyping.audio-recorder.warmup",
        qos: .userInitiated
    )

    private var recordingState = false
    /// Exactly one lifecycle transition (stop, cancel, linger release or
    /// teardown) owns the engine while this is true. Only that owner stops the
    /// engine, removes the tap, drains tap callbacks and resets DSP state;
    /// requests arriving meanwhile only record their intent below.
    private var isStopping = false
    /// Entered when a transition begins and left when it ends, so a cancel can
    /// wait for the in-flight owner instead of racing it. Replaced per transition.
    private var transitionCompletion = DispatchGroup()
    /// Teardown requested while another transition owned the engine.
    private var teardownRequested = false
    /// Linger release requested while a stop owned the engine.
    private var lingerReleaseRequested = false
    private var inputTapInstalled = false
    private var activeTapCallbacks = DispatchGroup()
    private var deliveryGeneration: UInt64 = 0
    private var cancelledDeliveryGeneration: UInt64?

    private var chunkCallback: ((Data) -> Void)?
    private var firstAudioBufferCallback: (() -> Void)?
    private var accumulatedPCM: Data = Data()
    private var accumulatedPCMOffset = 0
    private var bufferedPCMData: Data = Data()
    private var currentPower: Float = -160.0
    private var currentSpeechProbability: Float? = nil
    private var processingModeForRecording: RecordingAudioProcessingMode = .none
    private var hasDeliveredInitialStreamingChunk = false
    private var warmupGeneration: UInt64 = 0
    private var lastAudioBufferAt: TimeInterval = 0
    private var lastRecoveryAt: TimeInterval = 0
    private var recoveryCountInSession = 0
    private var isRecoveringEngine = false
    private var stallWatchdogTimer: DispatchSourceTimer?
    private var lingerPolicy = MicrophoneLingerPolicy(lingerSeconds: 0)
    private var lingerTimer: DispatchSourceTimer?
    private var isLingering = false
    private var digitalSilenceDetector = DigitalSilenceDetector()
    private var overloadTracker = AudioOverloadTracker()
    private let watchdogQueue = DispatchQueue(label: "com.voicetyping.audio-recorder.watchdog", qos: .utility)
    private var configChangeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    private static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if env["XCTestBundlePath"] != nil { return true }
        return NSClassFromString("XCTestCase") != nil
    }()

    /// Çift eşikli konuşma kapısı. `currentPower` zaten her tamponda
    /// hesaplandığı için kapıyı beslemek ek analiz maliyeti getirmez.
    private var speechGate = SpeechGate()

    // İlk 20 ms'yi (DPDFNet'in ilk 100 ms tap çıkışı ~30 ms'yi anında aşar) hemen
    // sağlayıcıya gönder; devamında 100 ms paketler ağ ve tahsis maliyetini düşük tutar.
    // Böylece ikinci CoreAudio tap'i beklenmeden ilk tanıma ~100 ms erken başlar.
    static let initialStreamingChunkByteCount = 640 // 20ms @ 16kHz, mono, Int16
    static let streamingChunkByteCount = 3200 // 100ms @ 16kHz, mono, Int16

    /// Bu özellik eski public API ile aynı okunabilir yüzeyi korur; değeri
    /// lock üzerinden okunduğu için AVAudioEngine callback'i ile stop yarışmaz.
    public var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recordingState
    }

    /// True while the recorder is still draining callbacks or finalizing a stop.
    public var isStoppingRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopping
    }

    /// Menüden başlatılan kayıtlarda da minimum süre kontrolünün klavye
    /// tetikleyicisiyle aynı çalışması için anlık kayıt süresini döner.
    public func currentRecordingDuration() -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return 0.0 }
        return max(0.0, CFAbsoluteTimeGetCurrent() - startTime)
    }

    /// Kayıt esnasında son ses tamponunun alınmasından bu yana geçen süre (sn).
    public func lastBufferAge() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return 0.0 }
        return max(0.0, ProcessInfo.processInfo.systemUptime - lastAudioBufferAt)
    }

    // MARK: - Donanım Dinleyicisi (Default Input Device & Sleep)

    private var defaultInputDevicePropertyAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?

    override private init() {
        super.init()
        chunkDeliveryQueue.setSpecific(key: chunkDeliveryQueueKey, value: ())
        setupHardwareListeners()
    }

    private func unconsumedAccumulatedPCM() -> Data {
        guard accumulatedPCMOffset < accumulatedPCM.count else { return Data() }
        return accumulatedPCM.subdata(in: accumulatedPCMOffset..<accumulatedPCM.count)
    }

    /// Tüketilmiş streaming verisini yalnızca seyrek aralıklarla öne alır.
    /// Böylece her 100ms blokta O(n) removeFirst maliyeti oluşmaz.
    private func compactAccumulatedPCMIfNeeded() {
        guard accumulatedPCMOffset > 0 else { return }

        if accumulatedPCMOffset == accumulatedPCM.count {
            accumulatedPCM.removeAll(keepingCapacity: true)
            accumulatedPCMOffset = 0
        } else if accumulatedPCMOffset >= 64 * 1024 && accumulatedPCMOffset * 2 >= accumulatedPCM.count {
            accumulatedPCM.removeSubrange(0..<accumulatedPCMOffset)
            accumulatedPCMOffset = 0
        }
    }

    /// Invalidates all queued deliveries for the current recording. Preserve the
    /// original generation marker across repeated cancel requests so the stop
    /// owner can still recognize that its session was cancelled.
    private func invalidateCurrentDeliveryLocked() {
        guard cancelledDeliveryGeneration == nil else { return }
        cancelledDeliveryGeneration = deliveryGeneration
        deliveryGeneration &+= 1
    }

    /// Caller must hold `lock`, must have checked that no transition is running,
    /// and must end the transition exactly once with `endTransition`.
    private func beginTransitionLocked() {
        assert(!isStopping, "Only one recorder lifecycle transition may own the engine.")
        let completion = DispatchGroup()
        completion.enter()
        transitionCompletion = completion
        isStopping = true
    }

    /// Caller must hold `lock`; tap callbacks of the session must be drained.
    private func resetSessionStateLocked() {
        chunkCallback = nil
        firstAudioBufferCallback = nil
        accumulatedPCM = Data()
        accumulatedPCMOffset = 0
        bufferedPCMData = Data()
        currentPower = -160.0
        currentSpeechProbability = nil
        processingModeForRecording = .none
        neuralDenoiserEnabledForRecording = false
        neuralVADEnabledForRecording = false
        hasDeliveredInitialStreamingChunk = false
        activeTapCallbacks = DispatchGroup()
    }

    /// Caller must hold `lock`; the engine must already be stopped without a tap.
    private func releaseGraphLocked() {
        audioEngine = nil
        audioConverter = nil
        conversionBuffer = nil
        preparedHardwareFormat = nil
        voiceProcessingActive = false
        inputTapInstalled = false
    }

    /// Ends the transition owned by the caller. Requests recorded while the owner
    /// worked are applied here by that owner, so the engine is never stopped by
    /// two threads at once and a teardown is honored exactly once.
    /// - Parameters:
    ///   - session: Generation of the session finished by a stop, if any.
    ///   - lingerWindow: Set when the stop kept the engine running. The linger
    ///     is committed atomically with the end of the transition unless a
    ///     cancel, teardown or linger release arrived; otherwise the retained
    ///     engine is stopped before the transition ends.
    ///   - warmAfterwards: Prepare the stopped graph again for the next start.
    /// - Returns: Whether `session` was cancelled before the transition ended.
    @discardableResult
    private func endTransition(
        session: UInt64? = nil,
        lingerWindow: TimeInterval? = nil,
        warmAfterwards: Bool
    ) -> Bool {
        lock.lock()
        if let lingerWindow {
            let cancelled = session.map { cancelledDeliveryGeneration == $0 } ?? false
            if !cancelled && !teardownRequested && !lingerReleaseRequested {
                isLingering = true
                scheduleLingerExpirationLocked(after: lingerWindow)
                finishTransitionLocked()
                lock.unlock()
                return false
            }
            let retainedEngine = audioEngine
            lock.unlock()
            stopEngine(retainedEngine, removeTap: false)
            lock.lock()
        }

        var releasedGraph = false
        if teardownRequested {
            let engine = audioEngine
            let removeTap = inputTapInstalled
            let callbackGroup = activeTapCallbacks
            inputTapInstalled = false
            lock.unlock()

            stopEngine(engine, removeTap: removeTap)
            callbackGroup.wait()
            converterLock.lock()
            preRollBuffer.reset()
            neuralDenoiser?.reset()
            neuralVAD?.reset()
            vadInputNormalizer.reset()
            converterLock.unlock()

            lock.lock()
            releaseGraphLocked()
            releasedGraph = true
        }

        let cancelled = session.map { cancelledDeliveryGeneration == $0 } ?? false
        let warmGeneration = warmupGeneration
        finishTransitionLocked()
        lock.unlock()

        if warmAfterwards && !releasedGraph {
            // Stop uninitializes the graph; prepare it again off the hot path.
            warm(generation: warmGeneration)
        }
        return cancelled
    }

    /// Caller must hold `lock`. Any teardown or linger release requested during
    /// the transition has been satisfied by its owner at this point.
    private func finishTransitionLocked() {
        teardownRequested = false
        lingerReleaseRequested = false
        // Queued deliveries of an invalidated session stay stale after the marker
        // is cleared, because invalidation already advanced `deliveryGeneration`.
        cancelledDeliveryGeneration = nil
        isStopping = false
        // Leaving under `lock` ties the group to this transition: a waiter
        // registered while `isStopping` was true can never wait for a later one.
        transitionCompletion.leave()
    }

    private func enqueueReadyChunks(
        _ chunks: [Data],
        callback: @escaping (Data) -> Void,
        generation: UInt64
    ) {
        for chunk in chunks {
            chunkDeliveryQueue.async { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                let shouldDeliver = self.deliveryGeneration == generation &&
                    self.cancelledDeliveryGeneration != generation
                self.lock.unlock()

                if shouldDeliver {
                    callback(chunk)
                }
            }
        }
    }

    private func flushChunkDeliveryQueue() {
        // Bir chunk callback'i içinden stop/cancel çağrılırsa aynı seri kuyruğa
        // sync yapmak deadlock yaratır. Bu durumda mevcut callback tamamlandıktan
        // sonra kuyruğun doğal FIFO sırası devam eder.
        guard DispatchQueue.getSpecific(key: chunkDeliveryQueueKey) == nil else { return }
        chunkDeliveryQueue.sync {}
    }

    private func deliverRemainingChunk(
        _ chunk: Data,
        callback: @escaping (Data) -> Void,
        generation: UInt64
    ) {
        guard !chunk.isEmpty else { return }

        let delivery = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let shouldDeliver = self.deliveryGeneration == generation &&
                self.cancelledDeliveryGeneration != generation
            self.lock.unlock()

            if shouldDeliver {
                callback(chunk)
            }
        }

        if DispatchQueue.getSpecific(key: chunkDeliveryQueueKey) != nil {
            // stop() bir callback içinden çağrıldıysa mevcut callback'in önüne
            // geçmemesi için kalan parçayı kuyruğun sonuna bırak.
            chunkDeliveryQueue.async(execute: delivery)
        } else {
            chunkDeliveryQueue.sync(execute: delivery)
        }
    }

    private func stopEngine(_ engine: AVAudioEngine?, removeTap: Bool) {
        guard let engine = engine else { return }
        if removeTap {
            // Önce tap'i kaldırmak, stop ile aynı anda yeni callback başlamasını
            // engeller; aktif callback'ler ayrıca DispatchGroup ile beklenir.
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
    }

    deinit {
        removeHardwareListeners()
        cleanTeardown()
    }

    // MARK: - Donanım Değişimi & Uyku Dinleyicileri (Active Mic Recovery)

    private func setupHardwareListeners() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultDeviceChanged()
        }
        self.deviceListenerBlock = block

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInputDevicePropertyAddress,
            DispatchQueue.main,
            block
        )
        if status != noErr {
            print("[AudioRecorder] ⚠️ CoreAudio default input device dinleyicisi eklenemedi: \(status)")
        }

        // Sistem uykuya geçerken donanımı temizle
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            print("[AudioRecorder] 💤 Sistem uykuya geçiyor, ses motoru kapatılıyor.")
            self?.cleanTeardown()
        }

        // CoreAudio yapılandırması değişirse (AirPods/Bluetooth geçişi, örnekleme değişimi)
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleEngineConfigurationChange(notification)
        }
    }

    private func removeHardwareListeners() {
        if let block = deviceListenerBlock {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultInputDevicePropertyAddress,
                DispatchQueue.main,
                block
            )
            deviceListenerBlock = nil
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
    }

    private func handleDefaultDeviceChanged() {
        print("[AudioRecorder] 🔄 Sistem varsayılan mikrofonu değişti (AirPods/Bluetooth/Dahili).")
        lock.lock()
        let recording = recordingState
        lock.unlock()

        if !recording {
            // Boşta veya ılık moddaysa motoru kapat, bir sonraki kayıtta yeni mikrofona anında bağlanacak
            cleanTeardown()
        } else {
            print("[AudioRecorder] 🔄 Aktif kayıt esnasında mikrofon değişti; motor kesintisiz yenileniyor.")
            recoverActiveRecordingIfNeeded(reason: "varsayılan mikrofon değişimi")
        }
    }

    private func handleEngineConfigurationChange(_ notification: Notification) {
        lock.lock()
        let recording = recordingState
        let activeEngine = audioEngine
        lock.unlock()
        guard recording else { return }
        if let source = notification.object as? AVAudioEngine, let activeEngine, source !== activeEngine {
            return
        }
        recoverActiveRecordingIfNeeded(reason: "AVAudioEngine yapılandırma değişimi")
    }

    private func startStallWatchdogLocked() {
        stallWatchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.checkForAudioStall()
        }
        stallWatchdogTimer = timer
        timer.resume()
    }

    public func currentInputHardwareInfo() -> InputHardwareInfo {
        lock.lock()
        let vpActive = voiceProcessingActive
        let cachedSR = preparedHardwareFormat?.sampleRate ?? 0
        let cachedCh = Int(preparedHardwareFormat?.channelCount ?? 0)
        lock.unlock()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let devStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard devStatus == noErr, deviceID != kAudioObjectUnknown else {
            return InputHardwareInfo(
                deviceID: AudioDeviceID(kAudioObjectUnknown),
                name: "Bilinmeyen Mikrofon",
                sampleRate: cachedSR,
                channelCount: cachedCh,
                transportLabel: "Bilinmiyor",
                isBluetooth: false,
                hardwareGainScalar: nil,
                voiceProcessingActive: vpActive
            )
        }

        var nameUnmanaged: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let deviceName: String
        let nameStatus = withUnsafeMutablePointer(to: &nameUnmanaged) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
        }
        if nameStatus == noErr,
           let resolvedName = nameUnmanaged?.takeRetainedValue() as String? {
            deviceName = resolvedName
        } else {
            deviceName = "Sistem Mikrofonu"
        }

        var sr: Float64 = cachedSR
        var srSize = UInt32(MemoryLayout<Float64>.size)
        var srAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &srAddr, 0, nil, &srSize, &sr)

        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transportType)
        let isBT = transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
        let transportLabel: String
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: transportLabel = "Dahili"
        case kAudioDeviceTransportTypeUSB: transportLabel = "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: transportLabel = "Bluetooth"
        default: transportLabel = "Ses Aygıtı"
        }

        var hwGain: Float?
        for element in [UInt32(kAudioObjectPropertyElementMain), 1, 2] {
            var gainVal: Float32 = 0
            var gainSize = UInt32(MemoryLayout<Float32>.size)
            var gainAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: element
            )
            if AudioObjectHasProperty(deviceID, &gainAddr),
               AudioObjectGetPropertyData(deviceID, &gainAddr, 0, nil, &gainSize, &gainVal) == noErr {
                hwGain = gainVal
                break
            }
        }

        return InputHardwareInfo(
            deviceID: deviceID,
            name: deviceName,
            sampleRate: sr,
            channelCount: max(1, cachedCh),
            transportLabel: transportLabel,
            isBluetooth: isBT,
            hardwareGainScalar: hwGain,
            voiceProcessingActive: vpActive
        )
    }

    @discardableResult
    public func setDefaultInputHardwareGain(_ scalar: Float) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return false
        }

        var clamped = Float32(max(0.05, min(1.0, scalar)))
        let gainSize = UInt32(MemoryLayout<Float32>.size)
        var anySet = false
        for element in [UInt32(kAudioObjectPropertyElementMain), 1, 2] {
            var gainAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: element
            )
            var isSettable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &gainAddr),
               AudioObjectIsPropertySettable(deviceID, &gainAddr, &isSettable) == noErr,
               isSettable.boolValue {
                if AudioObjectSetPropertyData(deviceID, &gainAddr, 0, nil, gainSize, &clamped) == noErr {
                    anySet = true
                }
            }
        }
        return anySet
    }

    private static func isDefaultInputBluetooth() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return false
        }

        var transportAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transportType: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            deviceID,
            &transportAddress,
            0,
            nil,
            &transportSize,
            &transportType
        ) == noErr else {
            return false
        }
        return transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    private func scheduleLingerExpirationLocked(after delay: TimeInterval) {
        lingerTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + max(0.5, delay))
        timer.setEventHandler { [weak self] in
            self?.releaseLinger()
        }
        lingerTimer = timer
        timer.resume()
    }

    /// Boşta sıcak bekleyen (linger) mikrofon motorunu kapatır ve bir sonraki kayıt için grafı hazırlar.
    public func releaseLinger() {
        lock.lock()
        lingerTimer?.cancel()
        lingerTimer = nil
        lingerPolicy.clear()
        if isStopping {
            // The running transition owns the engine; a stop finishing right now
            // must not commit a linger that has just been released.
            lingerReleaseRequested = true
            lock.unlock()
            return
        }
        guard isLingering, !recordingState else {
            isLingering = false
            lock.unlock()
            return
        }
        isLingering = false
        beginTransitionLocked()
        let engine = audioEngine
        let callbackGroup = activeTapCallbacks
        lock.unlock()

        stopEngine(engine, removeTap: false)
        callbackGroup.wait()
        converterLock.lock()
        preRollBuffer.reset()
        converterLock.unlock()
        endTransition(warmAfterwards: true)
    }

    private func stopStallWatchdogLocked() {
        stallWatchdogTimer?.cancel()
        stallWatchdogTimer = nil
    }

    private func checkForAudioStall() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldRecover = recordingState
            && !isStopping
            && !isRecoveringEngine
            && (now - lastAudioBufferAt) >= 1.2
        lock.unlock()
        if shouldRecover {
            recoverActiveRecordingIfNeeded(reason: "ses akışı duraklaması (watchdog)")
        }
    }

    /// Aktif kayıt tamponlarını, akış geri çağrılarını ve oturum kimliğini koruyarak
    /// ses motorunu yeniden kurar (uzun konuşmalarda Bluetooth/CoreAudio kesintilerini önler).
    private func recoverActiveRecordingIfNeeded(reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard recordingState, !isStopping, !isRecoveringEngine else {
            lock.unlock()
            return
        }
        guard recoveryCountInSession < 5, (now - lastRecoveryAt) >= 1.5 else {
            lock.unlock()
            return
        }
        isRecoveringEngine = true
        lastRecoveryAt = now
        recoveryCountInSession += 1
        let attempt = recoveryCountInSession
        let gap = max(0.0, now - lastAudioBufferAt)
        let generation = deliveryGeneration
        let callback = chunkCallback
        let oldEngine = audioEngine
        let hadTap = inputTapInstalled
        inputTapInstalled = false
        audioEngine = nil
        audioConverter = nil
        conversionBuffer = nil
        preparedHardwareFormat = nil
        voiceProcessingActive = false
        lock.unlock()

        stopEngine(oldEngine, removeTap: hadTap)

        // Kısa donanım duraklamalarında (50ms..250ms) akış zaman çizelgesini korumak için
        // eşdeğer miktarda PCM16 sessizlik dolgusu ekle.
        var padChunks: [Data]? = nil
        var padCallback: ((Data) -> Void)? = nil

        lock.lock()
        defer {
            isRecoveringEngine = false
            lock.unlock()
        }
        guard recordingState, !isStopping, deliveryGeneration == generation else {
            return
        }

        if gap >= 0.05 && gap <= 0.25 {
            let silenceSamples = Int((gap * 16_000.0).rounded())
            let silenceBytes = silenceSamples * MemoryLayout<Int16>.size
            if silenceBytes > 0 {
                let silence = Data(count: silenceBytes)
                bufferedPCMData.append(silence)
                if let cb = callback {
                    accumulatedPCM.append(silence)
                    while accumulatedPCM.count - accumulatedPCMOffset >= Self.streamingChunkByteCount {
                        let start = accumulatedPCMOffset
                        let end = start + Self.streamingChunkByteCount
                        if padChunks == nil { padChunks = [] }
                        padChunks?.append(accumulatedPCM.subdata(in: start..<end))
                        accumulatedPCMOffset = end
                        hasDeliveredInitialStreamingChunk = true
                    }
                    compactAccumulatedPCMIfNeeded()
                    padCallback = cb
                }
            }
        }

        guard preparePipelineLocked(), let newEngine = audioEngine else {
            print("[AudioRecorder] ⚠️ Motor kurtarma hazırlığı başarısız (\(reason), #\(attempt)).")
            return
        }

        do {
            try newEngine.start()
            lastAudioBufferAt = ProcessInfo.processInfo.systemUptime
            print("[AudioRecorder] ✅ Aktif kayıt motoru kurtarıldı (\(reason), #\(attempt)).")
        } catch {
            print("[AudioRecorder] ⚠️ Aktif kayıt motoru yeniden başlatılamadı (\(reason)): \(error.localizedDescription)")
        }

        if let cb = padCallback, let chunks = padChunks, !chunks.isEmpty {
            enqueueReadyChunks(chunks, callback: cb, generation: generation)
        }
    }

    // MARK: - Kayıt Başlatma & Sıfır Gecikmeli Uyanma (Instant Warm Start)

    /// Sinirsel ses modellerini (Accelerate Silero VAD v6 + seçili CoreML DPDFNet/GTCRN temizleyici) belleğe yükler.
    /// Arka planda `warm()` sırasında çağrıldığı için kısayola basıldığında sıfır yükleme gecikmesi sağlar;
    /// kullanıcı Ayarlar'dan modeli değiştirirse bir sonraki ısınmada veya kayıtta seçili modeli yükler.
    private func prewarmNeuralModelsIfNeeded() {
        guard !Self.isRunningTests else { return }
        let desiredModel = NeuralDenoiserModel.resolve(ConfigManager.shared.config.neural_denoiser_model)
        converterLock.lock()
        defer { converterLock.unlock() }
        if !neuralVADLoaded {
            neuralVAD = NeuralSpeechVAD.loadBundled()
            neuralVADLoaded = true
        }
        if loadedNeuralDenoiserModel != desiredModel {
            switch desiredModel {
            case .dpdfnet:
                if let dpdfnet = StreamingDPDFNetDenoiser.loadBundled() {
                    neuralDenoiser = dpdfnet
                    loadedNeuralDenoiserModel = .dpdfnet
                } else if let gtcrn = StreamingNeuralDenoiser.loadBundled() {
                    neuralDenoiser = gtcrn
                    loadedNeuralDenoiserModel = .dpdfnet
                } else {
                    neuralDenoiser = nil
                    loadedNeuralDenoiserModel = .dpdfnet
                }
            case .gtcrn:
                if let gtcrn = StreamingNeuralDenoiser.loadBundled() {
                    neuralDenoiser = gtcrn
                    loadedNeuralDenoiserModel = .gtcrn
                } else if let dpdfnet = StreamingDPDFNetDenoiser.loadBundled() {
                    neuralDenoiser = dpdfnet
                    loadedNeuralDenoiserModel = .gtcrn
                } else {
                    neuralDenoiser = nil
                    loadedNeuralDenoiserModel = .gtcrn
                }
            }
            TinyASRTranscriber.reclaimFreedMemory()
        }
    }

    /// CoreAudio graph'ını mikrofonu çalıştırmadan hazırlar. `engine.start()`
    /// çağrılmadığı için boşta mikrofon kullanılmaz; yalnız allocation, format,
    /// converter, CoreML model yüklemesi ve tap kurulumu kayıt hot path'inden çıkarılır.
    public func warm() {
        lock.lock()
        let generation = warmupGeneration
        lock.unlock()
        warm(generation: generation)
    }

    private func warm(generation: UInt64) {
        warmupQueue.async { [weak self] in
            guard let self else { return }
            self.prewarmNeuralModelsIfNeeded()
            self.lock.lock()
            guard self.warmupGeneration == generation,
                  !self.recordingState,
                  !self.isStopping else {
                self.lock.unlock()
                return
            }
            _ = self.preparePipelineLocked()
            self.lock.unlock()
        }
    }

    public var isWarm: Bool {
        lock.lock()
        defer { lock.unlock() }
        return audioEngine != nil && audioConverter != nil && conversionBuffer != nil && inputTapInstalled
    }

    private func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate &&
        lhs.channelCount == rhs.channelCount &&
        lhs.commonFormat == rhs.commonFormat &&
        lhs.isInterleaved == rhs.isInterleaved
    }

    /// Çağıran `lock` sahibi olmalıdır.
    private func preparePipelineLocked() -> Bool {
        let dspMode = Self.isRunningTests
            ? MicrophoneProcessingMode.raw
            : MicrophoneProcessingMode.resolve(ConfigManager.shared.config.microphone_processing_mode)
        let wantVP = !Self.isRunningTests && (dspMode == .appleVoiceProcessing)

        if let engine = audioEngine,
           let preparedFormat = preparedHardwareFormat,
           audioConverter != nil,
           conversionBuffer != nil,
           inputTapInstalled,
           voiceProcessingActive == wantVP {
            let currentFormat = engine.inputNode.outputFormat(forBus: 0)
            if currentFormat.sampleRate > 0,
               currentFormat.channelCount > 0,
               formatsMatch(currentFormat, preparedFormat) {
                engine.prepare()
                return true
            }
        }

        if inputTapInstalled, let oldEngine = audioEngine {
            oldEngine.inputNode.removeTap(onBus: 0)
        }
        audioEngine?.stop()
        inputTapInstalled = false
        audioEngine = nil
        audioConverter = nil
        conversionBuffer = nil
        preparedHardwareFormat = nil
        voiceProcessingActive = false

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        var vpActive = false
        if wantVP {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                inputNode.isVoiceProcessingAGCEnabled = true
                if #available(macOS 14.0, *) {
                    inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                        enableAdvancedDucking: false,
                        duckingLevel: .min
                    )
                }
                vpActive = true
            } catch {
                vpActive = false
                print("[AudioRecorder] ℹ️ Apple Voice Processing etkinleştirilemedi, standart moda geçiliyor: \(error.localizedDescription)")
            }
        }

        let hwBusFormat = inputNode.outputFormat(forBus: 0)
        guard hwBusFormat.sampleRate > 0 && hwBusFormat.channelCount > 0 else {
            print("[Hata] Geçersiz mikrofon ses formatı: \(hwBusFormat)")
            return false
        }

        // installTap formatı mutlaka inputNode.outputFormat(forBus: 0) kanal sayısıyla
        // eşleşmelidir; aksi halde AVAudioEngine Objective-C istisnası fırlatır.
        // VoiceProcessingIO çok kanallı format döndürdüğünde birincil ses kanalı (0)
        // AVAudioConverter.channelMap üzerinden temizce çıkarılır.
        let tapFormat = hwBusFormat

        guard let converter = AVAudioConverter(from: tapFormat, to: targetFormat) else {
            print("[Hata] Ses dönüştürücü oluşturulamadı: \(tapFormat) -> \(targetFormat)")
            return false
        }
        if vpActive && tapFormat.channelCount > 1 {
            converter.channelMap = [0]
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        highPassFilter.configure(sampleRate: tapFormat.sampleRate, cutoffHz: 80.0)

        // Daha ince 1024 örnek (~21 ms @ 48 kHz) tap bloğu: kapanışta CoreAudio
        // tamponunda hapsolabilecek son hece miktarını yarıya indirir.
        let tapBufferSize: AVAudioFrameCount = 1024
        let outputFrameCapacity = AVAudioFrameCount(
            max(4096, Int(ceil(Double(tapBufferSize) * targetFormat.sampleRate / tapFormat.sampleRate)) + 512)
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputFrameCapacity
        ) else {
            print("[Hata] Ses dönüşüm tamponu oluşturulamadı.")
            return false
        }

        audioEngine = engine
        audioConverter = converter
        conversionBuffer = outputBuffer
        preparedHardwareFormat = tapFormat
        voiceProcessingActive = vpActive

        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: tapFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer)
        }
        inputTapInstalled = true
        engine.prepare()
        return true
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer) {
        // Stop ile callback'in başlangıcı arasında yarış olursa yalnız callback'e
        // girmiş oturum DispatchGroup'a katılır; sıcak bekleme (linger) sırasında
        // yalnızca ön-tampon (pre-roll) doldurulur, ML modelleri boşta çalıştırılmaz.
        lock.lock()
        let isActiveRecording = recordingState
        let isLingerPreRoll = !isActiveRecording && isLingering && preRollEnabledForLinger
        guard isActiveRecording || isLingerPreRoll else {
            lock.unlock()
            return
        }
        let callbackGroup = activeTapCallbacks
        let applyHighPass = highPassEnabledForRecording
        let vpActive = voiceProcessingActive

        if isLingerPreRoll {
            callbackGroup.enter()
            lock.unlock()
            defer { callbackGroup.leave() }

            converterLock.lock()
            if let converter = audioConverter, let outputBuffer = conversionBuffer {
                applyHighPassIfNeeded(to: buffer, enabled: applyHighPass, voiceProcessingActive: vpActive)
                if let rawChunk = convertBufferToPCM16(buffer: buffer, converter: converter, outputBuffer: outputBuffer).chunk {
                    preRollBuffer.append(pcm16Data: rawChunk)
                }
            }
            converterLock.unlock()
            return
        }

        lastAudioBufferAt = ProcessInfo.processInfo.systemUptime
        let generation = deliveryGeneration
        let boostEnabled = processingModeForRecording == .realtimeBoost
        let denoiserEnabled = neuralDenoiserEnabledForRecording
        let vadEnabled = neuralVADEnabledForRecording
        let firstAudioCallback = firstAudioBufferCallback
        firstAudioBufferCallback = nil
        callbackGroup.enter()
        lock.unlock()
        firstAudioCallback?()
        defer { callbackGroup.leave() }

        // Converter ve yeniden kullanılan buffer tek sahipli kalır. Provider
        // callback'leri bu kritik bölümün dışında ayrı seri kuyruğa teslim edilir.
        converterLock.lock()
        guard let converter = audioConverter, let outputBuffer = conversionBuffer else {
            converterLock.unlock()
            return
        }

        applyHighPassIfNeeded(to: buffer, enabled: applyHighPass, voiceProcessingActive: vpActive)

        let metrics = calculatePowerAndPeak(buffer: buffer)
        let calculatedPower = metrics.powerDB
        let maxAbsSample = metrics.maxAbs
        let conversion = convertBufferToPCM16(buffer: buffer, converter: converter, outputBuffer: outputBuffer)
        let rawChunk = conversion.chunk

        var readyChunks: [Data]? = nil
        var localCallback: ((Data) -> Void)? = nil
        var overloadBurst: Int? = nil
        var shouldRecoverDeadMic = false
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let bufferDuration = Double(buffer.frameLength) / max(1.0, buffer.format.sampleRate)

        if conversion.hadError {
            lock.lock()
            overloadBurst = overloadTracker.record(at: nowUptime)
            lock.unlock()
        }

        if let rawChunk {
            // 1. Sinirsel gürültü temizleme (DPDFNet veya GTCRN · yalnızca Standart modda, Boost'tan ÖNCE)
            let denoisedChunk: Data
            if denoiserEnabled, let denoiser = neuralDenoiser {
                denoisedChunk = denoiser.processPCM16(rawChunk)
            } else {
                denoisedChunk = rawChunk
            }

            // 2. Silero VAD v6 sinirsel insan sesi algılama (temizlenmiş 16 kHz sinyal üzerinde).
            // Denoiser ilk 40-50 ms öngörü dolgusunu biriktirirken boş dönüyorsa aynı sesi ham olarak
            // tekrar beslemek yerine son olasılığı koru; böylece VAD LSTM durumu çift örnek görmez.
            let vadProbability: Float?
            if vadEnabled, let vad = neuralVAD {
                if !denoisedChunk.isEmpty {
                    vadProbability = vad.processPCM16(denoisedChunk, normalizer: &vadInputNormalizer)
                } else if !denoiserEnabled {
                    vadProbability = vad.processPCM16(rawChunk, normalizer: &vadInputNormalizer)
                } else {
                    vadProbability = vad.latestProbability
                }
            } else {
                vadProbability = nil
            }

            // 3. Gerçek zamanlı kazanç (AGC + Tanh Limiter) — temiz ses üzerinde çalışır
            let chunk: Data
            if denoisedChunk.isEmpty {
                chunk = Data()
            } else {
                chunk = boostEnabled
                    ? MicrophoneBoostProcessor.shared.processPCM16Data(denoisedChunk, enabled: true)
                    : denoisedChunk
            }

            lock.lock()
            let cancelled = cancelledDeliveryGeneration == generation
            if !cancelled {
                currentPower = calculatedPower
                currentSpeechProbability = vadProbability
                if digitalSilenceDetector.observe(bufferDuration: bufferDuration, maxAbsSample: maxAbsSample),
                   !isRecoveringEngine, !isStopping {
                    shouldRecoverDeadMic = true
                }
                // Kapıyı ham güç + sinirsel VAD olasılığıyla besle.
                speechGate.update(
                    powerDB: calculatedPower,
                    now: nowUptime,
                    isRecording: recordingState,
                    speechProbability: vadProbability
                )
                if !chunk.isEmpty {
                    bufferedPCMData.append(chunk)
                    if let callback = chunkCallback {
                        accumulatedPCM.append(chunk)
                        while true {
                            let requiredBytes = hasDeliveredInitialStreamingChunk
                                ? Self.streamingChunkByteCount
                                : Self.initialStreamingChunkByteCount
                            guard accumulatedPCM.count - accumulatedPCMOffset >= requiredBytes else { break }
                            let start = accumulatedPCMOffset
                            let end = start + requiredBytes
                            if readyChunks == nil { readyChunks = [] }
                            readyChunks?.append(accumulatedPCM.subdata(in: start..<end))
                            accumulatedPCMOffset = end
                            hasDeliveredInitialStreamingChunk = true
                        }
                        compactAccumulatedPCMIfNeeded()
                        localCallback = callback
                    }
                }
            }
            lock.unlock()
        }
        converterLock.unlock()

        if let overloadBurst {
            print("[AudioRecorder] ⚠️ Ses dönüştürme aşırı yükü (\(overloadBurst) blok hatası).")
        }
        if shouldRecoverDeadMic {
            watchdogQueue.async { [weak self] in
                self?.recoverActiveRecordingIfNeeded(reason: "dijital sessizlik (dead mic)")
            }
        }
        if let callback = localCallback, let readyChunks, !readyChunks.isEmpty {
            enqueueReadyChunks(readyChunks, callback: callback, generation: generation)
        }
    }

    private func applyHighPassIfNeeded(
        to buffer: AVAudioPCMBuffer,
        enabled: Bool,
        voiceProcessingActive vpActive: Bool
    ) {
        guard enabled, let floatData = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        if vpActive || channelCount <= 1 {
            highPassFilter.processInPlace(floatData[0], count: frameCount, channel: 0, stride: 1)
        } else if buffer.format.isInterleaved {
            for ch in 0..<channelCount {
                highPassFilter.processInPlace(
                    floatData[0].advanced(by: ch),
                    count: frameCount,
                    channel: ch,
                    stride: channelCount
                )
            }
        } else {
            for ch in 0..<channelCount {
                highPassFilter.processInPlace(floatData[ch], count: frameCount, channel: ch, stride: 1)
            }
        }
    }

    private func convertBufferToPCM16(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        outputBuffer: AVAudioPCMBuffer
    ) -> (chunk: Data?, hadError: Bool) {
        outputBuffer.frameLength = 0
        var error: NSError?
        var haveData = true
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if haveData {
                haveData = false
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        let status = converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)
        let frameLength = outputBuffer.frameLength
        let chunk: Data?
        if (status == .haveData || status == .inputRanDry),
           frameLength > 0,
           let channelData = outputBuffer.int16ChannelData {
            chunk = Data(
                bytes: channelData[0],
                count: Int(frameLength) * MemoryLayout<Int16>.size
            )
        } else {
            chunk = nil
        }
        return (chunk, status == .error || error != nil)
    }

    public func start(
        onAudioChunk: ((Data) -> Void)? = nil,
        onFirstAudioBuffer: (() -> Void)? = nil,
        processingMode: RecordingAudioProcessingMode? = nil
    ) -> Bool {
        // CoreML modellerini lock dışında (warm() henüz bitmediyse) garanti altına al.
        prewarmNeuralModelsIfNeeded()

        var preRollReadyChunks: [Data]? = nil
        var preRollDeliveryGeneration: UInt64 = 0

        lock.lock()
        guard !recordingState, !isStopping else {
            lock.unlock()
            return false
        }
        lingerTimer?.cancel()
        lingerTimer = nil
        let wasLingering = isLingering
        isLingering = false
        lingerPolicy.markCaptureStarted()
        digitalSilenceDetector.reset()
        _ = overloadTracker.flush()

        let reusedWarmPipeline = audioEngine != nil && inputTapInstalled
        guard preparePipelineLocked(),
              let engine = audioEngine,
              let hwFormat = preparedHardwareFormat else {
            lock.unlock()
            return false
        }

        let cfg = ConfigManager.shared.config

        // İşleme planı kayıt başına snapshot alınır; realtime callback içinde
        // ConfigManager veya dosya/ayar erişimi yapılmaz. Batch ve canlı yollar
        // birbirini dışlar, böylece aynı PCM iki kez AGC'den geçmez.
        if let processingMode {
            processingModeForRecording = processingMode
        } else if onAudioChunk != nil {
            // Callback'li kullanım canlı akış sözleşmesidir; çağıran config'te
            // batch sağlayıcı seçili olsa bile final WAV ile stream aynı işlenmiş
            // PCM'i görmelidir.
            processingModeForRecording = cfg.enable_microphone_boost
                ? .realtimeBoost
                : .none
        } else {
            processingModeForRecording = RecordingAudioProcessingMode.resolve(config: cfg)
        }
        chunkCallback = onAudioChunk
        firstAudioBufferCallback = onFirstAudioBuffer
        accumulatedPCM = Data()
        accumulatedPCM.reserveCapacity(64 * 1024)
        accumulatedPCMOffset = 0
        bufferedPCMData = Data()
        bufferedPCMData.reserveCapacity(320 * 1024)
        currentPower = -160.0
        currentSpeechProbability = nil
        hasDeliveredInitialStreamingChunk = false
        startTime = CFAbsoluteTimeGetCurrent()
        let nowUptime = ProcessInfo.processInfo.systemUptime
        lastAudioBufferAt = nowUptime
        lastRecoveryAt = 0
        recoveryCountInSession = 0
        isRecoveringEngine = false
        activeTapCallbacks = DispatchGroup()
        deliveryGeneration &+= 1
        preRollDeliveryGeneration = deliveryGeneration
        cancelledDeliveryGeneration = nil

        let dspMode = Self.isRunningTests
            ? MicrophoneProcessingMode.raw
            : MicrophoneProcessingMode.resolve(cfg.microphone_processing_mode)
        highPassEnabledForRecording = (dspMode != .raw) && cfg.enable_high_pass_filter
        let wantNeuralDenoiser = !Self.isRunningTests && (dspMode == .auto) && cfg.enable_neural_denoiser
        let wantNeuralVAD = !Self.isRunningTests && cfg.enable_neural_vad
        let wantPreRoll = !Self.isRunningTests && cfg.enable_pre_roll_buffer
        preRollEnabledForLinger = wantPreRoll
        let hotLingerReuse = wasLingering && engine.isRunning && reusedWarmPipeline

        var preRollProcessed = Data()
        var preRollVadProbability: Float? = nil
        var preRollDurationMs = 0

        converterLock.lock()
        if !hotLingerReuse {
            highPassFilter.reset()
            audioConverter?.reset()
            preRollBuffer.reset()
        }
        MicrophoneBoostProcessor.shared.reset()
        neuralDenoiser?.reset()
        neuralVAD?.reset()
        vadInputNormalizer.reset()
        let activeDenoiser = wantNeuralDenoiser && (neuralDenoiser != nil)
        let activeVAD = wantNeuralVAD && (neuralVAD != nil)
        neuralDenoiserEnabledForRecording = activeDenoiser
        neuralVADEnabledForRecording = activeVAD

        if hotLingerReuse && wantPreRoll && !preRollBuffer.isEmpty {
            let preRollRaw = preRollBuffer.drainPCM16Data()
            preRollDurationMs = Int((Double(preRollRaw.count / MemoryLayout<Int16>.size) / 16.0).rounded())
            if !preRollRaw.isEmpty {
                let denoised: Data
                if activeDenoiser, let denoiser = neuralDenoiser {
                    denoised = denoiser.processPCM16(preRollRaw)
                } else {
                    denoised = preRollRaw
                }
                if activeVAD, let vad = neuralVAD {
                    if !denoised.isEmpty {
                        preRollVadProbability = vad.processPCM16(denoised, normalizer: &vadInputNormalizer)
                    } else if !activeDenoiser {
                        preRollVadProbability = vad.processPCM16(preRollRaw, normalizer: &vadInputNormalizer)
                    }
                }
                if !denoised.isEmpty {
                    preRollProcessed = (processingModeForRecording == .realtimeBoost)
                        ? MicrophoneBoostProcessor.shared.processPCM16Data(denoised, enabled: true)
                        : denoised
                }
            }
        }
        converterLock.unlock()

        if !preRollProcessed.isEmpty {
            currentSpeechProbability = preRollVadProbability
            bufferedPCMData.append(preRollProcessed)
            if onAudioChunk != nil {
                accumulatedPCM.append(preRollProcessed)
                while true {
                    let requiredBytes = hasDeliveredInitialStreamingChunk
                        ? Self.streamingChunkByteCount
                        : Self.initialStreamingChunkByteCount
                    guard accumulatedPCM.count - accumulatedPCMOffset >= requiredBytes else { break }
                    let start = accumulatedPCMOffset
                    let end = start + requiredBytes
                    if preRollReadyChunks == nil { preRollReadyChunks = [] }
                    preRollReadyChunks?.append(accumulatedPCM.subdata(in: start..<end))
                    accumulatedPCMOffset = end
                    hasDeliveredInitialStreamingChunk = true
                }
                compactAccumulatedPCMIfNeeded()
            }
        }

        // İlk donanım callback'i engine.start() dönmeden gelebilir. Durumu önce
        // etkinleştirip lock'u start boyunca tuttuğumuzda callback doğru oturuma
        // bağlanır ve dönüşten hemen sonra ilerler; ilk tampon boşa atılmaz.
        recordingState = true
        do {
            if !engine.isRunning {
                try engine.start()
            }
            startStallWatchdogLocked()
            let mode = hotLingerReuse ? "hot-linger" : (reusedWarmPipeline ? "warm" : "cold")
            let denoiserLabel = activeDenoiser ? (neuralDenoiser?.modelName ?? "ON") : "OFF"
            print("[AudioRecorder] ✅ Mikrofon aktif [\(mode)] (\(Int(hwFormat.sampleRate))Hz, ch=\(hwFormat.channelCount), AppleVP=\(voiceProcessingActive ? "ON" : "OFF"), HPF80=\(highPassEnabledForRecording ? "ON" : "OFF"), Denoiser=\(denoiserLabel), SileroVAD=\(activeVAD ? "ON" : "OFF"), PreRoll=\(preRollDurationMs)ms).")
            lock.unlock()
            if let onAudioChunk, let preRollReadyChunks, !preRollReadyChunks.isEmpty {
                enqueueReadyChunks(preRollReadyChunks, callback: onAudioChunk, generation: preRollDeliveryGeneration)
            }
            return true
        } catch {
            recordingState = false
            stopStallWatchdogLocked()
            chunkCallback = nil
            firstAudioBufferCallback = nil
            accumulatedPCM = Data()
            accumulatedPCMOffset = 0
            bufferedPCMData = Data()
            currentPower = -160.0
            currentSpeechProbability = nil
            processingModeForRecording = .none
            neuralDenoiserEnabledForRecording = false
            neuralVADEnabledForRecording = false
            print("[AudioRecorder] ❌ Mikrofon motoru başlatılamadı: \(error.localizedDescription)")
            lock.unlock()
            return false
        }
    }

    /// Anlık mikrofon ses seviyesini (dB cinsinden) döner.
    public func averagePower() -> Float {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return -160.0 }
        return currentPower
    }

    /// Çift eşikli konuşma kapısının anlık durumu.
    ///
    /// HUD'nin "Henüz ses algılanmadı" / "Dinliyor" ayrımı buradan beslenir;
    /// tek bir dB eşiği yerine gerçek konuşma segmenti durumu kullanılır.
    public func speechGateState() -> SpeechGateState {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return .silent }
        return speechGate.state
    }

    /// Tuş bırakıldığında (adaptive post-roll) aktif konuşma olup olmadığını
    /// sinirsel VAD olasılığı, adaptif gürültü tabanı ve konuşma kapısıyla değerlendirir.
    public func isActivelySpeakingForPostRoll() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return false }
        return speechGate.isActivelySpeaking(
            powerDB: currentPower,
            speechProbability: currentSpeechProbability
        )
    }

    /// Anlık Silero VAD konuşma olasılığı (`[0, 1]`), devre dışıysa nil.
    public func speechProbability() -> Float? {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState else { return nil }
        return currentSpeechProbability
    }

    /// Adaptif gürültü tabanı (dBFS). Ayarlar ekranında tanılama için.
    public func noiseFloorDB() -> Float {
        lock.lock()
        defer { lock.unlock() }
        return speechGate.noiseFloorDB
    }

    /// Konuşma kapısını yeni bir kayıt oturumu için sıfırlar.
    /// Gürültü tabanı korunur (oda gürültüsü oturumlar arası değişmez).
    /// `config` verilirse kapı `vad_*` ayarlarıyla yeniden kurulur; gürültü
    /// tabanı yine korunur.
    public func resetSpeechGate(config: AppConfig? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let config {
            speechGate = SpeechGate(config: config, initialNoiseFloorDB: speechGate.noiseFloorDB)
        } else {
            speechGate.reset()
        }
    }

    // MARK: - Kayıt Durdurma ve Donanımı Anında Serbest Bırakma

    /// Values captured on the caller's thread when a stop is reserved. The
    /// background finalizer therefore never reads mutable app configuration, and
    /// it keeps the session identity even if a cancel advances the generation.
    private struct StopReservation {
        let duration: Double
        let generation: UInt64
        let lingerSeconds: Double
        let preRollEnabled: Bool
    }

    /// Reserves the active recording for exactly one stop owner. While the
    /// reservation is held `start()` fails, so a new session cannot overlap it.
    private func reserveStop() -> StopReservation? {
        lock.lock()
        defer { lock.unlock() }
        guard recordingState, !isStopping else { return nil }
        recordingState = false
        beginTransitionLocked()
        stopStallWatchdogLocked()
        return StopReservation(
            duration: max(0.0, CFAbsoluteTimeGetCurrent() - startTime),
            generation: deliveryGeneration,
            // Apple / CoreAudio standardı: kayıt bittiğinde mikrofon donanımı anında
            // kapatılır (turuncu gizlilik ışığı ve boşta güç tüketimi 0 sn); yalnız
            // AVAudioEngine grafı `engine.prepare()` ile hazır (warm) tutulur.
            lingerSeconds: 0.0,
            preRollEnabled: false
        )
    }

    /// Stops capture and finalizes the WAV away from the caller's thread.
    /// The stop reservation is made synchronously so another recording cannot
    /// start while this request is waiting for its worker to run.
    /// Completion is always delivered on the main queue.
    public func stopAsync(completion: @escaping (Data?, Double) -> Void) {
        guard let reservation = reserveStop() else {
            DispatchQueue.main.async { completion(nil, 0.0) }
            return
        }
        // The reserved transition must always end, so the worker retains the
        // recorder instead of capturing it weakly.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = self.finishStop(reservation)
            DispatchQueue.main.async {
                completion(result.data, result.duration)
            }
        }
    }

    public func stop() -> (data: Data?, duration: Double) {
        guard let reservation = reserveStop() else { return (nil, 0.0) }
        return finishStop(reservation)
    }

    /// Runs the stop transition held by `reservation`. The transition ends as
    /// soon as the session is drained; WAV preparation only touches local data,
    /// so neither a new recording nor a cancel has to wait for it.
    private func finishStop(_ reservation: StopReservation) -> (data: Data?, duration: Double) {
        let generation = reservation.generation
        // The route only matters when lingering is enabled; skip the CoreAudio query otherwise.
        let isBluetoothRoute = reservation.lingerSeconds > 0 && Self.isDefaultInputBluetooth()

        lock.lock()
        let flushedOverloads = overloadTracker.flush()
        lingerPolicy.lingerSeconds = reservation.lingerSeconds
        let lingerWindow = lingerPolicy.markCaptureEnded(
            at: ProcessInfo.processInfo.systemUptime,
            isBluetoothRoute: isBluetoothRoute
        )
        let shouldLingerEngine = !voiceProcessingActive && lingerWindow != nil && (audioEngine?.isRunning == true)
        let usedNeuralDenoiser = neuralDenoiserEnabledForRecording
        let boostEnabledForFlush = processingModeForRecording == .realtimeBoost
        preRollEnabledForLinger = reservation.preRollEnabled
        neuralDenoiserEnabledForRecording = false
        neuralVADEnabledForRecording = false
        let engine = audioEngine
        let callbackGroup = activeTapCallbacks
        lock.unlock()

        if flushedOverloads > 0 {
            print("[AudioRecorder] ℹ️ Oturumda toplam \(flushedOverloads) ses dönüştürme aşırı yükü kaydedildi.")
        }

        // Bluetooth veya linger kapalıyken motor anında serbest bırakılır;
        // dahili/kablolu mikrofonda linger açıksa bir sonraki kayıt sıfır gecikmeyle başlar.
        if !shouldLingerEngine {
            stopEngine(engine, removeTap: false)
        }
        callbackGroup.wait()

        // Sinirsel temizleyici açıksa kalan öngörü ve OLA kuyruğunu eksiksiz boşalt;
        // yeni linger oturumu için ön-tamponu temizle (eski kayıt kuyruğu sızmasın).
        var flushedTailChunk = Data()
        converterLock.lock()
        if usedNeuralDenoiser, let denoiser = neuralDenoiser {
            let tail = denoiser.flushPCM16()
            if !tail.isEmpty {
                flushedTailChunk = boostEnabledForFlush
                    ? MicrophoneBoostProcessor.shared.processPCM16Data(tail, enabled: true)
                    : tail
            }
        }
        preRollBuffer.reset()
        converterLock.unlock()

        flushChunkDeliveryQueue()

        lock.lock()
        if !flushedTailChunk.isEmpty {
            bufferedPCMData.append(flushedTailChunk)
            if chunkCallback != nil {
                accumulatedPCM.append(flushedTailChunk)
            }
        }
        let remainingCallback = chunkCallback
        let remainingChunk = unconsumedAccumulatedPCM()
        let fullPCM = bufferedPCMData
        let processingMode = processingModeForRecording
        resetSessionStateLocked()
        lock.unlock()

        // Hazır bloklar flush edildikten sonra kalan son parçayı ilet. A cancelled
        // session has a stale generation, so the delivery itself drops the chunk.
        if let cb = remainingCallback {
            deliverRemainingChunk(remainingChunk, callback: cb, generation: generation)
        }

        let cancelled = endTransition(
            session: generation,
            lingerWindow: shouldLingerEngine ? lingerWindow : nil,
            warmAfterwards: true
        )
        guard !cancelled else { return (nil, reservation.duration) }

        let preparation = Self.prepareRecordingPCM(
            fullPCM,
            processingMode: processingMode
        )
        let finalizedPCM = preparation.data
        if let report = preparation.report {
            print(
                "[AudioClarity] RMPN quality=\(report.quality.rawValue) " +
                "decision=\(report.decision.rawValue) " +
                "snr=\(String(format: "%.1f", report.estimatedSNRDB))dB " +
                "speechRMS=\(String(format: "%.5f", report.robustSpeechRMS)) " +
                "gain=\(String(format: "%.2f", report.appliedGain))x " +
                "clip=\(String(format: "%.3f", report.outputClippingRatio * 100))%"
            )
        }

        // Tamamlanmış kayıt, sessiz olsa bile geçerli bir WAV sonucudur.
        // Gönderim/sessizlik kararı kullanıcı akışını yöneten AppDelegate'e aittir.
        return (Self.finalizeRecordingPCM(finalizedPCM), reservation.duration)
    }

    public func cancel() {
        performCancel(asynchronously: false, completion: nil)
    }

    /// Cancels capture without blocking the caller (normally the main thread).
    /// Recorder state is reserved synchronously so a new recording cannot race
    /// it; completion runs on the main queue once the recorder is idle again.
    public func cancelAsync(completion: @escaping () -> Void) {
        performCancel(asynchronously: true, completion: completion)
    }

    private func performCancel(asynchronously: Bool, completion: (() -> Void)?) {
        lock.lock()
        lingerTimer?.cancel()
        lingerTimer = nil
        lingerPolicy.clear()

        if isStopping {
            // Another transition owns the engine. Invalidate its session so the
            // owner discards it and never commits a linger, and let that owner
            // finish instead of stopping the engine concurrently. A synchronous
            // cancel does not wait: it may run inside a callback the owner drains.
            invalidateCurrentDeliveryLocked()
            if asynchronously {
                // Registered under `lock`, so it fires exactly when this owner ends.
                transitionCompletion.notify(queue: .main) { completion?() }
                lock.unlock()
            } else {
                lock.unlock()
                completion?()
            }
            return
        }

        let wasRecording = recordingState
        let wasLingering = isLingering
        isLingering = false
        guard wasRecording || wasLingering else {
            lock.unlock()
            if asynchronously {
                DispatchQueue.main.async { completion?() }
            } else {
                completion?()
            }
            return
        }

        recordingState = false
        beginTransitionLocked()
        stopStallWatchdogLocked()
        if wasRecording {
            invalidateCurrentDeliveryLocked()
        }
        let engine = audioEngine
        let callbackGroup = activeTapCallbacks
        lock.unlock()

        // The reserved transition must always end, so the cleanup retains the recorder.
        let cleanup = {
            self.stopEngine(engine, removeTap: false)
            callbackGroup.wait()

            self.converterLock.lock()
            self.preRollBuffer.reset()
            if wasRecording {
                self.neuralDenoiser?.reset()
                self.neuralVAD?.reset()
                self.vadInputNormalizer.reset()
            }
            self.converterLock.unlock()

            if wasRecording {
                // Queued chunks are generation-invalidated above; drain the serial
                // delivery queue before clearing the old callback and PCM buffers.
                self.flushChunkDeliveryQueue()
                self.lock.lock()
                self.resetSessionStateLocked()
                self.lock.unlock()
            }
            self.endTransition(warmAfterwards: true)
        }

        if asynchronously {
            DispatchQueue.global(qos: .userInitiated).async {
                cleanup()
                DispatchQueue.main.async { completion?() }
            }
        } else {
            cleanup()
            completion?()
        }
    }

    /// Ses motorunu tamamen kapatır, donanım tap'ini söker ve kaynakları serbest bırakır.
    public func cleanTeardown() {
        lock.lock()
        lingerTimer?.cancel()
        lingerTimer = nil
        isLingering = false
        lingerPolicy.clear()
        warmupGeneration &+= 1
        guard !isStopping else {
            // The transition owner releases the graph before it ends. A stop that
            // is finishing keeps its audio: teardown frees hardware, it is not a cancel.
            teardownRequested = true
            lock.unlock()
            return
        }

        let engine = audioEngine
        let wasRecording = recordingState
        guard wasRecording || engine != nil else {
            releaseGraphLocked()
            resetSessionStateLocked()
            lock.unlock()
            return
        }

        recordingState = false
        beginTransitionLocked()
        stopStallWatchdogLocked()
        if wasRecording {
            invalidateCurrentDeliveryLocked()
        }
        let callbackGroup = activeTapCallbacks
        let removeTap = inputTapInstalled
        inputTapInstalled = false
        lock.unlock()

        stopEngine(engine, removeTap: removeTap)
        callbackGroup.wait()
        converterLock.lock()
        preRollBuffer.reset()
        neuralDenoiser?.reset()
        neuralVAD?.reset()
        vadInputNormalizer.reset()
        converterLock.unlock()
        flushChunkDeliveryQueue()

        lock.lock()
        releaseGraphLocked()
        resetSessionStateLocked()
        lock.unlock()
        endTransition(warmAfterwards: false)

        if engine != nil {
            print("[AudioRecorder] 💤 Ses motoru ve donanım serbest bırakıldı.")
        }
    }

    private func calculatePowerAndPeak(buffer: AVAudioPCMBuffer) -> (powerDB: Float, maxAbs: Float) {
        guard let floatData = buffer.floatChannelData else { return (-160.0, 0.0) }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return (-160.0, 0.0) }

        var rms: Float = 0
        var maxAbs: Float = 0
        vDSP_rmsqv(floatData[0], 1, &rms, vDSP_Length(frameCount))
        vDSP_maxmgv(floatData[0], 1, &maxAbs, vDSP_Length(frameCount))
        let db = 20.0 * log10(max(rms, 0.00001))
        return (max(-160.0, min(0.0, db)), maxAbs)
    }

    // MARK: - WAV ve Ses Yardımcıları

    /// Başlıksız 16-bit PCM bloğunun tepe genliğini kontrol eder. Yerel kayıt
    /// korunurken yalnızca gerçek zamanlı sağlayıcı sınırında dijital sessizliği
    /// göndermemek için de kullanılır.
    public static func isPCM16Silent(data: Data, minAmplitude: Int16 = 24) -> Bool {
        isPCM16Silent(data: data, byteOffset: 0, minAmplitude: minAmplitude)
    }

    /// 16kHz 16-bit PCM WAV verisindeki örneklerin tepe genliğini kontrol eder.
    public static func isAudioSilent(data: Data, minAmplitude: Int16 = 24) -> Bool {
        guard data.count > 44 else { return true }
        return isPCM16Silent(data: data, byteOffset: 44, minAmplitude: minAmplitude)
    }

    private static func isPCM16Silent(data: Data, byteOffset: Int, minAmplitude: Int16) -> Bool {
        guard data.count > byteOffset else { return true }
        return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Bool in
            let sampleCount = (data.count - byteOffset) / MemoryLayout<Int16>.size
            let threshold = Int32(minAmplitude)

            for index in 0..<sampleCount {
                let rawSample = rawBuffer.loadUnaligned(
                    fromByteOffset: byteOffset + index * MemoryLayout<Int16>.size,
                    as: Int16.self
                )
                // Int16.min için abs(Int16) taşabilir; önce Int32'e genişlet.
                if abs(Int32(Int16(littleEndian: rawSample))) >= threshold {
                    return false
                }
            }
            return true
        }
    }

    /// Offline netlik yalnız ham kayıt zaten gönderim eşiğini geçiyorsa uygulanır.
    /// Böylece hiçbir gain/VAD formülü dijital sessizliği sağlayıcıya gönderilecek
    /// bir kayda dönüştüremez.
    static func prepareRecordingPCM(
        _ pcmData: Data,
        processingMode: RecordingAudioProcessingMode
    ) -> (data: Data, report: ClarityReport?) {
        guard processingMode == .utteranceClarity,
              !isPCM16Silent(data: pcmData) else {
            return (pcmData, nil)
        }
        let result = UtteranceClarityEnhancer().enhancePCM16(pcmData)
        return (result.data, result.report)
    }

    /// stop() finalizasyonuyla aynı saf dönüşümü test ve çağrı noktaları için sunar.
    static func finalizeRecordingPCM(_ pcmData: Data) -> Data {
        createWavData(pcmData: pcmData, sampleRate: 16000, channels: 1, bitDepth: 16)
    }

    /// Ham PCM verisini standart 44 baytlık RIFF/WAVE kapsayıcısına sarar.
    public static func createWavData(pcmData: Data, sampleRate: Int = 16000, channels: Int = 1, bitDepth: Int = 16) -> Data {
        var data = Data()
        let totalDataLen = Int32(pcmData.count)
        let totalAudioLen = totalDataLen + 36
        let byteRate = Int32(sampleRate * channels * (bitDepth / 8))
        let blockAlign = Int16(channels * (bitDepth / 8))

        data.append("RIFF".data(using: .ascii)!)
        var totalAudioLenLE = totalAudioLen.littleEndian
        data.append(Data(bytes: &totalAudioLenLE, count: 4))
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        var subchunk1Size = Int32(16).littleEndian
        data.append(Data(bytes: &subchunk1Size, count: 4))
        var audioFormat = Int16(1).littleEndian
        data.append(Data(bytes: &audioFormat, count: 2))
        var numChannels = Int16(channels).littleEndian
        data.append(Data(bytes: &numChannels, count: 2))
        var sampleRateLE = Int32(sampleRate).littleEndian
        data.append(Data(bytes: &sampleRateLE, count: 4))
        var byteRateLE = byteRate.littleEndian
        data.append(Data(bytes: &byteRateLE, count: 4))
        var blockAlignLE = blockAlign.littleEndian
        data.append(Data(bytes: &blockAlignLE, count: 2))
        var bitsPerSample = Int16(bitDepth).littleEndian
        data.append(Data(bytes: &bitsPerSample, count: 2))
        data.append("data".data(using: .ascii)!)
        var totalDataLenLE = totalDataLen.littleEndian
        data.append(Data(bytes: &totalDataLenLE, count: 4))
        data.append(pcmData)
        return data
    }
}
