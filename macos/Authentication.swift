import CommonCrypto
import Foundation
import Security
import SQLite3

enum Authentication {
    static func isCursorInstalled() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let appPaths = ["/Applications/Cursor.app", home + "/Applications/Cursor.app",
                        "/Applications/Cursor Nightly.app", home + "/Applications/Cursor Nightly.app"]
        return (candidatePaths() + appPaths).contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// Ordered install locations to probe. `CURSOR_STATE_VSCDB_PATH` overrides
    /// for tests and custom installs when set to a non-empty value.
    static func candidatePaths() -> [String] {
        if let override = ProcessInfo.processInfo.environment["CURSOR_STATE_VSCDB_PATH"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [override]
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            home + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb",
            home + "/Library/Application Support/Cursor Nightly/User/globalStorage/state.vscdb",
        ]
    }

    /// Async entry point for the app. Runs blocking SQLite I/O off the main
    /// actor so a locked database cannot freeze the menu bar.
    /// Keychain reads are serialized and respect this request's prompt policy.
    ///
    /// The desktop app refreshes its access token only while it is open.
    /// Cadence refreshes from the saved refresh token in memory, so usage
    /// keeps loading after Grok Build quits. Nothing is written back.
    static func automaticToken(allowPrompt: Bool = false, forceRefresh: Bool = false) async throws -> String {
        let paths = candidatePaths()
        let session: StoredSession = try await Task.detached(priority: .utility) {
            var lastError: Error = UsageError.message(CursorAccess.openApp)
            var sawInstall = false
            for path in paths {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                sawInstall = true
                do { return try readSession(at: path, allowPrompt: allowPrompt) }
                catch { lastError = error }
                // A readable install owns the error. Falling through to a
                // missing Nightly copy would hide a keychain cancellation.
                break
            }
            if !sawInstall { throw UsageError.message(CursorAccess.openApp) }
            throw lastError
        }.value
        return try await CursorAccess.resolve(session, forceRefresh: forceRefresh)
    }

    /// Synchronous reader for a single database file. Exposed for tests with
    /// temporary SQLite fixtures. `password` injects the keychain secret so
    /// tests never touch the login keychain.
    static func readToken(at path: String, allowPrompt: Bool = false, password: Data? = nil) throws -> String {
        try readSession(at: path, allowPrompt: allowPrompt, password: password).access
    }

    /// Access token plus the refresh token, when one is stored. Both may be
    /// sealed with the same login-keychain secret. The refresh token is what
    /// lets usage load while the desktop app is quit.
    static func readSession(at path: String, allowPrompt: Bool = false, password: Data? = nil) throws -> StoredSession {
        // Prefer a direct read-only open; fall back to a temp copy when the
        // live database is locked or WAL recovery needs write access.
        let raw: (access: String, refresh: String?)
        do {
            raw = try querySession(at: path)
        } catch {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("cadence-state-\(UUID().uuidString).vscdb").path
            do {
                try FileManager.default.copyItem(atPath: path, toPath: tmp)
                defer { try? FileManager.default.removeItem(atPath: tmp) }
                raw = try querySession(at: tmp)
            } catch {
                // Fall through to the original error below when the copy also fails.
                throw error
            }
        }
        let refresh = try raw.refresh.flatMap { stored -> String? in
            let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "\"\"" else { return nil }
            return try present(stored, allowPrompt: allowPrompt, password: password)
        }
        return StoredSession(access: try present(raw.access, allowPrompt: allowPrompt, password: password), refresh: refresh)
    }

    private static func present(_ raw: String, allowPrompt: Bool, password: Data?) throws -> String {
        let cleaned = try cleanToken(raw)
        guard cleaned.hasPrefix(CursorSessionSeal.envelope) else { return cleaned }
        if let password { return try CursorSessionSeal.decrypt(cleaned, password: password) }
        return try CursorSessionSeal.unlock(cleaned, allowPrompt: allowPrompt)
    }

    private static func querySession(at path: String) throws -> (access: String, refresh: String?) {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            throw UsageError.message(CursorAccess.openApp)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "SELECT key, value FROM ItemTable WHERE key IN ('cursorAuth/accessToken', 'cursorAuth/refreshToken')", -1, &statement, nil) == SQLITE_OK else {
            throw UsageError.message(CursorAccess.loginMissing)
        }
        var access: String?
        var refresh: String?
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 0), let value = sqlite3_column_text(statement, 1) else { continue }
            switch String(cString: key) {
            case "cursorAuth/accessToken": access = String(cString: value)
            case "cursorAuth/refreshToken": refresh = String(cString: value)
            default: break
            }
        }
        guard let access else { throw UsageError.message(CursorAccess.loginMissing) }
        return (access, refresh)
    }

    /// Trim whitespace and unwrap JSON-quoted storage values.
    /// Cursor's `state.vscdb` values are JSON-encoded, so tokens may arrive as
    /// `"eyJ..."` with surrounding quotes.
    static func cleanToken(_ raw: String) throws -> String {
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw UsageError.message(CursorAccess.signInFirst) }
        if token.hasPrefix("\"") && token.hasSuffix("\"") && token.count >= 2,
           let data = token.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? String {
            token = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if token.hasPrefix("\"") && token.hasSuffix("\"") && token.count >= 2 {
            token = String(token.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !token.isEmpty else { throw UsageError.message(CursorAccess.signInFirst) }
        return token
    }
}

struct StoredSession: Sendable {
    var access: String
    var refresh: String?
}

/// Decides when the saved access token can be used and when it has to be
/// renewed. The desktop app does this only while it is running; Cadence does
/// it from the stored refresh token and keeps the new access token in memory.
enum CursorAccess {
    static let leeway: TimeInterval = 5 * 60
    static let deviceBoundPrefix = "session_rt_"
    /// Public desktop client id embedded in Grok Build. No client secret.
    static let clientID = "KbZUR41cY7W6zRSdpSUJ7I7mLYBKOCmB"
    static let openApp = "Open Grok Build and sign in, then retry."
    static let signInExpired = "Grok Build sign-in expired. Open Grok Build and sign in, then retry."
    static let deviceBound = "This Grok Build sign-in is tied to the open desktop app. Open Grok Build, then retry."
    static let loginMissing = "Grok Build sign-in not found. Open Grok Build and sign in."
    static let signInFirst = "Sign in to Grok Build first."

    static func expiry(of token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        let base64 = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = json["exp"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let exp = number.doubleValue
        guard exp.isFinite, exp > 0 else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// Tokens without an `exp` claim are tried as-is. A JWT inside the leeway
    /// window is renewed before the usage call can fail.
    static func isUsable(_ token: String, now: Date, leeway: TimeInterval = CursorAccess.leeway) -> Bool {
        guard let exp = expiry(of: token) else { return true }
        return exp.timeIntervalSince(now) > leeway
    }

    static func refreshBody(refreshToken: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": refreshToken,
        ])
    }

    static func refreshedAccessToken(from data: Data, status: Int) throws -> String {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if object?["shouldLogout"] as? Bool == true { throw UsageError.message(signInExpired) }
        if (200...299).contains(status), let token = object?["access_token"] as? String, !token.isEmpty {
            return token
        }
        throw UsageError.message(status == 401 || status == 403
            ? signInExpired
            : "Grok Build could not refresh the saved sign-in (HTTP \(status)). Try again later.")
    }

    static func resolve(_ session: StoredSession, forceRefresh: Bool = false, now: Date = Date(),
                        cache: SessionAccessCache = .shared,
                        refresh: @escaping @Sendable (String) async throws -> String = { try await CursorAPI.refreshAccess(refreshToken: $0) }) async throws -> String {
        let refreshToken = session.refresh?.trimmingCharacters(in: .whitespacesAndNewlines)
        var hasher = Hasher()
        hasher.combine(refreshToken ?? "")
        let fingerprint = hasher.finalize()
        if !forceRefresh, isUsable(session.access, now: now) { return session.access }
        if !forceRefresh, let cached = await cache.get(fingerprint: fingerprint, now: now) { return cached }
        guard let refreshToken, !refreshToken.isEmpty else {
            if isUsable(session.access, now: now) { return session.access }
            throw UsageError.message(signInExpired)
        }
        // Device-bound sessions need a key that stays inside the desktop app.
        // Sending the sealed refresh token would just be rejected.
        guard !refreshToken.hasPrefix(deviceBoundPrefix) else { throw UsageError.message(deviceBound) }
        let renewed = try await cache.singleFlight(fingerprint: fingerprint) { try await refresh(refreshToken) }
        await cache.store(fingerprint: fingerprint, access: renewed, exp: expiry(of: renewed))
        return renewed
    }
}

/// In-memory access token from a refresh. Keyed by the refresh token so a
/// different signed-in account cannot reuse it. Never written to disk.
actor SessionAccessCache {
    static let shared = SessionAccessCache()
    private var fingerprint: Int?
    private var access: String?
    private var exp: Date?
    private var inflight: (fingerprint: Int, id: UUID, task: Task<String, Error>)?

    func get(fingerprint: Int, now: Date) -> String? {
        guard self.fingerprint == fingerprint, let access else { return nil }
        if let exp, exp.timeIntervalSince(now) <= CursorAccess.leeway { return nil }
        return access
    }

    func store(fingerprint: Int, access: String, exp: Date?) {
        self.fingerprint = fingerprint
        self.access = access
        self.exp = exp
    }

    func reset() {
        fingerprint = nil
        access = nil
        exp = nil
        inflight?.task.cancel()
        inflight = nil
    }

    func singleFlight(fingerprint: Int, _ work: @escaping @Sendable () async throws -> String) async throws -> String {
        if let inflight, inflight.fingerprint == fingerprint { return try await inflight.task.value }
        let id = UUID()
        // Detached so the refresh can run while this actor waits. A task
        // created here would stay on the actor and never start.
        let task = Task.detached { try await work() }
        inflight = (fingerprint, id, task)
        defer { if inflight?.id == id { inflight = nil } }
        return try await task.value
    }
}

/// Cursor seals `cursorAuth/accessToken` as `cursor-safe-storage:v1:` plus
/// base64 of Chromium's `v10` ciphertext. The AES key is PBKDF2-HMAC-SHA1 of
/// the "Cursor Safe Storage" login-keychain password (salt `saltysalt`,
/// 1003 rounds, 16 bytes). The dialog asks for this Mac's login password.
enum CursorSessionSeal {
    static let envelope = "cursor-safe-storage:v1:"
    static let macPasswordHelp = "Click Refresh or Settings → Retry to unlock the saved Grok Build sign-in. When macOS asks, use this Mac’s login password and choose Always Allow. The prompt says “Cursor Safe Storage”. Background checks will not ask."

    private static let salt = Data("saltysalt".utf8)
    private static let iv = Data(repeating: 0x20, count: 16)
    private static let iterations: UInt32 = 1003
    private static let identities: [(service: String, account: String)] = [
        ("Cursor Safe Storage", "Cursor Key"),
        ("Cursor Safe Storage", "Cursor"),
        ("Chromium Safe Storage", "Chromium Key"),
    ]
    private final class KeyCache: @unchecked Sendable {
        private let lock = NSLock()
        private var password: Data?
        func get() -> Data? { lock.lock(); defer { lock.unlock() }; return password }
        func set(_ password: Data?) { lock.lock(); defer { lock.unlock() }; self.password = password }
    }
    private static let keys = KeyCache()

    private enum OpenFailure: Error { case wrongKey }

    private enum KeychainResult {
        case data(Data)
        case missing
        case needsPrompt
        case cancelled
    }

    static func decrypt(_ stored: String, password: Data) throws -> String {
        do { return try open(stored, password: password) }
        catch is OpenFailure { throw UsageError.message("Grok Build’s saved session could not be unlocked.") }
    }

    /// Reads the login keychain, prompting only when `allowPrompt` is set.
    /// A password that successfully opens the session is kept in memory so
    /// later refreshes do not ask again.
    static func unlock(_ stored: String, allowPrompt: Bool) throws -> String {
        if let cached = cached() {
            if let token = try? open(stored, password: cached) { return token }
            store(nil)
        }
        var locked: [(service: String, account: String)] = []
        for identity in identities {
            switch lookup(service: identity.service, account: identity.account, prompt: false) {
            case .data(let password):
                if let token = try? open(stored, password: password) {
                    store(password)
                    return token
                }
            case .missing:
                continue
            case .needsPrompt, .cancelled:
                locked.append(identity)
            }
        }
        guard allowPrompt, !locked.isEmpty else {
            throw UsageError.message(locked.isEmpty
                ? "Grok Build’s saved session could not be unlocked. Open Grok Build and sign in, then press Retry."
                : macPasswordHelp)
        }
        for identity in locked {
            switch lookup(service: identity.service, account: identity.account, prompt: true) {
            case .data(let password):
                if let token = try? open(stored, password: password) {
                    store(password)
                    return token
                }
            case .missing:
                continue
            case .cancelled, .needsPrompt:
                throw UsageError.message(macPasswordHelp)
            }
        }
        throw UsageError.message("Grok Build’s saved session could not be unlocked. Open Grok Build and sign in, then press Retry.")
    }

    private static func open(_ stored: String, password: Data) throws -> String {
        guard stored.hasPrefix(envelope),
              let cipher = Data(base64Encoded: String(stored.dropFirst(envelope.count)), options: .ignoreUnknownCharacters),
              cipher.starts(with: Data("v10".utf8)), cipher.count > 3 else {
            throw UsageError.message("Grok Build’s saved session uses an unrecognized lock. Open Grok Build and sign in, then press Retry.")
        }
        let key = try deriveKey(password)
        let body = cipher.dropFirst(3)
        var output = Data(count: body.count)
        var moved = 0
        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outputBytes in
            body.withUnsafeBytes { bodyBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                bodyBytes.baseAddress, body.count,
                                outputBytes.baseAddress, outputBytes.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw OpenFailure.wrongKey }
        output.removeSubrange(moved..<output.count)
        guard let text = String(data: output, encoding: .utf8) else { throw OpenFailure.wrongKey }
        return try Authentication.cleanToken(text)
    }

    private static func deriveKey(_ password: Data) throws -> Data {
        var key = Data(count: 16)
        let status: Int32 = password.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                key.withUnsafeMutableBytes { keyBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.bindMemory(to: Int8.self).baseAddress, password.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), iterations,
                                         keyBytes.bindMemory(to: UInt8.self).baseAddress, 16)
                }
            }
        }
        guard status == kCCSuccess else { throw OpenFailure.wrongKey }
        return key
    }

    private static func lookup(service: String, account: String, prompt: Bool) -> KeychainResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = KeychainReader.copyMatching(query, allowPrompt: prompt, result: &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, !data.isEmpty else { return .missing }
            return .data(data)
        case errSecItemNotFound:
            return .missing
        case errSecUserCanceled:
            return .cancelled
        case errSecInteractionNotAllowed, errSecAuthFailed:
            return .needsPrompt
        default:
            return prompt ? .cancelled : .needsPrompt
        }
    }

    private static func cached() -> Data? { keys.get() }

    private static func store(_ password: Data?) { keys.set(password) }
}
