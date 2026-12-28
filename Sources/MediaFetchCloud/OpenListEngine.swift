import Darwin
import Foundation
import MediaFetchCore
import Security

#if !MEDIAFETCH_STORE_PROFILE
public protocol OpenListCredentialStoring: Sendable {
    func load() -> String?
    func save(_ password: String)
}

/// Login-keychain generic password; never written to UserDefaults or logs.
public struct KeychainOpenListCredentialStore: OpenListCredentialStoring {
    public let service: String
    public let account = "openlist-admin"

    public init(service: String = "com.simon.mediafetch.openlist") { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func load() -> String? {
        var result: AnyObject?
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ password: String) {
        let data = Data(password.utf8)
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

public final class InMemoryOpenListCredentialStore: OpenListCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var password: String?
    public init(password: String? = nil) { self.password = password }
    public func load() -> String? { lock.withLock { password } }
    public func save(_ password: String) { lock.withLock { self.password = password } }
}

/// Owns a private OpenList (the AList successor) child process: bound to
/// 127.0.0.1 on a random port, its own data directory, an admin password
/// kept in the Keychain, and no WebDAV/FTP/S3 servers. OpenList keeps the
/// drive accounts in its own database inside that directory.
public final class OpenListEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var executable: URL
        public var dataDirectory: URL
        public var credentials: OpenListCredentialStoring

        public init(executable: URL, dataDirectory: URL = OpenListEngine.defaultDataDirectory,
                    credentials: OpenListCredentialStoring = KeychainOpenListCredentialStore()) {
            self.executable = executable
            self.dataDirectory = dataDirectory
            self.credentials = credentials
        }
    }

    public static let adminUser = "admin"

    public static func findExecutable() -> URL? {
        ["/opt/homebrew/bin/openlist", "/usr/local/bin/openlist", "/opt/homebrew/bin/alist", "/usr/local/bin/alist"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public static var defaultDataDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaFetch", isDirectory: true)
            .appendingPathComponent("openlist", isDirectory: true)
    }

    private let configuration: Configuration
    private var process: Process?
    private let lock = NSLock()

    public init(configuration: Configuration) { self.configuration = configuration }

    public var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// Starts the engine and returns a logged-in client once it answers.
    public func start(session: URLSession = .shared) async throws -> OpenListClient {
        let manager = FileManager.default
        let dir = configuration.dataDirectory
        try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        terminateStaleEngine()

        let port = try Self.freeLoopbackPort()
        try writeConfig(port: port)
        let password: String
        if let saved = configuration.credentials.load() {
            password = saved
        } else {
            password = Self.randomSecret()
        }
        // Idempotent: re-applying keeps the Keychain and the engine's database in step.
        // On a fresh database there is no admin yet (OpenList 4.2 only creates one at
        // server start, from OPENLIST_ADMIN_PASSWORD), so this is a no-op there.
        try setAdminPassword(password)
        configuration.credentials.save(password)

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", Self.watchdogScript, "mediafetch-openlist", configuration.executable.path,
                          "server", "--data", dir.path, "--no-prefix"]
        task.currentDirectoryURL = dir
        var environment = ProcessInfo.processInfo.environment
        environment["OPENLIST_ADMIN_PASSWORD"] = password
        task.environment = environment
        task.standardOutput = FileHandle.nullDevice
        let log = dir.appendingPathComponent("engine.log")
        manager.createFile(atPath: log.path, contents: nil)
        task.standardError = (try? FileHandle(forWritingTo: log)) ?? FileHandle.nullDevice
        do { try task.run() } catch { throw OpenListError.notRunning(error.localizedDescription) }
        lock.withLock { process = task }
        try? String(task.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)

        let client = OpenListClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!, session: session) {
            (OpenListEngine.adminUser, password)
        }
        for _ in 0..<150 {
            if !task.isRunning { throw OpenListError.notRunning(Self.tail(of: log)) }
            if await client.ping() {
                // OpenList logs the initial admin password in clear text when it
                // creates the admin; mask it in place (same length, so the engine's
                // open file handles keep working).
                Self.mask(password, inLogsUnder: dir)
                return client
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        stop()
        throw OpenListError.notRunning(String(localized: "15 秒内没有响应"))
    }

    public func stop() {
        let task: Process? = lock.withLock {
            let current = process
            process = nil
            return current
        }
        guard let task, task.isRunning else { return }
        task.terminate()
        let deadline = Date().addingTimeInterval(5)
        while task.isRunning && Date() < deadline { usleep(50_000) }
        if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: pidFile)
    }

    // MARK: Internals

    private var pidFile: URL { configuration.dataDirectory.appendingPathComponent("engine.pid") }

    private func terminateStaleEngine() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(cString: buffer)
            if path.hasSuffix("/sh") || path.hasSuffix("openlist") || path.hasSuffix("alist") {
                kill(pid, SIGTERM)
                for _ in 0..<50 where kill(pid, 0) == 0 { usleep(100_000) }
            }
        }
        try? FileManager.default.removeItem(at: pidFile)
    }

    /// Merges our overrides into OpenList's own `config.json`: loopback only,
    /// no TLS, no WebDAV/FTP/SFTP/S3 servers, temp files inside our directory.
    func writeConfig(port: Int) throws {
        let url = configuration.dataDirectory.appendingPathComponent("config.json")
        var config = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0).objectValue } ?? [:]
        var scheme = config["scheme"]?.objectValue ?? [:]
        scheme["address"] = "127.0.0.1"
        scheme["http_port"] = .number(Double(port))
        scheme["https_port"] = -1
        scheme["force_https"] = false
        scheme["unix_file"] = ""
        config["scheme"] = .object(scheme)
        config["force"] = false
        config["site_url"] = ""
        config["temp_dir"] = .string(configuration.dataDirectory.appendingPathComponent("temp").path)
        for server in ["ftp", "sftp", "s3"] {
            var section = config[server]?.objectValue ?? [:]
            section["enable"] = false
            config[server] = .object(section)
        }
        var log = config["log"]?.objectValue ?? [:]
        log["enable"] = true
        log["name"] = .string(configuration.dataDirectory.appendingPathComponent("log/openlist.log").path)
        config["log"] = .object(log)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(JSONValue.object(config)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func setAdminPassword(_ password: String) throws {
        let process = Process()
        process.executableURL = configuration.executable
        process.arguments = ["admin", "set", password, "--data", configuration.dataDirectory.path]
        process.currentDirectoryURL = configuration.dataDirectory
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { throw OpenListError.notRunning(error.localizedDescription) }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: data.suffix(200), as: UTF8.self).replacingOccurrences(of: password, with: "•••")
            throw OpenListError.notRunning(String(localized: "无法设置管理员密码") + " " + detail)
        }
    }

    static func mask(_ secret: String, inLogsUnder dir: URL) {
        let needle = Data(secret.utf8)
        guard !needle.isEmpty else { return }
        var files = [dir.appendingPathComponent("engine.log")]
        if let logs = try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("log"), includingPropertiesForKeys: nil) {
            files += logs
        }
        let mask = Data(repeating: UInt8(ascii: "*"), count: needle.count)
        for file in files {
            guard let data = try? Data(contentsOf: file), data.range(of: needle) != nil,
                  let handle = try? FileHandle(forUpdating: file) else { continue }
            var searchStart = data.startIndex
            while let range = data.range(of: needle, in: searchStart..<data.endIndex) {
                try? handle.seek(toOffset: UInt64(range.lowerBound))
                try? handle.write(contentsOf: mask)
                searchStart = range.upperBound
            }
            try? handle.close()
        }
    }

    static let watchdogScript = """
    "$@" &
    child=$!
    parent=$PPID
    trap 'kill -TERM "$child" 2>/dev/null; wait "$child"; exit 0' TERM INT HUP
    while kill -0 "$parent" 2>/dev/null; do
        if ! kill -0 "$child" 2>/dev/null; then wait "$child"; exit $?; fi
        sleep 1
    done
    kill -TERM "$child" 2>/dev/null
    wait "$child"
    """

    static func freeLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw OpenListError.notRunning(String(localized: "无法分配端口")) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw OpenListError.notRunning(String(localized: "无法分配端口")) }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
    }

    private static func tail(of url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return String(localized: "进程已退出") }
        return text.split(separator: "\n").suffix(3).joined(separator: " ")
    }
}
#endif
