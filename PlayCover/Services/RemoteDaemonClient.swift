//
//  RemoteDaemonClient.swift
//  PlayCover
//

import Foundation
import Security

/// Where playcover-remote lives and how its daemon is addressed. PLAYTOUCH_DAEMON_PORT, PLAYTOUCH_BUILD_DIR and
/// PLAYTOUCH_HOST are the same overrides daemon.py understands (they only matter for tests).
enum RemoteDaemonConfig {
    static var directory: String {
        UserDefaults.standard.string(forKey: RemotePlayService.pathKey) ?? RemotePlayService.defaultPath
    }

    static var scriptURL: URL {
        URL(fileURLWithPath: directory).appendingPathComponent("daemon.py")
    }

    static var buildDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["PLAYTOUCH_BUILD_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return URL(fileURLWithPath: directory).appendingPathComponent("build")
    }

    static var port: Int {
        Int(ProcessInfo.processInfo.environment["PLAYTOUCH_DAEMON_PORT"] ?? "") ?? 19469
    }

    /// Same detection as daemon.py: the daemon listens on the interface of the default route (nothing is sent).
    static var host: String {
        if let custom = ProcessInfo.processInfo.environment["PLAYTOUCH_HOST"], !custom.isEmpty { return custom }
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return "127.0.0.1" }
        defer { close(sock) }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(9).bigEndian
        inet_pton(AF_INET, "192.168.0.1", &target.sin_addr)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return "127.0.0.1" }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &length) }
        }
        guard named == 0 else { return "127.0.0.1" }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buffer)
    }

    /// True when something accepts TCP connections on host:port.
    static func isListening(host: String, port: Int) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, host, &target.sin_addr) == 1 else { return false }
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// PATH for child processes; GUI apps do not inherit the shell's, and python3 may live in Homebrew.
    static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        return env
    }
}

enum RemoteDaemonError: LocalizedError {
    case noSecret
    case noScript(String)
    case noCertificate
    case notReady
    case badResponse
    case http(Int, String)
    case pairing(String)

    var errorDescription: String? {
        switch self {
        case .noScript(let path):
            return String(format: NSLocalizedString("remoteplay.daemon.error.noScript", comment: ""), path)
        case .noSecret: return NSLocalizedString("remoteplay.daemon.error.noSecret", comment: "")
        case .noCertificate: return NSLocalizedString("remoteplay.daemon.error.noCert", comment: "")
        case .notReady: return NSLocalizedString("remoteplay.daemon.error.notReady", comment: "")
        case .badResponse: return NSLocalizedString("remoteplay.daemon.error.badResponse", comment: "")
        case .http(let code, let message):
            return String(format: NSLocalizedString("remoteplay.daemon.error.http", comment: ""), code, message)
        case .pairing(let message):
            return String(format: NSLocalizedString("remoteplay.daemon.error.pair", comment: ""), message)
        }
    }
}

/// What GET /session and POST /start return.
struct RemoteDaemonSession {
    var running: Bool
    var starting: Bool
    var bundleId: String?
    var name: String?
    var url: URL?
    var inject: String?
    var headless: Bool?
    var codec: String?

    init(json: [String: Any]) {
        running = json["running"] as? Bool ?? false
        starting = json["starting"] as? Bool ?? false
        bundleId = json["bundleId"] as? String
        name = json["name"] as? String
        url = (json["url"] as? String).flatMap { URL(string: $0) }
        inject = json["inject"] as? String
        headless = json["headless"] as? Bool
        codec = json["codec"] as? String
    }
}

/// HTTPS client for daemon.py. Authenticates with the pairing secret from build/daemon.json and trusts only the
/// certificate stored in build/tls.crt (certificate pinning; the daemon's certificate is self-signed).
/// Neither the secret nor session URLs are ever logged.
final class RemoteDaemonClient: NSObject, URLSessionDelegate {
    static let shared = RemoteDaemonClient()

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    // MARK: - API
    func fetchSession() async throws -> RemoteDaemonSession {
        RemoteDaemonSession(json: try await json("GET", "/session", timeout: 5))
    }

    func start(bundleId: String, inject: String, headless: Bool, codec: String) async throws -> RemoteDaemonSession {
        let body: [String: Any] = ["bundleId": bundleId, "inject": inject, "headless": headless, "codec": codec]
        // The daemon waits up to 150 s for host.py (compiling, game window).
        return RemoteDaemonSession(json: try await json("POST", "/start", body: body, timeout: 170))
    }

    func stop() async throws {
        _ = try await json("POST", "/stop", body: [:], timeout: 30)
    }

    /// For app quit: the main thread is already inside applicationWillTerminate.
    func stopBlocking(timeout: TimeInterval) {
        guard let request = try? makeRequest("POST", "/stop", body: [:], timeout: timeout) else { return }
        let semaphore = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { _, _, _ in semaphore.signal() }.resume()
        _ = semaphore.wait(timeout: .now() + timeout)
    }

    // MARK: - Plumbing
    private func json(_ method: String, _ path: String, body: [String: Any]? = nil,
                      timeout: TimeInterval) async throws -> [String: Any] {
        let request = try makeRequest(method, path, body: body, timeout: timeout)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RemoteDaemonError.badResponse }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            throw RemoteDaemonError.http(http.statusCode, object?["error"] as? String ?? "")
        }
        guard let object = object else { throw RemoteDaemonError.badResponse }
        return object
    }

    private func makeRequest(_ method: String, _ path: String, body: [String: Any]?,
                             timeout: TimeInterval) throws -> URLRequest {
        guard let secret = Self.readSecret() else { throw RemoteDaemonError.noSecret }
        var components = URLComponents()
        components.scheme = "https"
        components.host = RemoteDaemonConfig.host
        components.port = RemoteDaemonConfig.port
        components.path = path
        guard let url = components.url else { throw RemoteDaemonError.badResponse }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(secret, forHTTPHeaderField: "X-PlayTouch-Pair")
        if let body = body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func readSecret() -> String? {
        let file = RemoteDaemonConfig.buildDirectory.appendingPathComponent("daemon.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secret = object["secret"] as? String, !secret.isEmpty else { return nil }
        return secret
    }

    /// DER bytes of build/tls.crt (PEM). Read on every handshake: the daemon makes a new certificate
    /// when the Mac's IP changes.
    static func pinnedCertificate() -> Data? {
        let file = RemoteDaemonConfig.buildDirectory.appendingPathComponent("tls.crt")
        guard let pem = try? String(contentsOf: file, encoding: .utf8),
              let begin = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----",
                                  range: begin.upperBound..<pem.endIndex) else { return nil }
        return Data(base64Encoded: String(pem[begin.upperBound..<end.lowerBound]),
                    options: .ignoreUnknownCharacters)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let pinned = Self.pinnedCertificate(),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              SecCertificateCopyData(leaf) as Data == pinned else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
