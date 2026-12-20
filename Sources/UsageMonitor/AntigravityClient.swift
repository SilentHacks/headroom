import Foundation

struct AntigravityClient: Sendable {
    static let usageArguments = ["usage", "--json"]
    private static let commands = AntigravityUsageCommand()
    let store: AccountStore
    var usage: (@Sendable (UUID) async throws -> Data)? = nil

    func fetch(_ id: UUID) async throws -> UsageSnapshot {
        let credential = try AntigravityAuth.tokenData(id, store: store)
        let identity = try AntigravityAuth.identity(credential.data, unified: credential.unified)
        let data: Data
        if let usage { data = try await usage(id) }
        else {
            let executable = try AntigravityAuth.executable()
            let environment = try AntigravityAuth.environment(id, store: store)
            let directory = store.profile(id)
            try await Self.commands.requireSupportedVersion(for: executable, environment: environment, directory: directory)
            try Task.checkCancellation()
            data = try await ScopedCLI.run(executable: executable, arguments: Self.usageArguments,
                                           environment: environment, directory: directory, timeout: 30)
        }
        return try Self.snapshot(data, identity: identity)
    }

    static func snapshot(_ data: Data, identity: AccountIdentity?, now: Date = Date()) throws -> UsageSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]],
              groups.count <= 20 else { throw MonitorError.invalidResponse }
        var metrics: [UsageMetric] = []
        for group in groups {
            guard let name = text(group["name"]), let buckets = group["buckets"] as? [[String: Any]], buckets.count <= 20 else { continue }
            for (key, window) in [("5h", "5-hour"), ("weekly", "Weekly")] {
                for bucket in buckets where bucket["window"] as? String == key {
                    let fraction = (bucket["remaining_fraction"] as? NSNumber).flatMap { number -> Double? in
                        guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                              (0...1).contains(number.doubleValue) else { return nil }
                        return number.doubleValue
                    }
                    let reset = (bucket["reset_time"] as? String).flatMap(parseDate)
                    metrics.append(.init(title: "\(name) · \(window)", kind: .quota, value: fraction.map { $0 * 100 },
                                         resetsAt: reset.flatMap { $0 > now ? $0 : nil }))
                }
            }
        }
        guard !metrics.isEmpty else { throw MonitorError.invalidResponse }
        return UsageSnapshot(identity: identity, metrics: metrics, fetchedAt: now)
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 64 else { return nil }
        return text
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

actor AntigravityUsageCommand {
    private var cached: (executable: URL, modified: Date, requiresUpdate: Bool)?

    func requireSupportedVersion(for executable: URL, environment: [String: String], directory: URL) async throws {
        let modified = try? executable.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let requiresUpdate: Bool
        if let cached, cached.executable == executable, cached.modified == modified {
            requiresUpdate = cached.requiresUpdate
        } else {
            guard let version = try? await ScopedCLI.run(executable: executable, arguments: ["--version"],
                                                        environment: environment, directory: directory, timeout: 5) else { return }
            requiresUpdate = Self.requiresUpdate(version: String(decoding: version, as: UTF8.self))
            if let modified { cached = (executable, modified, requiresUpdate) }
        }
        if requiresUpdate {
            throw MonitorError.unsupported("Update the Antigravity CLI (agy) to 1.5.22 or newer to see limits.")
        }
    }

    static func requiresUpdate(version: String) -> Bool {
        let version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = version.hasPrefix("v") ? version.dropFirst() : version[...]
        let parts = number.split(separator: ".")
        guard parts.count >= 3, let major = Int(parts[0]), let minor = Int(parts[1]),
              let patch = Int(parts[2].prefix(while: { $0.isASCII && $0.isNumber })) else { return false }
        return (major, minor, patch) < (1, 5, 22)
    }
}

enum AntigravityAuth {
    private static let emailIdentityPrefix = "email:"
    static let callback = "https://antigravity.google/oauth-callback"
    // agy offers interactive Google sign-in only with a controlling terminal, which a
    // menu bar app lacks. script(1) gives sign-in a private pseudo-terminal.
    static let terminal = URL(fileURLWithPath: "/usr/bin/script")

    static func loginArguments() throws -> [String] {
        ["-q", "/dev/null", try executable().path, "acp", "--login"]
    }

    static func executable() throws -> URL {
        let paths = ["/opt/homebrew/bin/agy", "/usr/local/bin/agy",
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw MonitorError.unsupported("Install the official Antigravity CLI (agy) with Homebrew to sign in.")
        }
        return URL(fileURLWithPath: path)
    }

    static func home(_ id: UUID, store: AccountStore) -> URL {
        store.profile(id).deletingLastPathComponent().appendingPathComponent("home")
    }

    static func environment(_ id: UUID, store: AccountStore) throws -> [String: String] {
        try store.prepare(id)
        let launchers = store.profile(id).appendingPathComponent("bin")
        try installLaunchers(launchers)
        // Keep the SSH hints for older agy releases and force file storage explicitly on newer ones.
        return ["HOME": home(id, store: store).path, "SSH_TTY": "headroom",
                "SSH_CONNECTION": "127.0.0.1 0 127.0.0.1 0",
                "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1", "AGY_ACP_FORCE_FILE_STORAGE": "1",
                "PATH": "\(launchers.path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false", "TERM": "dumb", "NO_COLOR": "1"]
    }

    // agy opens the system browser itself. Failing launchers keep sign-in inside Headroom's
    // link and stop background refreshes from opening browser windows.
    private static func installLaunchers(_ directory: URL) throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            let attributes = try? manager.attributesOfItem(atPath: directory.path)
            guard isDirectory.boolValue, attributes?[.type] as? FileAttributeType == .typeDirectory else { throw MonitorError.invalidProfile }
        } else {
            do { try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            catch { throw MonitorError.invalidProfile }
        }
        for name in ["open", "xdg-open"] {
            let file = directory.appendingPathComponent(name)
            if let attributes = try? manager.attributesOfItem(atPath: file.path) {
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw MonitorError.invalidProfile }
                continue
            }
            guard manager.createFile(atPath: file.path, contents: Data("#!/bin/sh\nexit 1\n".utf8),
                                     attributes: [.posixPermissions: 0o700]) else { throw MonitorError.invalidProfile }
        }
    }

    static func tokenData(_ id: UUID, store: AccountStore) throws -> (data: Data, unified: Bool) {
        var fd = open(home(id, store: store).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
        defer { close(fd) }
        for component in [".gemini", "antigravity-cli"] {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
            close(fd)
            fd = next
        }
        var marker = stat()
        let unified = fstatat(fd, "antigravity-oauth-token-unified-session", &marker, AT_SYMLINK_NOFOLLOW) == 0
        if unified {
            guard marker.st_mode & S_IFMT == S_IFREG else { throw MonitorError.invalidProfile }
        } else if errno != ENOENT {
            throw MonitorError.invalidProfile
        }
        let name = unified ? "antigravity-oauth-token-unified" : "antigravity-oauth-token"
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
        defer { close(file) }
        var attributes = stat()
        guard fstat(file, &attributes) == 0, attributes.st_uid == geteuid(), attributes.st_mode & 0o022 == 0,
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 1_048_576 else { throw MonitorError.invalidProfile }
        do {
            let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: 1_048_577) ?? Data()
            return (data, unified)
        }
        catch { throw MonitorError.invalidProfile }
    }

    // Reads only identity claims. The token itself stays with agy, which owns refresh.
    static func identity(_ data: Data, unified: Bool = false) throws -> AccountIdentity? {
        guard let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MonitorError.signInRequired }
        if !unified {
            guard let token = file["token"] as? [String: Any],
                  let access = token["access_token"] as? String, !access.isEmpty,
                  (token["refresh_token"] as? String)?.isEmpty == false else { throw MonitorError.signInRequired }
        }
        let storedEmail = (file["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = storedEmail.flatMap { value in
            value.count <= 254 && value.range(of: #"^[^@\s]+@[^@\s]+$"#, options: .regularExpression) != nil ? value : nil
        }
        guard let idToken = file["id_token"] as? String, !idToken.isEmpty else {
            return email.map { AccountIdentity(accountID: emailIdentityPrefix + $0.lowercased(), organizationID: "", email: $0) }
        }
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw MonitorError.invalidResponse }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let decoded = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
              let subject = claims["sub"] as? String, !subject.isEmpty, subject.count <= 256 else { throw MonitorError.invalidResponse }
        let claimEmail = claims["email"] as? String
        return AccountIdentity(accountID: subject, organizationID: "",
                               email: claimEmail.flatMap { $0.isEmpty ? nil : $0 } ?? email ?? "")
    }

    static func usesEmailIdentity(_ identity: AccountIdentity) -> Bool {
        identity.accountID.hasPrefix(emailIdentityPrefix)
    }

    static func matches(_ lhs: AccountIdentity, _ rhs: AccountIdentity) -> Bool {
        lhs.matches(rhs) || ((usesEmailIdentity(lhs) || usesEmailIdentity(rhs)) &&
                            !lhs.email.isEmpty && lhs.email.caseInsensitiveCompare(rhs.email) == .orderedSame)
    }
}
