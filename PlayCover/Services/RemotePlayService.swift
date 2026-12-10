//
//  RemotePlayService.swift
//  PlayCover
//

import Foundation
import SwiftUI
import AppKit
import Combine

enum RemotePlayState: Equatable {
    case stopped
    case starting
    case running
    case error(String)
}

/// Runs a Remote Play session and tracks its state. Only one session at a time.
/// With the phone game library enabled, sessions go through daemon.py's HTTP API (RemoteDaemonService), so the Mac UI
/// and the iPhone app share one host.py. With it disabled, host.py is spawned directly as before.
class RemotePlayService: NSObject, ObservableObject, URLSessionDelegate {
    static let shared = RemotePlayService()

    static let defaultPath = NSHomeDirectory() + "/Projects/playcover-remote"
    static let pathKey = "RemotePlayPath"
    static let injectKey = "RemotePlayInject"
    static let headlessKey = "RemotePlayHeadless"
    static let codecKey = "RemotePlayCodec"

    @Published var state: RemotePlayState = .stopped
    @Published var appName = ""
    @Published var bundleId = ""
    @Published var url: URL?
    @Published var fps: Double?
    @Published var logLines: [String] = []

    private var process: Process?
    private var pollTimer: Timer?
    private var pendingLine = ""
    private var stopRequested = false
    private var session: URLSession?

    // Daemon mode
    private var viaDaemon = false
    private var startedHere = false
    private var startInFlight = false
    private var stopping = false
    private var sessionTick = 0
    private var daemonObserver: AnyCancellable?

    var isActive: Bool {
        state == .starting || state == .running
    }

    var lastLog: String {
        logLines.suffix(8).joined(separator: "\n")
    }

    // MARK: - Start / stop
    func start(app: PlayApp) {
        start(bundleId: app.info.bundleIdentifier, name: app.name)
    }

    func start(bundleId: String, name: String) {
        guard !isActive else { return }
        let defaults = UserDefaults.standard
        let dir = defaults.string(forKey: Self.pathKey) ?? Self.defaultPath
        let script = URL(fileURLWithPath: dir).appendingPathComponent("host.py")
        self.bundleId = bundleId
        appName = name
        url = nil
        fps = nil
        logLines = []
        pendingLine = ""
        stopRequested = false

        if RemoteDaemonService.shared.isEnabled {
            startViaDaemon(bundleId: bundleId)
            return
        }
        viaDaemon = false
        startedHere = false

        guard FileManager.default.fileExists(atPath: script.path) else {
            state = .error(String(format: NSLocalizedString("remoteplay.error.noScript", comment: ""), script.path))
            return
        }

        let inject = defaults.string(forKey: Self.injectKey) ?? "minimal"
        let headless = defaults.object(forKey: Self.headlessKey) as? Bool ?? true
        var env = ProcessInfo.processInfo.environment
        env["PLAYTOUCH_APP"] = bundleId
        env["PLAYTOUCH_INJECT"] = inject == "full" ? "full" : "minimal"
        env["PYTHONUNBUFFERED"] = "1"
        // host.py defaults to headless when the variable is missing, so "off" must be explicit.
        env["PLAYTOUCH_HEADLESS"] = headless ? "1" : "0"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path]
        proc.currentDirectoryURL = URL(fileURLWithPath: dir)
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { self?.consume(data) }
        }
        proc.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.didExit(finished) }
        }

        do {
            try proc.run()
        } catch {
            state = .error(error.localizedDescription)
            return
        }
        process = proc
        state = .starting
        startPolling()
    }

    private func startViaDaemon(bundleId: String) {
        let defaults = UserDefaults.standard
        let inject = defaults.string(forKey: Self.injectKey) == "full" ? "full" : "minimal"
        let headless = defaults.object(forKey: Self.headlessKey) as? Bool ?? true
        let codec = defaults.string(forKey: Self.codecKey) == "hevc" ? "hevc" : "h264"
        viaDaemon = true
        startedHere = true
        startInFlight = true
        stopping = false
        state = .starting
        Task { @MainActor in
            defer { startInFlight = false }
            do {
                try await RemoteDaemonService.shared.waitUntilReady(timeout: 20)
                let info = try await RemoteDaemonClient.shared.start(
                    bundleId: bundleId, inject: inject, headless: headless, codec: codec)
                guard !stopRequested else { return }
                applySession(info)
            } catch {
                if stopRequested {
                    state = .stopped
                } else {
                    logLines = [error.localizedDescription]
                    state = .error(error.localizedDescription)
                }
            }
        }
    }

    /// Point the (stopped) service at an app; a running session is left alone since only one is allowed.
    func prepare(app: PlayApp) {
        guard !isActive else { return }
        bundleId = app.info.bundleIdentifier
        appName = app.name
        url = nil
        fps = nil
        state = .stopped
    }

    /// SIGTERM first, SIGKILL after 3 seconds if the process is still alive.
    func stop() {
        if viaDaemon {
            stopViaDaemon()
            return
        }
        guard let proc = process, proc.isRunning else {
            if isActive { state = .stopped }
            return
        }
        stopRequested = true
        proc.terminate()
        let pid = proc.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }

    private func stopViaDaemon() {
        guard isActive, !stopping else { return }
        stopRequested = true
        stopping = true
        Task { @MainActor in
            await stopSessionNow()
        }
    }

    /// Asks the daemon to end the session (it also quits the game it launched).
    @MainActor
    private func stopSessionNow() async {
        stopping = true
        do {
            try await RemoteDaemonClient.shared.stop()
            state = .stopped
        } catch {
            logLines = [error.localizedDescription]
            state = .error(error.localizedDescription)
        }
        url = nil
        fps = nil
        stopping = false
    }

    /// Before the daemon is switched off: end a session this app started, leave one the phone started.
    @MainActor
    func stopSessionStartedHere() async {
        guard viaDaemon, startedHere, isActive, RemoteDaemonService.shared.isUsable else { return }
        stopRequested = true
        await stopSessionNow()
    }

    /// Stop streaming AND quit the game itself. Also cleans up a game left running
    /// (possibly invisible in headless mode) after its bridge died.
    func quitGame() {
        stop()
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        for app in apps { app.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            for app in apps where !app.isTerminated { app.forceTerminate() }
        }
    }

    var isGameRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    /// Blocking variant for app quit.
    func stopSynchronously() {
        if viaDaemon, startedHere, isActive, RemoteDaemonService.shared.isUsable {
            RemoteDaemonClient.shared.stopBlocking(timeout: 8)
        }
        guard let proc = process, proc.isRunning else { return }
        stopRequested = true
        proc.terminate()
        let deadline = Date().addingTimeInterval(3)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
    }

    // MARK: - Output
    private func consume(_ data: Data) {
        pendingLine += String(decoding: data, as: UTF8.self)
        var parts = pendingLine.components(separatedBy: "\n")
        pendingLine = parts.removeLast()
        for raw in parts {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            logLines.append(line)
            if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
            if url == nil, let found = Self.parseURL(line) {
                url = found
            }
        }
    }

    static func parseURL(_ line: String) -> URL? {
        guard let range = line.range(of: #"https?://[^\s]+#[0-9A-Za-z]+"#, options: .regularExpression) else {
            return nil
        }
        return URL(string: String(line[range]))
    }

    private func didExit(_ finished: Process) {
        guard process === finished else { return }
        process = nil
        if !RemoteDaemonService.shared.isUsable { stopPolling() }
        fps = nil
        if stopRequested || finished.terminationStatus == 0 {
            state = .stopped
        } else {
            state = .error(lastLog.isEmpty ? "exit \(finished.terminationStatus)" : lastLog)
        }
    }

    // MARK: - Health polling
    private func startPolling() {
        guard pollTimer == nil else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func tick() {
        if RemoteDaemonService.shared.isUsable {
            sessionTick += 1
            // Every second while a session is shown, every other second to notice one started from the phone.
            if isActive || sessionTick % 2 == 0 { pollSession() }
        }
        poll()
    }

    // MARK: - Daemon mode
    /// Call once at app launch: follow the daemon, so sessions started from the iPhone show up here too.
    func attachToDaemon() {
        guard daemonObserver == nil else { return }
        RemoteDaemonService.shared.beforeDisable = {
            await RemotePlayService.shared.stopSessionStartedHere()
        }
        daemonObserver = RemoteDaemonService.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] daemonState in self?.daemonStateChanged(daemonState) }
    }

    private func daemonStateChanged(_ daemonState: RemoteDaemonState) {
        if daemonState == .running || daemonState == .external {
            startPolling()
        } else if process == nil {
            stopPolling()
            if viaDaemon, isActive, !startInFlight {
                // The library went away; whatever it was showing is no longer reachable from here.
                state = .stopped
                url = nil
                fps = nil
            }
        }
    }

    private func pollSession() {
        Task { @MainActor in
            guard let info = try? await RemoteDaemonClient.shared.fetchSession() else { return }
            guard !stopping, !startInFlight else { return }
            if info.running {
                applySession(info)
            } else if !info.starting, viaDaemon, isActive {
                state = .stopped
                url = nil
                fps = nil
            }
        }
    }

    @MainActor
    private func applySession(_ info: RemoteDaemonSession) {
        guard info.running, let sessionURL = info.url, !stopping else { return }
        viaDaemon = true
        if let id = info.bundleId { bundleId = id }
        if let sessionName = info.name { appName = sessionName }
        if url != sessionURL { url = sessionURL }
        if !isActive { state = .starting }   // the health check below turns this into "running"
    }

    private func poll() {
        guard let url = url, let session = session,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = url.fragment else { return }
        comps.fragment = nil
        comps.path = "/health"
        guard let healthURL = comps.url else { return }
        var request = URLRequest(url: healthURL)
        request.setValue(token, forHTTPHeaderField: "X-PlayTouch-Token")
        session.dataTask(with: request) { [weak self] data, response, _ in
            var value: Double?
            var ok = false
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
                if let data = data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    value = (json["encoderFPS"] as? NSNumber)?.doubleValue
                        ?? (json["captureFPS"] as? NSNumber)?.doubleValue
                }
            }
            DispatchQueue.main.async {
                guard let self = self, self.process != nil || self.viaDaemon else { return }
                if ok {
                    self.state = .running
                    self.fps = value
                } else if self.state == .running {
                    self.fps = nil
                }
            }
        }.resume()
    }

    // The host serves a self-signed certificate in full mode; only trust it for the session's own host.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == url?.host,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
