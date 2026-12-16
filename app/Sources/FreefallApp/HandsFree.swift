import AppKit
import AVFoundation
import Foundation
import FreefallClient

/// 40 ms frames, with up to 240 ms before speech and 800 ms of quiet at the end.
/// Never split a long conversation into new candidate commands partway through.
struct SpeechSegmenter {
    static let frameSize = 1920
    private var lead = [Data]()
    private var clip = Data()
    private var voiced = 0
    private var quiet = 0
    private var overflow = false
    private var noise = 0.001

    mutating func push(_ frame: Data) -> Data? {
        guard frame.count == Self.frameSize else { return nil }
        let rms = frame.withUnsafeBytes { AudioLevel.rms(Array($0.bindMemory(to: Int16.self))) }
        let speech = rms >= max(0.006, noise * 2.5)
        if voiced == 0 {
            guard speech else {
                noise = 0.96 * noise + 0.04 * rms
                if lead.count == 6 { lead.removeFirst() }
                lead.append(frame)
                return nil
            }
            for part in lead { clip.append(part) }
            lead.removeAll()
        }
        if speech { voiced += 1 }
        quiet = speech ? 0 : quiet + 1
        if clip.count >= 24 * 48000 {
            overflow = true
            clip = Data()
        }
        if !overflow { clip.append(frame) }
        guard quiet >= 20 else { return nil }
        defer {
            clip = Data()
            voiced = 0
            quiet = 0
            overflow = false
        }
        return !overflow && voiced >= 4 ? clip : nil
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A dedicated loopback connection with no redirects, disk cache, or cloud fallback.
final class LocalPhonon {
    private let http: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        config.timeoutIntervalForResource = 15
        http = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    private func request(_ audio: Data? = nil) async throws -> Data {
        let path = audio == nil ? "health" : "v1/audio/wake"
        var req = URLRequest(url: URL(string: "http://127.0.0.1:8178/\(path)")!)
        if let audio {
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = audio
        }
        let (data, response) = try await http.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url == req.url else { throw URLError(.badServerResponse) }
        return data
    }

    func verify() async throws {
        struct Health: Decodable { let repo, wake_word: String }
        let result = try JSONDecoder().decode(Health.self, from: await request())
        guard result.repo == "FermionResearch/Phonon-2.5-English",
              result.wake_word == "Hey Freefall" else { throw URLError(.badServerResponse) }
    }

    func command(for audio: Data) async throws -> String {
        struct Result: Decodable { let command: String }
        return try JSONDecoder().decode(Result.self, from: await request(audio)).command
    }

    func cancel() { http.invalidateAndCancel() }
    deinit { cancel() }
}

/// Each explicit activation owns its mic, pending recognition and sleep observers.
/// A response for a previous listener can never start a task in a new session.
final class HandsFreeListener {
    let mic = MicStreamer()
    let phonon = LocalPhonon()
    var segmenter = SpeechSegmenter()
    var pending: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var watchdog: Timer?
    var lastFrame = ProcessInfo.processInfo.systemUptime

    func observeSleep(stop: @escaping () -> Void) {
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(workspace, NSWorkspace.willSleepNotification),
                               (workspace, NSWorkspace.screensDidSleepNotification),
                               (workspace, NSWorkspace.sessionDidResignActiveNotification),
                               (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"))] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in stop() }
            observers.append((center, token))
        }
    }

    func watchInput(failed: @escaping () -> Void) {
        lastFrame = ProcessInfo.processInfo.systemUptime
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, ProcessInfo.processInfo.systemUptime - self.lastFrame > 3 else { return }
            failed()
        }
    }

    func cancel() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        watchdog?.invalidate()
        pending?.cancel()
        phonon.cancel()
        mic.stop()
        segmenter = SpeechSegmenter()
    }

    static func isStop(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        return ["stop", "stop listening", "turn off hands free", "turn off handsfree"].contains(words)
    }
}

extension AppState {
    var offersHandsFree: Bool { voiceLocal && speechModel.isEmpty }
    var handsFreeHint: String {
        if handsFreeActive {
            return session?.stopShortcutAvailable == true
                ? "Listening on this Mac · Esc twice to stop"
                : "Listening on this Mac · Switch off to stop"
        }
        return handsFree != nil ? "Starting local speech…" : "Say “Hey Freefall” with your command"
    }
    var microphoneOpen: Bool { listening || live || handsFreeActive }

    var canUseHandsFree: Bool {
        offersHandsFree && voiceStaysLocal && status == .connected && session != nil &&
            disclosureAccepted && !listening && !live
    }

    func setHandsFree(_ on: Bool) {
        guard on else { endHandsFree(); return }
        guard handsFree == nil, offersHandsFree, !listening, !live else { return }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        if status != .connected && status != .connecting { connect() }
        guard status == .connecting || canUseHandsFree else {
            showProblem("Hands-free needs a connected session with local Phonon speech.")
            return
        }
        let listener = HandsFreeListener()
        handsFree = listener
        listener.observeSleep { [weak self, weak listener] in
            guard let self, let listener, self.handsFree === listener else { return }
            self.endHandsFree()
        }
        if status == .connected { startHandsFree() }
    }

    /// May also run after the session requested by the switch has connected.
    func startHandsFree() {
        guard let listener = handsFree, !handsFreeActive, listener.pending == nil else { return }
        guard let session, canUseHandsFree else {
            endHandsFree(problem: "Voice must stay on this Mac to use hands-free.")
            return
        }
        listener.pending = Task { @MainActor [weak self, weak listener, weak session] in
            guard let self, let listener, let session, self.handsFree === listener else { return }
            defer { listener.pending = nil }
            do { try await listener.phonon.verify() } catch {
                if self.handsFree === listener { self.endHandsFree(problem: "Local Phonon is unavailable.") }
                return
            }
            guard self.handsFree === listener else { return }
            if MicStreamer.permission == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            guard self.handsFree === listener else { return }
            guard self.canUseHandsFree, self.session === session else { self.endHandsFree(); return }
            guard MicStreamer.permission == .authorized else {
                self.endHandsFree(problem: "Allow Freefall in System Settings → Privacy & Security → Microphone.")
                return
            }
            listener.mic.deviceID = self.chosenMicrophone
            listener.mic.onLevel = { [weak self, weak listener] level in
                DispatchQueue.main.async {
                    guard let self, let listener, self.handsFree === listener else { return }
                    self.overlay.model.setMicLevel(level)
                }
            }
            listener.mic.onChunk = { [weak self, weak listener] frame in
                DispatchQueue.main.async {
                    guard let self, let listener, self.handsFree === listener else { return }
                    listener.lastFrame = ProcessInfo.processInfo.systemUptime
                    if let audio = listener.segmenter.push(frame) { self.recognizeHandsFree(audio) }
                }
            }
            do { try listener.mic.start() } catch {
                self.endHandsFree(problem: "The microphone is unavailable.")
                return
            }
            listener.watchInput { [weak self, weak listener] in
                guard let self, let listener, self.handsFree === listener else { return }
                self.endHandsFree(problem: "The microphone stopped delivering audio.")
            }
            session.resumeInput()
            self.handsFreeActive = true
            if self.overlay.model.state == .paused && self.overlay.model.confirm == nil {
                self.overlay.model.set(state: .listening)
            }
            self.speechChanged()
        }
    }

    func recognizeHandsFree(_ audio: Data) {
        guard handsFreeActive, let listener = handsFree, listener.pending == nil,
              let session else { return }
        guard canUseHandsFree else { endHandsFree(); return }
        let wasReady = handsFreeReady
        listener.pending = Task { @MainActor [weak self, weak listener, weak session] in
            guard let listener, !Task.isCancelled else { return }
            defer { listener.pending = nil }
            do {
                let text = try await listener.phonon.command(for: audio)
                guard let self, let session, self.session === session,
                      self.handsFree === listener, !Task.isCancelled else { return }
                self.handleHandsFree(text, wasReady: wasReady) { session.sendText($0) }
            } catch {
                if let self, self.handsFree === listener {
                    self.endHandsFree(problem: "Hands-free stopped because local Phonon is unavailable.")
                }
            }
        }
    }

    var handsFreeReady: Bool {
        TaskBook.activeIndex(session: brainSession, in: tasks) == nil &&
            session?.busy == false && overlay.model.confirm == nil &&
            ![.thinking, .working, .waiting].contains(label)
    }

    func handleHandsFree(_ text: String, wasReady: Bool, send: (String) -> Void) {
        guard handsFreeActive, canUseHandsFree else { return }
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        if HandsFreeListener.isStop(command) { endHandsFree(); return }
        guard wasReady, handsFreeReady else { return }
        send(command)
    }

    func endHandsFree(problem: String? = nil) {
        guard let listener = handsFree else { return }
        handsFree = nil
        listener.cancel()
        if handsFreeActive {
            handsFreeActive = false
            overlay.model.setMicLevel(0)
            speechChanged()
        }
        if let problem {
            showProblem(problem)
            if overlay.model.confirm == nil { overlay.model.showError("Hands-free stopped") }
        }
    }
}
