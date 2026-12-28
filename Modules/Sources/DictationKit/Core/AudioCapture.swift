import AVFoundation
import CoreAudio
import Combine

/// The tap and main queue share one short-lived mailbox per recording.
/// Closing waits for an in-flight conversion and atomically takes the tail.
/// A queued drain of a closed mailbox can never deliver the same data twice.
nonisolated final class PendingMicrophoneAudio: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var scheduled = false
    private var failed = false
    private var receivedSamples = false
    private var samples = Data()
    private var peak: Float = 0

    func submit(_ convert: () -> (Data, Float)?) -> Bool {
        lock.withLock {
            guard !closed, !failed else { return false }
            // Never silently lose audio when the main thread is stalled.
            if let (frame, level) = convert(), frame.count <= 16_000 * 2 * 5 - samples.count {
                if frame.isEmpty { return false }
                receivedSamples = true
                samples.append(frame)
                peak = max(peak, level)
            } else {
                failed = true
                samples.removeAll()
            }
            let shouldSchedule = !scheduled
            scheduled = true
            return shouldSchedule
        }
    }

    func take(final: Bool = false) -> (Data, Float)? {
        lock.withLock {
            guard !closed else { return (Data(), 0) }
            closed = final
            scheduled = false
            defer { samples = Data(); peak = 0 }
            // Silence still supplies samples. An engine that never delivered
            // a frame should surface an input error instead of an empty draft.
            if failed || (final && !receivedSamples) { return nil }
            return (samples, peak)
        }
    }
}

/// A tap belongs to a single utterance. Its callbacks can already be queued
/// when an engine stops, a project changes, or another draft starts.
@MainActor
final class AudioCapture: ObservableObject {
    private var engine = AVAudioEngine()
    static let targetFormat = CapturePCM16.targetFormat
    private var active: UUID?
    private var pending: PendingMicrophoneAudio?
    private var configurationWatcher: AnyCancellable?
    var onSamples: ((UUID, Data) -> Void)?
    var onFailure: ((UUID) -> Void)?
    @Published private(set) var level: Float = 0
    private var preferredDeviceUid: String?
    private var voiceProcessingEnabled = false
    private var needsEngineReset = false

    /// Never restart an input device in the middle of an utterance.
    func applySettings(deviceUid: String, voiceProcessingEnabled: Bool) {
        let uid = deviceUid.isEmpty ? nil : deviceUid
        if preferredDeviceUid != uid || self.voiceProcessingEnabled != voiceProcessingEnabled {
            needsEngineReset = true
        }
        preferredDeviceUid = uid
        self.voiceProcessingEnabled = voiceProcessingEnabled
    }

    private func resetEngineIfNeeded() {
        if needsEngineReset {
            engine = AVAudioEngine()
            needsEngineReset = false
        }
    }

    /// Прогрев Voice Processing AU чтобы первый `start()` не блокировал MainActor
    /// на 2-3 секунды. `setVoiceProcessingEnabled(true)` инициализирует AUVoiceProcessing
    /// внутри AVAudioEngine — этот init однократный, но первый вызов очень медленный.
    /// Вызывается из AppCoordinator после warmup модели (когда permission уже есть).
    func prewarm() {
        guard active == nil, voiceProcessingEnabled, preferredDeviceUid == nil else { return }
        resetEngineIfNeeded()
        do {
            try engine.inputNode.setVoiceProcessingEnabled(voiceProcessingEnabled)
            Log.audio.info("AudioCapture prewarm done (voiceProcessing=\(self.voiceProcessingEnabled, privacy: .public))")
        } catch {
            Log.audio.warning("AudioCapture prewarm failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func start(session: UUID = UUID()) throws {
        if active == session { return }
        stop()
        resetEngineIfNeeded()
        if let uid = preferredDeviceUid {
            // Avoid recording from another microphone when the selected one
            // has been disconnected or could not be selected by Core Audio.
            guard var deviceID = AudioDevices.audioDeviceID(forUid: uid),
                  let unit = engine.inputNode.audioUnit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &deviceID,
                                       UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
                needsEngineReset = true
                throw TranscriptionError.selectedMicrophoneUnavailable
            }
        }

        // Apply voice processing
        do {
            try engine.inputNode.setVoiceProcessingEnabled(voiceProcessingEnabled)
        } catch {
            Log.audio.warning("setVoiceProcessingEnabled failed: \(error.localizedDescription, privacy: .public)")
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
            needsEngineReset = true
            throw TranscriptionError.microphoneUnavailable
        }
        let mailbox = PendingMicrophoneAudio()
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard mailbox.submit({ AudioCapture.convert(buffer, with: converter) }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending === mailbox else { return }
                self.receive(mailbox.take(), session: session)
            }
        }

        do { try engine.start() }
        catch {
            input.removeTap(onBus: 0)
            engine.stop()
            needsEngineReset = true
            throw error
        }
        active = session
        pending = mailbox
        configurationWatcher = NotificationCenter.default.publisher(
            for: .AVAudioEngineConfigurationChange, object: engine
        ).receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.active == session, !self.engine.isRunning else { return }
            self.receive(nil, session: session)
        }
        Log.audio.info("AudioCapture started")
    }

    func stop() {
        _ = detach()
    }

    func finish(session: UUID) -> Data? {
        guard active == session else { return nil }
        let running = engine.isRunning
        let tail = detach()
        guard running, let tail else {
            needsEngineReset = true
            return nil
        }
        return tail
    }

    private func detach() -> Data? {
        guard active != nil else { return nil }
        active = nil
        configurationWatcher = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let tail = pending?.take(final: true)?.0
        pending = nil
        level = 0
        Log.audio.info("AudioCapture stopped")
        return tail
    }

    private func receive(_ chunk: (Data, Float)?, session: UUID) {
        guard active == session else { return }
        guard let (data, rms) = chunk else {
            stop()
            needsEngineReset = true
            onFailure?(session)
            return
        }
        guard !data.isEmpty else { return }
        onSamples?(session, data)
        level = rms
    }

    nonisolated static func convert(_ inputBuffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> (Data, Float)? {
        guard let data = CapturePCM16.int16Data(from: inputBuffer, using: converter) else { return nil }
        guard !data.isEmpty else { return (data, 0) }
        let energy = data.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).reduce(0.0) { total, sample in
                let value = Double(sample) / 32_768
                return total + value * value
            }
        }
        return (data, Float(sqrt(energy / Double(data.count / 2))))
    }
}
