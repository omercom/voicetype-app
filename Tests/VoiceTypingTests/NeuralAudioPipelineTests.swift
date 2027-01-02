import XCTest
@testable import VoiceTypingCore

final class NeuralAudioPipelineTests: XCTestCase {

    // MARK: - PreRollRingBuffer

    func testPreRollRingBufferWrapAroundPreservesNewest250ms() {
        var ring = PreRollRingBuffer(durationSeconds: 0.25, sampleRate: 16_000)
        XCTAssertEqual(ring.capacitySamples, 4_000)
        XCTAssertTrue(ring.isEmpty)

        var pcm = Data()
        pcm.reserveCapacity(5_500 * 2)
        for i in 0..<5_500 {
            var s = Int16(i).littleEndian
            pcm.append(Data(bytes: &s, count: 2))
        }

        ring.append(pcm16Data: pcm.subdata(in: 0..<1_300))
        ring.append(pcm16Data: pcm.subdata(in: 1_300..<7_000))
        ring.append(pcm16Data: pcm.subdata(in: 7_000..<pcm.count))

        XCTAssertEqual(ring.sampleCount, 4_000)
        let drained = ring.drainPCM16Data()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(drained.count, 4_000 * 2)

        let first = drained.withUnsafeBytes { Int16(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: Int16.self)) }
        let last = drained.withUnsafeBytes { Int16(littleEndian: $0.loadUnaligned(fromByteOffset: 3_999 * 2, as: Int16.self)) }
        XCTAssertEqual(first, 1_500)
        XCTAssertEqual(last, 5_499)
    }

    func testPreRollRingBufferOversizedSingleAppendKeepsTail() {
        var ring = PreRollRingBuffer(durationSeconds: 0.1, sampleRate: 1_000)
        XCTAssertEqual(ring.capacitySamples, 100)

        var pcm = Data()
        for i in 0..<350 {
            var s = Int16(i).littleEndian
            pcm.append(Data(bytes: &s, count: 2))
        }
        ring.append(pcm16Data: pcm)
        let samples = ring.snapshotSamples()
        XCTAssertEqual(samples.count, 100)
        XCTAssertEqual(samples.first, 250)
        XCTAssertEqual(samples.last, 349)
    }

    // MARK: - STFT / iSTFT COLA Identity

    func testStreamingNeuralDenoiserSTFTCOLAIdentity() throws {
        let denoiser = try StreamingNeuralDenoiser.makeSTFTIdentityPassThrough()
        var signal = [Float](repeating: 0, count: 3_123)
        for i in 0..<signal.count {
            let t = Float(i) / 16_000.0
            signal[i] = 0.5 * sin(2 * Float.pi * 440.0 * t) + 0.25 * cos(2 * Float.pi * 1_337.0 * t)
        }

        var recon: [Float] = []
        var offset = 0
        while offset < signal.count {
            let end = min(signal.count, offset + 683)
            recon.append(contentsOf: denoiser.processFloatSamples(Array(signal[offset..<end])))
            offset = end
        }
        recon.append(contentsOf: denoiser.flushFloatSamples())

        XCTAssertEqual(recon.count, signal.count)
        let maxErr = zip(signal, recon).map { abs($0 - $1) }.max() ?? 1.0
        XCTAssertLessThan(maxErr, 1e-5)
    }

    func testStreamingDPDFNetSTFTCOLAIdentity() throws {
        let denoiser = try StreamingDPDFNetDenoiser.makeSTFTIdentityPassThrough()
        var signal = [Float](repeating: 0, count: 3_123)
        for i in 0..<signal.count {
            let t = Float(i) / 16_000.0
            signal[i] = 0.5 * sin(2 * Float.pi * 440.0 * t) + 0.25 * cos(2 * Float.pi * 1_337.0 * t)
        }

        var recon: [Float] = []
        let chunkSizes = [683, 137, 509, 1_024, 77]
        var offset = 0
        var chunkIdx = 0
        while offset < signal.count {
            let end = min(signal.count, offset + chunkSizes[chunkIdx % chunkSizes.count])
            recon.append(contentsOf: denoiser.processFloatSamples(Array(signal[offset..<end])))
            offset = end
            chunkIdx += 1
        }
        recon.append(contentsOf: denoiser.flushFloatSamples())

        XCTAssertEqual(recon.count, signal.count)
        let maxErr = zip(signal, recon).map { abs($0 - $1) }.max() ?? 1.0
        XCTAssertLessThan(maxErr, 1e-5)
    }

    func testNeuralVADChunkingMatchesSinglePassProcessing() throws {
        let singlePassVAD = try XCTUnwrap(NeuralSpeechVAD.loadBundled())
        let chunkedVAD = try XCTUnwrap(NeuralSpeechVAD.loadBundled())

        let sampleCount = 8_731
        var pcm = Data()
        pcm.reserveCapacity(sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let time = Float(index) / Float(NeuralSpeechVAD.sampleRate)
            let signal = 0.22 * sin(2 * Float.pi * 220 * time)
                + 0.11 * sin(2 * Float.pi * 1_100 * time)
            var sample = Int16((signal * 32_767).rounded()).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }

        let singlePassProbability = try XCTUnwrap(singlePassVAD.processPCM16(pcm))
        let chunkSizes = [137, 1_024, 509, 2_048, 77, 683]
        var chunkedMaximum: Float?
        var offset = 0
        var chunkIndex = 0
        while offset < pcm.count {
            let byteCount = min(chunkSizes[chunkIndex % chunkSizes.count] * MemoryLayout<Int16>.size,
                                pcm.count - offset)
            let probability = chunkedVAD.processPCM16(pcm.subdata(in: offset..<(offset + byteCount)))
            if let probability {
                chunkedMaximum = max(chunkedMaximum ?? 0, probability)
            }
            offset += byteCount
            chunkIndex += 1
        }

        let chunkedProbability = try XCTUnwrap(chunkedMaximum)
        XCTAssertEqual(chunkedProbability, singlePassProbability, accuracy: 1e-6)

        // CoreML SileroVAD.mlmodelc referans çıktısıyla altın parite doğrulaması (<= 1e-5)
        XCTAssertEqual(singlePassProbability, 0.5695394, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(singlePassVAD.latestProbability), 0.0011854, accuracy: 1e-5)

        // Hizasız (1 bayt kaydırılmış) PCM16 tamponu ve reset() bit-exact determinizmi
        var unaligned = Data([0xAA])
        unaligned.append(pcm)
        singlePassVAD.reset()
        let secondPassProbability = try XCTUnwrap(singlePassVAD.processPCM16(unaligned.subdata(in: 1..<unaligned.count)))
        XCTAssertEqual(secondPassProbability, singlePassProbability)
    }

    func testNormalizedVADChunkingMatchesSinglePassAndResetIsDeterministic() throws {
        let singlePassVAD = try XCTUnwrap(NeuralSpeechVAD.loadBundled())
        let chunkedVAD = try XCTUnwrap(NeuralSpeechVAD.loadBundled())

        let sampleCount = 8_731
        var pcm = Data()
        pcm.reserveCapacity(sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let time = Float(index) / Float(NeuralSpeechVAD.sampleRate)
            // Kısık sinyal (~ -32 dBFS) -> normalizer kazanç rampasını gerçekten çalıştırır
            let signal = 0.008 * sin(2 * Float.pi * 220 * time)
                + 0.004 * sin(2 * Float.pi * 1_100 * time)
            var sample = Int16((signal * 32_767).rounded()).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }

        var singleNorm = VADInputLevelNormalizer()
        let singlePassProbability = try XCTUnwrap(singlePassVAD.processPCM16(pcm, normalizer: &singleNorm))
        let singlePassLatest = try XCTUnwrap(singlePassVAD.latestProbability)

        var chunkedNorm = VADInputLevelNormalizer()
        let chunkSizes = [137, 1_024, 509, 2_048, 77, 683]
        var chunkedMaximum: Float?
        var offset = 0
        var chunkIndex = 0
        while offset < pcm.count {
            let byteCount = min(chunkSizes[chunkIndex % chunkSizes.count] * MemoryLayout<Int16>.size,
                                pcm.count - offset)
            let p = chunkedVAD.processPCM16(pcm.subdata(in: offset..<(offset + byteCount)), normalizer: &chunkedNorm)
            if let p {
                chunkedMaximum = max(chunkedMaximum ?? 0, p)
            }
            offset += byteCount
            chunkIndex += 1
        }

        XCTAssertEqual(try XCTUnwrap(chunkedMaximum), singlePassProbability, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(chunkedVAD.latestProbability), singlePassLatest, accuracy: 1e-6)
        XCTAssertEqual(chunkedNorm.currentGain, singleNorm.currentGain, accuracy: 1e-6)

        // Reset sonrası bit-exact determinizm
        singlePassVAD.reset()
        singleNorm.reset()
        XCTAssertEqual(singleNorm.currentGain, 1.0)
        let replayProbability = try XCTUnwrap(singlePassVAD.processPCM16(pcm, normalizer: &singleNorm))
        XCTAssertEqual(replayProbability, singlePassProbability)
    }

    func testVADInputLevelNormalizerRescuesQuietSignalAndStaysUnityOnNormalAndDC() throws {
        let vad = try XCTUnwrap(NeuralSpeechVAD.loadBundled())
        var norm = VADInputLevelNormalizer()
        var scratch = [Float](repeating: 0, count: NeuralSpeechVAD.frameSamples)

        // 1. Normal seviye konuşma benzeri sinyal (~ -16 dBFS) -> tam 1.0x şeffaf geçiş
        let normalFrame: [Float] = (0..<NeuralSpeechVAD.frameSamples).map { i in
            0.22 * sin(2 * Float.pi * 220 * Float(i) / 16_000.0)
        }
        var gain: Float = 1.0
        for _ in 0..<8 {
            normalFrame.withUnsafeBufferPointer { src in
                scratch.withUnsafeMutableBufferPointer { dst in
                    gain = norm.normalizeFrame(from: src.baseAddress!, into: dst.baseAddress!, count: NeuralSpeechVAD.frameSamples)
                }
            }
            norm.observeSpeechProbability(0.9)
        }
        XCTAssertEqual(gain, 1.0, accuracy: 1e-4)

        // 2. Kısık sinyal (~ -38 dBFS) -> en az +15 dB (~5.6x) yükseltilir ama tepe kırpmaz
        norm.reset()
        let quietFrame: [Float] = (0..<NeuralSpeechVAD.frameSamples).map { i in
            0.015 * sin(2 * Float.pi * 220 * Float(i) / 16_000.0)
        }
        var maxSampleAfterNorm: Float = 0
        for _ in 0..<12 {
            quietFrame.withUnsafeBufferPointer { src in
                scratch.withUnsafeMutableBufferPointer { dst in
                    gain = norm.normalizeFrame(from: src.baseAddress!, into: dst.baseAddress!, count: NeuralSpeechVAD.frameSamples)
                }
            }
            norm.observeSpeechProbability(0.85)
            maxSampleAfterNorm = max(maxSampleAfterNorm, scratch.map { abs($0) }.max() ?? 0)
        }
        XCTAssertGreaterThan(gain, 5.0)
        XCTAssertLessThanOrEqual(maxSampleAfterNorm, norm.peakCeiling + 1e-3)

        // 3. Sabit +DC ofset (+0.35) -> DC tamamen sıfırlanır ve Silero false-alarm vermez
        vad.reset()
        norm.reset()
        let dcFrame = [Float](repeating: 0.35, count: NeuralSpeechVAD.frameSamples)
        for _ in 0..<20 {
            dcFrame.withUnsafeBufferPointer { src in
                scratch.withUnsafeMutableBufferPointer { dst in
                    _ = norm.normalizeFrame(from: src.baseAddress!, into: dst.baseAddress!, count: NeuralSpeechVAD.frameSamples)
                }
            }
            let p = try XCTUnwrap(vad.processFrame(scratch))
            norm.observeSpeechProbability(p)
            XCTAssertLessThan(p, 0.20)
        }
        XCTAssertLessThan(scratch.map { abs($0) }.max() ?? 1.0, 1e-5)

        // 4. NaN/Inf zehirleme koruması + kendini iyileştirme (code-vad değişmezi #2)
        vad.reset()
        norm.reset()
        var nanFrame = [Float](repeating: 0, count: NeuralSpeechVAD.frameSamples)
        nanFrame[10] = .nan
        nanFrame[20] = .infinity
        // Hem normalleştirici hem doğrudan ham Silero yolu sonlu [0, 1] dönüp sonraki geçerli karede toparlanmalıdır.
        nanFrame.withUnsafeBufferPointer { src in
            scratch.withUnsafeMutableBufferPointer { dst in
                let g = norm.normalizeFrame(from: src.baseAddress!, into: dst.baseAddress!, count: NeuralSpeechVAD.frameSamples)
                XCTAssertTrue(g.isFinite)
            }
        }
        XCTAssertTrue(scratch.allSatisfy { $0 == 0 })

        let rawNanProb = vad.processFrame(nanFrame)
        XCTAssertNotNil(rawNanProb)
        XCTAssertTrue((rawNanProb ?? -1).isFinite)
        XCTAssertEqual(rawNanProb ?? -1, 0.0)

        let recoveryProb = try XCTUnwrap(vad.processFrame(normalFrame))
        XCTAssertTrue(recoveryProb.isFinite)
        XCTAssertGreaterThanOrEqual(recoveryProb, 0.0)
        XCTAssertLessThanOrEqual(recoveryProb, 1.0)
    }

    // MARK: - Bundled CoreML Models

    func testBundledCoreMLModelsLoadAndRun() {
        let vad = NeuralSpeechVAD.loadBundled()
        XCTAssertNotNil(vad, "SileroVAD.bin paket içinde bulunup yüklenmelidir")
        if let vad {
            let silence = Data(count: 512 * 4 * MemoryLayout<Int16>.size)
            let p = vad.processPCM16(silence)
            XCTAssertNotNil(p)
            if let p {
                XCTAssertLessThan(p, 0.2)
            }
        }

        let denoiser = StreamingNeuralDenoiser.loadBundled()
        XCTAssertNotNil(denoiser, "GTCRNDenoiser.mlmodelc paket içinde bulunup yüklenmelidir")
        if let denoiser {
            let input = Data(count: 1_000 * MemoryLayout<Int16>.size)
            var out = denoiser.processPCM16(input)
            out.append(denoiser.flushPCM16())
            XCTAssertEqual(out.count, input.count)
        }

        let dpdfnet = StreamingDPDFNetDenoiser.loadBundled()
        XCTAssertNotNil(dpdfnet, "DPDFNetDenoiser.mlmodelc paket içinde bulunup yüklenmelidir")
        if let dpdfnet {
            let input = Data(count: 1_000 * MemoryLayout<Int16>.size)
            var out = dpdfnet.processPCM16(input)
            out.append(dpdfnet.flushPCM16())
            XCTAssertEqual(out.count, input.count)
        }
    }

    func testBundledDPDFNetChunkingMatchesSinglePassAndResetIsDeterministic() throws {
        let singlePass = try XCTUnwrap(StreamingDPDFNetDenoiser.loadBundled())
        let chunked = try XCTUnwrap(StreamingDPDFNetDenoiser.loadBundled())

        let sampleCount = 5_123
        var pcm = Data()
        pcm.reserveCapacity(sampleCount * MemoryLayout<Int16>.size)
        for i in 0..<sampleCount {
            let t = Float(i) / 16_000.0
            let s = 0.25 * sin(2 * Float.pi * 180.0 * t)
                + 0.15 * sin(2 * Float.pi * 540.0 * t)
                + 0.08 * cos(2 * Float.pi * 1_200.0 * t)
            var sample = Int16((s * 32_767.0).rounded()).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }

        var singleOut = singlePass.processPCM16(pcm)
        singleOut.append(singlePass.flushPCM16())
        XCTAssertEqual(singleOut.count, pcm.count)

        let chunkSizes = [137, 683, 1_024, 77, 509]
        var chunkedOut = Data()
        var offset = 0
        var chunkIdx = 0
        while offset < pcm.count {
            let byteCount = min(chunkSizes[chunkIdx % chunkSizes.count] * MemoryLayout<Int16>.size,
                                pcm.count - offset)
            chunkedOut.append(chunked.processPCM16(pcm.subdata(in: offset..<(offset + byteCount))))
            offset += byteCount
            chunkIdx += 1
        }
        chunkedOut.append(chunked.flushPCM16())
        XCTAssertEqual(chunkedOut, singleOut)

        // Reset determinizmi: ikinci geçiş ilk geçişle bit-exact eşleşmelidir.
        singlePass.reset()
        var secondPassOut = singlePass.processPCM16(pcm)
        secondPassOut.append(singlePass.flushPCM16())
        XCTAssertEqual(secondPassOut, singleOut)
    }

    func testBundledDPDFNetSuppressesStationaryNoise() throws {
        let denoiser = try XCTUnwrap(StreamingDPDFNetDenoiser.loadBundled())
        // 1.5 saniye sabit beyaz/geniş bant gürültü (LCG ile deterministik)
        let sampleCount = 24_000
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        var noisy = [Float](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: seed >> 32))) / Float(Int32.max)
            noisy[i] = u * 0.08
        }

        var cleaned = denoiser.processFloatSamples(noisy)
        cleaned.append(contentsOf: denoiser.flushFloatSamples())
        XCTAssertEqual(cleaned.count, noisy.count)

        // Isınma sonrası son 1 saniyede RMS en az 15 dB bastırılmış olmalıdır.
        let tailRange = 8_000..<sampleCount
        let inRMS = sqrt(noisy[tailRange].reduce(0) { $0 + $1 * $1 } / Float(tailRange.count))
        let outRMS = sqrt(cleaned[tailRange].reduce(0) { $0 + $1 * $1 } / Float(tailRange.count))
        let suppressionDB = 20.0 * log10(max(inRMS, 1e-7) / max(outRMS, 1e-7))
        XCTAssertGreaterThan(suppressionDB, 15.0, "DPDFNet sabit gürültüyü en az 15 dB bastırmalıdır (ölçülen: \(suppressionDB) dB)")
    }

    // MARK: - SpeechGate Hybrid Neural + Acoustic

    func testSpeechGateNeuralRejectsLoudNonSpeechNoise() {
        var gate = SpeechGate()
        // Gürültülü ortamda yüksek dB (-28 dB klavye/fan) ancak Silero prob düşük (0.04)
        for i in 0..<40 {
            let t = Double(i) * 0.032
            let st = gate.update(powerDB: -28.0, now: t, isRecording: true, speechProbability: 0.04)
            XCTAssertEqual(st, .silent)
        }
        XCTAssertFalse(gate.isActivelySpeaking(powerDB: -28.0, speechProbability: 0.04))
    }

    func testSpeechGateNeuralOpensOnQuietSpeechAndHoldsAcrossUnvoiced() {
        var gate = SpeechGate()
        // Kalibrasyon sessizliği
        for i in 0..<10 {
            _ = gate.update(powerDB: -68.0, now: Double(i) * 0.032, isRecording: true, speechProbability: 0.01)
        }
        // Fısıltı (-58 dB) ama Silero insan sesi prob = 0.88
        var state: SpeechGateState = .silent
        for i in 10..<20 {
            state = gate.update(powerDB: -58.0, now: Double(i) * 0.032, isRecording: true, speechProbability: 0.88)
        }
        XCTAssertEqual(state, .speech)
        XCTAssertTrue(gate.isActivelySpeaking(powerDB: -58.0, speechProbability: 0.88))

        // Sert ünsüz / kısık ara (prob = 0.30 >= stay 0.25) -> konuşma sürer
        let stayState = gate.update(powerDB: -62.0, now: 20 * 0.032, isRecording: true, speechProbability: 0.30)
        XCTAssertEqual(stayState, .speech)

        // Konuşma bitti (prob = 0.05 < 0.25) -> hemen holding'e geçer ve post-roll aktif konuşma FALSE olur
        let holdState = gate.update(powerDB: -35.0, now: 21 * 0.032, isRecording: true, speechProbability: 0.05)
        XCTAssertEqual(holdState, .holding)
        XCTAssertFalse(gate.isActivelySpeaking(powerDB: -35.0, speechProbability: 0.05))
    }

    // MARK: - AppConfig Backwards Compatibility

    func testAppConfigLegacyJSONDefaultsNeuralFlagsToTrue() throws {
        let legacyJSON = #"{"provider":"apple","language":"tr"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        XCTAssertTrue(decoded.enable_neural_denoiser)
        XCTAssertEqual(decoded.neural_denoiser_model, "dpdfnet")
        XCTAssertEqual(NeuralDenoiserModel.resolve("invalid"), .dpdfnet)
        XCTAssertEqual(NeuralDenoiserModel.resolve("gtcrn"), .gtcrn)
        XCTAssertTrue(decoded.enable_neural_vad)
        XCTAssertTrue(decoded.enable_pre_roll_buffer)
    }
}
