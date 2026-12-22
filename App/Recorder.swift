import ActivityKit
import AVFoundation
import UIKit
import UserNotifications

/// The recording test. All recording state lives on `work`; the published values are for the screen.
final class Recorder: ObservableObject {
    struct Screen {
        var active = false
        var running = false
        var recorded: Double = 0
        var elapsed: Double = 0
        var restarts = 0
        var previous: String?
        var tail: [String] = []
        var files: [URL] = []
    }

    @Published private(set) var screen = Screen()

    private static let notice = "interrupted"
    private let work = DispatchQueue(label: "recorder")
    private var state = Screen()
    private var folder: URL?
    private var started = Date()
    private var engine: AVAudioEngine?
    private var writer: PartWriter?
    private var engineStarted = Date()
    private var parts = 0
    private var finished: Double = 0
    private var gapFrom: Date?
    private var lastError = ""
    private var ticks = 0
    private var timer: DispatchSourceTimer?
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var activity: Activity<RecordingAttributes>?

    @MainActor init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        observe()
        work.async {
            self.findUnfinished()
            self.publish()
        }
        // Left over when the app was closed while recording.
        Task { for old in Activity<RecordingAttributes>.activities { await old.end(nil, dismissalPolicy: .immediate) } }
    }

    // MARK: commands

    @MainActor func start() {
        let device = "\(UIDevice.current.model), iOS \(UIDevice.current.systemVersion)"
        AVAudioApplication.requestRecordPermission { allowed in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                self.work.async { self.begin(allowed: allowed, device: device) }
            }
        }
    }

    func stop() { work.async { self.finish() } }

    private func begin(allowed: Bool, device: String) {
        guard !state.active else { return }
        state = Screen()
        guard allowed else {
            state.previous = "No microphone access. Allow it in Settings > Rec Test."
            publish()
            return
        }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.dateFormat = "yyyy-MM-dd HH-mm-ss"
        started = Date()
        let folder = Self.documents.appendingPathComponent(name.string(from: started))
        do {
            // Readable and writable while the phone is locked.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        } catch {
            state.previous = "Cannot create the folder: \(error.localizedDescription)"
            publish()
            return
        }
        self.folder = folder
        parts = 0
        finished = 0
        ticks = 0
        gapFrom = nil
        lastError = ""
        state.active = true
        log("START \(device)")
        openEngine()
        showActivity()
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func finish() {
        guard state.active, let folder else { return }
        timer?.cancel()
        timer = nil
        closeEngine()
        let elapsed = Date().timeIntervalSince(started)
        log(String(format: "STOPPED elapsed %.0f s, recorded %.0f s, missing %.0f s, restarts %d",
                   elapsed, finished, max(0, elapsed - finished), state.restarts))
        let merged = folder.appendingPathComponent("recording.aac")
        do {
            // ADTS parts can simply be appended.
            FileManager.default.createFile(atPath: merged.path, contents: nil)
            let out = try FileHandle(forWritingTo: merged)
            for part in 1...max(parts, 1) {
                if let data = try? Data(contentsOf: partURL(part), options: .mappedIfSafe) { try out.write(contentsOf: data) }
            }
            try out.close()
            state.files = [merged, folder.appendingPathComponent("log.txt")]
        } catch {
            log("merge failed: \(text(error))")
            state.files = [folder.appendingPathComponent("log.txt")]
        }
        state.active = false
        state.running = false
        state.recorded = finished
        state.elapsed = elapsed
        clearNotice()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let ended = activity
        activity = nil
        Task { await ended?.end(nil, dismissalPolicy: .immediate) }
        publish()
    }

    // MARK: engine

    private func openEngine() {
        do {
            let session = AVAudioSession.sharedInstance()
            // Mixable: another app may play sound without ending the recording, and iOS lets a mixable
            // session become active again in the background (a non-mixable one gets '!int').
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try session.setActive(true)
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "no microphone input"])
            }
            let writer = try PartWriter(url: partURL(parts + 1), input: format)
            engine.inputNode.installTap(onBus: 0, bufferSize: 4800, format: format) { buffer, _ in writer.write(buffer) }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                writer.close()
                throw error
            }
            parts += 1
            self.engine = engine
            self.writer = writer
            engineStarted = Date()
            lastError = ""
            state.running = true
            log("engine on, part \(parts), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch")
            if let from = gapFrom {
                state.restarts += 1
                log(String(format: "GAP %.1f s, %@", Date().timeIntervalSince(from), "recording again"))
            }
            gapFrom = nil
            clearNotice()
        } catch {
            state.running = false
            let message = text(error)
            if message != lastError { log("engine start failed: \(message)") }
            lastError = message
            if gapFrom == nil { gapFrom = Date() }
        }
        updateActivity()
        publish()
    }

    private func closeEngine() {
        guard let writer else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        writer.close()
        let progress = writer.progress
        finished += progress.seconds
        if progress.status != noErr { log("write error \(progress.status)") }
        gapFrom = progress.last ?? engineStarted
        engine = nil
        self.writer = nil
        state.running = false
    }

    private func tick() {
        guard state.active else { return }
        ticks += 1
        if let writer {
            let quiet = Date().timeIntervalSince(writer.progress.last ?? engineStarted)
            if quiet > 5 {
                log(String(format: "no audio for %.0f s, restart", quiet))
                closeEngine()
                openEngine()
            }
        } else if ticks % 3 == 0 {
            openEngine()
        }
        if ticks % 30 == 0 { heartbeat() }
        publish()
    }

    private func heartbeat() {
        DispatchQueue.main.async {
            let battery = Int(UIDevice.current.batteryLevel * 100)
            self.work.async {
                guard self.state.active else { return }
                self.log(String(format: "alive, recorded %.0f of %.0f s, loudest %.3f, battery %d %%%@",
                                self.recorded, Date().timeIntervalSince(self.started), self.writer?.takePeak() ?? 0,
                                battery, ProcessInfo.processInfo.isLowPowerModeEnabled ? ", low power mode" : ""))
            }
        }
    }

    private var recorded: Double { finished + (writer?.progress.seconds ?? 0) }

    // MARK: system events

    private func observe() {
        on(AVAudioSession.interruptionNotification) { me, note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if AVAudioSession.InterruptionType(rawValue: raw) == .began {
                let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                me.log("INTERRUPTED, reason \(reason.map(String.init) ?? "-")")
                me.keepAlive()
                me.scheduleNotice()
                me.closeEngine()
                me.updateActivity()
            } else {
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                me.log("interruption ended, options \(options)")
                if me.writer == nil { me.openEngine() }
            }
        }
        on(.AVAudioEngineConfigurationChange) { me, note in
            guard let changed = note.object as? AVAudioEngine, changed === me.engine else { return }
            me.log("audio route changed")
            me.closeEngine()
            me.openEngine()
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { me, _ in
            me.log("audio services restarted by iOS")
            me.closeEngine()
            me.openEngine()
        }
        on(UIApplication.didEnterBackgroundNotification) { me, _ in me.log("app in background") }
        on(UIApplication.willEnterForegroundNotification) { me, _ in
            me.log("app in foreground")
            if me.writer == nil { me.openEngine() }
        }
        on(UIApplication.didReceiveMemoryWarningNotification) { me, _ in me.log("memory warning") }
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { me, _ in me.log("phone locked") }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { me, _ in me.log("phone unlocked") }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.work.sync {
                guard let self, self.state.active else { return }
                self.log("app closed by the user or iOS")
                self.closeEngine()
            }
        }
    }

    private func on(_ name: Notification.Name, _ run: @escaping (Recorder, Notification) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            self?.work.async {
                guard let self, self.state.active else { return }
                run(self, note)
                self.publish()
            }
        }
    }

    /// Some seconds to notice a short interruption; without sound iOS suspends the app after that.
    private func keepAlive() {
        DispatchQueue.main.async {
            guard self.grace == .invalid else { return }
            self.grace = UIApplication.shared.beginBackgroundTask {
                self.work.async { self.log("background time used up") }
                UIApplication.shared.endBackgroundTask(self.grace)
                self.grace = .invalid
            }
        }
    }

    private func scheduleNotice() {
        let content = UNMutableNotificationContent()
        content.title = "Recording interrupted"
        content.body = "Tap to continue the recording."
        content.sound = .default
        // Delivered by iOS even when the app is suspended; removed when the recording runs again.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 15, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notice, content: content, trigger: trigger))
    }

    private func clearNotice() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notice])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notice])
        DispatchQueue.main.async {
            guard self.grace != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.grace)
            self.grace = .invalid
        }
    }

    // MARK: lock screen

    private func showActivity() {
        do {
            activity = try Activity.request(attributes: RecordingAttributes(started: started),
                                            content: .init(state: .init(running: state.running), staleDate: nil))
            log("lock screen display on")
        } catch {
            log("lock screen display not available: \(text(error))")
        }
    }

    private func updateActivity() {
        guard let activity else { return }
        let running = state.running
        Task { await activity.update(.init(state: .init(running: running), staleDate: nil)) }
    }

    // MARK: files

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private func partURL(_ number: Int) -> URL {
        folder!.appendingPathComponent(String(format: "part-%03d.aac", number))
    }

    private func findUnfinished() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: Self.documents, includingPropertiesForKeys: nil)) ?? []
        guard let newest = folders.filter({ $0.lastPathComponent.hasPrefix("20") }).max(by: { $0.path < $1.path }) else { return }
        let file = newest.appendingPathComponent("log.txt")
        guard let content = try? String(contentsOf: file, encoding: .utf8) else { return }
        state.tail = content.split(separator: "\n").suffix(12).map(String.init)
        let audio = (try? FileManager.default.contentsOfDirectory(at: newest, includingPropertiesForKeys: nil)) ?? []
        if content.contains("STOPPED") {
            state.files = audio.filter { $0.lastPathComponent == "recording.aac" } + [file]
        } else {
            state.previous = "The app ended during the last recording. The parts are kept."
            state.files = audio.filter { $0.pathExtension == "aac" }.sorted { $0.path < $1.path } + [file]
        }
    }

    private func log(_ message: String) {
        guard let folder else { return }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss"
        let line = "\(clock.string(from: Date())) \(message)"
        state.tail = Array((state.tail + [line]).suffix(12))
        let url = folder.appendingPathComponent("log.txt")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func text(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.localizedDescription) (\(error.domain) \(error.code))"
    }

    private func publish() {
        if state.active {
            state.recorded = recorded
            state.elapsed = Date().timeIntervalSince(started)
        }
        let copy = state
        DispatchQueue.main.async { self.screen = copy }
    }
}
