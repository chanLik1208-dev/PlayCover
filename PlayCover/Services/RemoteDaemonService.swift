//
//  RemoteDaemonService.swift
//  PlayCover
//

import Foundation
import SwiftUI

enum RemoteDaemonState: Equatable {
    case stopped
    case starting
    case running
    /// A daemon that this app did not start (e.g. from Terminal) already answers on the port.
    case external
    case error(String)
}

/// Keeps playcover-remote's daemon.py (the iPhone app's game library) running as a child process while the app is open.
class RemoteDaemonService: ObservableObject {
    static let shared = RemoteDaemonService()

    static let enabledKey = "RemoteDaemonEnabled"
    static let maxLaunchesPerMinute = 5

    @Published private(set) var state: RemoteDaemonState = .stopped {
        didSet { stateChanged() }
    }
    @Published private(set) var logLines: [String] = []

    /// Called (and awaited) before the daemon is stopped because the setting was turned off.
    var beforeDisable: (() async -> Void)?

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    var lastLog: String {
        logLines.suffix(6).joined(separator: "\n")
    }

    var isUsable: Bool {
        state == .running || state == .external
    }

    private var process: Process?
    private var pendingLine = ""
    private var launching = false
    private var stopRequested = false
    private var shuttingDown = false
    private var launchTimes: [Date] = []
    private var restartWork: DispatchWorkItem?
    private var monitor: Timer?
    private var activity: NSObjectProtocol?

    // MARK: - Control
    /// Call once at app launch.
    func startIfEnabled() {
        guard isEnabled else { return }
        launch()
    }

    /// The setting was switched.
    func setEnabled(_ enabled: Bool) {
        if enabled {
            launch()
        } else {
            Task { @MainActor in
                await beforeDisable?()
                if !isEnabled { stopNow() }
            }
        }
    }

    /// After an error state (too many crashes), try again from scratch.
    func retry() {
        launchTimes = []
        launch()
    }

    private func launch() {
        guard isEnabled, !shuttingDown, !launching else { return }
        // A previous child is still shutting down: its exit handler launches again.
        guard process == nil else { return }
        restartWork?.cancel()
        restartWork = nil
        stopRequested = false

        let script = RemoteDaemonConfig.scriptURL
        guard FileManager.default.fileExists(atPath: script.path) else {
            state = .error(RemoteDaemonError.noScript(script.path).localizedDescription)
            return
        }
        state = .starting
        launching = true
        let host = RemoteDaemonConfig.host
        let port = RemoteDaemonConfig.port
        DispatchQueue.global(qos: .utility).async {
            let busy = RemoteDaemonConfig.isListening(host: host, port: port)
            DispatchQueue.main.async {
                self.launching = false
                guard self.isEnabled, !self.shuttingDown, self.process == nil else { return }
                if busy {
                    self.state = .external
                } else {
                    self.spawn(script: script)
                }
            }
        }
    }

    private func spawn(script: URL) {
        pendingLine = ""
        launchTimes.append(Date())

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path]
        proc.currentDirectoryURL = script.deletingLastPathComponent()
        proc.environment = RemoteDaemonConfig.childEnvironment()
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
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
    }

    private func stopNow() {
        stopRequested = true
        restartWork?.cancel()
        restartWork = nil
        launchTimes = []
        guard let proc = process, proc.isRunning else {
            process = nil
            state = .stopped
            return
        }
        proc.terminate()
        let pid = proc.processIdentifier
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// Blocking variant for app quit. A running game session is left alone (daemon.py never stops one on its own).
    func stopSynchronously() {
        shuttingDown = true
        stopRequested = true
        restartWork?.cancel()
        guard let proc = process, proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(3)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
    }

    // MARK: - Child process
    private func consume(_ data: Data) {
        pendingLine += String(decoding: data, as: UTF8.self)
        var parts = pendingLine.components(separatedBy: "\n")
        pendingLine = parts.removeLast()
        for raw in parts {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // The app itself asks for /session every few seconds; keep that out of the tail.
            if line.hasSuffix("GET /session -> 200") { continue }
            logLines.append(line)
            if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
            if process != nil, state == .starting, line.contains("daemon listening on") {
                state = .running
            }
        }
    }

    private func didExit(_ finished: Process) {
        guard process === finished else { return }
        process = nil
        if shuttingDown { return }
        if stopRequested {
            stopRequested = false
            if isEnabled {
                launch()   // switched off and on again while the old child was still shutting down
            } else {
                state = .stopped
            }
            return
        }
        guard isEnabled else {
            state = .stopped
            return
        }
        // Unexpected exit (crash, or daemon.py quitting on purpose when the Mac's IP changes): restart with back-off.
        let now = Date()
        launchTimes = launchTimes.filter { now.timeIntervalSince($0) < 60 }
        if launchTimes.count >= Self.maxLaunchesPerMinute {
            let tail = lastLog
            state = .error(tail.isEmpty ? NSLocalizedString("remoteplay.daemon.error.crashing", comment: "") : tail)
            return
        }
        let delay = min(pow(2.0, Double(max(launchTimes.count - 1, 0))), 8)
        state = .starting
        let work = DispatchWorkItem { [weak self] in self?.launch() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - State side effects
    private func stateChanged() {
        // Keep the app out of App Nap while the daemon is expected to answer.
        let wantsActivity = state == .running || state == .starting
        if wantsActivity && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "PlayTouch game library")
        } else if !wantsActivity, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
        // Watch the port while starting (readiness fallback) and while an external daemon owns it.
        let needsMonitor = (state == .starting && process != nil) || state == .external
        if needsMonitor && monitor == nil {
            monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.monitorTick() }
        } else if !needsMonitor {
            monitor?.invalidate()
            monitor = nil
        }
    }

    private func monitorTick() {
        let snapshot = state
        let host = RemoteDaemonConfig.host
        let port = RemoteDaemonConfig.port
        DispatchQueue.global(qos: .utility).async {
            let open = RemoteDaemonConfig.isListening(host: host, port: port)
            DispatchQueue.main.async {
                guard self.state == snapshot else { return }
                switch snapshot {
                case .starting where open && self.process != nil:
                    self.state = .running
                case .external where !open:
                    // The Terminal daemon went away: take over.
                    self.state = .stopped
                    self.launch()
                default:
                    break
                }
            }
        }
    }

    /// Waits until the daemon answers, for callers that were just started with it.
    func waitUntilReady(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = await MainActor.run { state }
            switch current {
            case .running, .external: return
            case .error, .stopped: throw RemoteDaemonError.notReady
            case .starting: try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw RemoteDaemonError.notReady
    }

    // MARK: - Pairing
    /// Runs `daemon.py --pair` and returns the pairing URL it prints. The URL is the pairing secret:
    /// callers keep it in memory only, long enough to draw the QR code, and it is never logged.
    func pairingURL(rotate: Bool) async throws -> String {
        let script = RemoteDaemonConfig.scriptURL
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw RemoteDaemonError.pairing(RemoteDaemonError.noScript(script.path).localizedDescription)
        }
        let png = RemoteDaemonConfig.buildDirectory.appendingPathComponent("pair-qr.png")
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.arguments = ["python3", script.path, "--pair"] + (rotate ? ["--rotate"] : [])
                proc.currentDirectoryURL = script.deletingLastPathComponent()
                proc.environment = RemoteDaemonConfig.childEnvironment()
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                proc.standardInput = FileHandle.nullDevice
                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: RemoteDaemonError.pairing(error.localizedDescription))
                    return
                }
                // Building the QR helper (swiftc) can take a while the first time.
                DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                    if proc.isRunning { proc.terminate() }
                }
                let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                proc.waitUntilExit()
                // The PNG is an extra copy of the pairing secret; the app shows the QR itself.
                try? FileManager.default.removeItem(at: png)
                if proc.terminationStatus == 0,
                   let range = output.range(of: #"https://[^\s]+#pair=[0-9A-Za-z_-]+"#, options: .regularExpression) {
                    continuation.resume(returning: String(output[range]))
                } else {
                    let scrubbed = output.replacingOccurrences(
                        of: #"https?://\S+"#, with: "<url>", options: .regularExpression)
                    let tail = String(scrubbed.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
                    let reason = tail.isEmpty ? "exit \(proc.terminationStatus)" : tail
                    continuation.resume(throwing: RemoteDaemonError.pairing(reason))
                }
            }
        }
    }
}
