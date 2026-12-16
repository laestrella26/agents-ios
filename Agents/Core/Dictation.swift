import AVFoundation
import Speech
import SwiftUI

// MARK: - Dictation (option A, picked Nov 5 2026)
// Two engines, chosen per server profile (ServerProfile.usesRelay):
// - Relay: the home server flow_relay.py (gpt-transcribe + Gemini cleanup + her
//  name fixes), streamed while she talks. Ported from the earlier app's LiveRelayStream.swift. Protocol:
//    binary PCM16 mono 24 kHz frames, then the text "end"; the relay answers {"text","raw",...}.
//  - On device: Apple's speech recognizer with requiresOnDeviceRecognition, for other people's servers,
//  so their voice never reaches the home server, her keys, or her learned name fixes. Not Siri.
// Either way the text lands in the composer to edit; nothing sends by itself.

@MainActor
final class Dictation: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, finishing }

    @Published var phase: Phase = .idle
    @Published var levels: [CGFloat] = Array(repeating: 0.05, count: 32)
    @Published var elapsed: TimeInterval = 0
    @Published var error: String?
    /// Dec 1 2026: name of the mic in use when it ISN'T the phone's own (a Bluetooth headset left connected took the
    /// mic at call quality and names fell apart). The user wants to see it, not have the app override it.
    @Published var externalMic: String?

    static let relayURL = URL(string: "ws://\(Home.host):8086/?app=agents") ?? URL(string: "ws://localhost:8086")!

    private let engine = AVAudioEngine()
    private var relay: RelaySocket?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var speechText = ""
    private var useRelay = true
    private var started = Date()
    private var timer: Timer?

    func start(useRelay: Bool, hints: [String] = []) async {
        // Nov 20 2026 (crash on mic tap, twice): claim the phase BEFORE the permission awaits. It used to stay
        // .idle until the engine was running, so a double tap (or the widget's auto-dictate plus a tap) ran two
        // starts, and the second installTap on bus 0 threw an ObjC exception = instant crash.
        guard phase == .idle else { return }
        phase = .starting
        var ok = false
        defer { if !ok { phase = .idle; cleanupFailedStart() } }
        error = nil
        self.useRelay = useRelay
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "Microphone access is off. Turn it on in Settings > Agents."; return
        }
        if !useRelay {
            let status = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            guard status == .authorized else { error = "Speech recognition is off. Turn it on in Settings > Agents."; return }
        }
        guard phase == .starting else { return }   // cancelled while the permission prompt was up
        do {
            let session = AVAudioSession.sharedInstance()
            // Same setup as the earlier app's LiveVoiceRecorder (Oct 7 2026): spoken-audio mode plus Apple's voice
            // processing (automatic gain + noise suppression), so quiet words reach the engine clearly.
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch { self.error = "Couldn't start the microphone."; return }

        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        // A busy mic or a route change mid-setup (Bluetooth, glasses, a call) gives a 0 Hz / 0-channel format,
        // and installTap throws on it (crash). the earlier app's LiveVoiceRecorder has had this guard since Oct.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            error = "No microphone input available. Try again in a moment."; return
        }
        if useRelay {
            relay = RelaySocket(url: Self.relayURL, inputFormat: format)
        } else {
            let rec = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer()
            guard let rec, rec.supportsOnDeviceRecognition else {
                error = "On-device dictation isn't available for this language."; return
            }
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.requiresOnDeviceRecognition = true
            req.shouldReportPartialResults = true
            req.addsPunctuation = true
            req.contextualStrings = hints
            speechRequest = req
            speechText = ""
            speechTask = rec.recognitionTask(with: req) { [weak self] result, _ in
                guard let result else { return }
                let t = result.bestTranscription.formattedString
                Task { @MainActor in self?.speechText = t }
            }
        }
        let relay = self.relay, req = speechRequest
        input.removeTap(onBus: 0)   // never two taps on one bus (throws)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buf, _ in
            relay?.feed(buf)
            req?.append(buf)
            let level = Self.level(buf)
            Task { @MainActor in self?.push(level) }
        }
        engine.prepare()
        do { try engine.start() } catch {
            self.error = "Couldn't start the microphone."
            return
        }
        ok = true
        externalMic = AVAudioSession.sharedInstance().currentRoute.inputs
            .first(where: { $0.portType != .builtInMic })?.portName
        started = Date()
        elapsed = 0
        phase = .recording
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in guard let self else { return }; self.elapsed = Date().timeIntervalSince(self.started) }
        }
    }

    /// Stops recording and returns the cleaned text (nil on failure or silence).
    func stop() async -> String? {
        guard phase == .recording else { return nil }
        phase = .finishing
        stopAudio()
        defer { phase = .idle; externalMic = nil; levels = Array(repeating: 0.05, count: 32) }
        if useRelay {
            guard let relay else { return nil }
            relay.end()
            let r = await relay.wait(timeout: 15)
            self.relay = nil
            if r == nil { error = "Couldn't reach the Mini for dictation. Is Tailscale on?" }
            return r?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        } else {
            speechRequest?.endAudio()
            try? await Task.sleep(nanoseconds: 600_000_000)   // let the final result land
            speechTask?.finish()
            speechTask = nil
            speechRequest = nil
            return speechText.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    func cancel() {
        if phase == .starting { phase = .idle; return }   // start() sees this after its await and backs out
        guard phase == .recording else { return }
        stopAudio()
        relay?.cancel(); relay = nil
        speechTask?.cancel(); speechTask = nil; speechRequest = nil
        phase = .idle; externalMic = nil
    }

    /// Undo a start() that bailed part way (relay socket opened, tap installed, session active).
    private func cleanupFailedStart() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        relay?.cancel(); relay = nil
        speechTask?.cancel(); speechTask = nil; speechRequest = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func stopAudio() {
        timer?.invalidate(); timer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func push(_ l: CGFloat) {
        levels.removeFirst()
        levels.append(l)
    }

    nonisolated private static func level(_ buf: AVAudioPCMBuffer) -> CGFloat {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return 0.05 }
        var sum: Float = 0
        for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
        let rms = sqrt(sum / Float(buf.frameLength))
        return CGFloat(min(1, max(0.05, rms * 12)))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Streams PCM16 24 kHz mono to the relay and waits for its {"text"} answer.
/// Ported from the earlier app's LiveRelayStream (Shared/LiveRelayStream.swift).
final class RelaySocket: @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let converter: AVAudioConverter?
    private let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private let done = DispatchSemaphore(value: 0)
    private var result: String?
    private var failed = false

    init(url: URL, inputFormat: AVAudioFormat) {
        task = URLSession.shared.webSocketTask(with: url)
        converter = AVAudioConverter(from: inputFormat, to: out)
        task.resume()
        listen()
    }

    /// Audio thread.
    func feed(_ buf: AVAudioPCMBuffer) {
        guard !failed, let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 24000 / buf.format.sampleRate) + 32
        guard let o = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: cap) else { return }
        var fed = false
        conv.convert(to: o, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true; status.pointee = .haveData; return buf
        }
        guard o.frameLength > 0, let p = o.int16ChannelData?[0] else { return }
        task.send(.data(Data(bytes: p, count: Int(o.frameLength) * 2))) { [weak self] e in if e != nil { self?.failed = true } }
    }

    func end() { task.send(.string("end")) { _ in } }
    func cancel() { failed = true; task.cancel(with: .goingAway, reason: nil); done.signal() }

    private func listen() {
        task.receive { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(.string(let s)):
                if let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any], let t = j["text"] as? String {
                    self.result = t
                    self.task.cancel(with: .normalClosure, reason: nil)
                    self.done.signal()
                } else { self.listen() }
            case .success: self.listen()
            case .failure: self.failed = true; self.done.signal()
            }
        }
    }

    func wait(timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                _ = self.done.wait(timeout: .now() + timeout)
                c.resume(returning: self.failed ? nil : self.result)
            }
        }
    }
}
