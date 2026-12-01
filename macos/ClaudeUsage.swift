import Darwin
import Foundation
import Security

/// `Darwin.flock` is not the POSIX function under this SDK, so call it by name.
@_silgen_name("flock")
private func cadence_flock(_ fd: Int32, _ operation: Int32) -> Int32

/// Reads Claude plan limits (5-hour session and weekly) for the account
/// signed in to Claude Code. An expired access token is renewed with Claude
/// Code's public refresh call. The rotated refresh token is written back to
/// the same store, because the previous one stops working.
enum ClaudeUsage {
    static let keychainService = "Claude Code-credentials"
    /// Automatic checks are at least this far apart; the usage endpoint
    /// rate-limits aggressively and plan limits move slowly.
    static let checkInterval: TimeInterval = 300
    static let maxBackoff: TimeInterval = 1800
    /// Longer than two check intervals plus a backoff step, so a healthy
    /// reading never flickers to stale between polls.
    static let staleAfter: TimeInterval = 900
    /// Renew before the access token actually expires, so a poll does not
    /// land on a dead token.
    static let refreshLead: TimeInterval = 5 * 60
    /// Public Claude Code client id. No client secret.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let expiredSignIn = "Claude Code’s sign-in has expired. Use Claude Code once to renew it, then retry."
    static let signInAgain = "Sign in to Claude Code (run claude, then /login) and retry."
    static let saveFailed = "Claude renewed the sign-in but Cadence could not save it. Run claude, then /login, and retry."
    static let promptToRead = "Click Refresh or Settings → Retry to let Cadence read Claude Code’s sign-in. Background checks will not ask for your password."
    static let readCancelled = "Cadence was not allowed to read Claude Code’s sign-in. Press Retry and choose Always Allow."
    static let noSubscription = "Claude Code is not signed in with a Claude subscription, so there are no plan limits to show."

    struct RateLimited: LocalizedError {
        let retryAfter: TimeInterval?
        var errorDescription: String? { "Claude is rate limiting limit checks. Cadence will try again later." }
    }

    static func credentialsFile() -> String {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.claude"
        return directory + "/.credentials.json"
    }

    /// True when Claude Code has left a sign-in behind. The keychain probe asks
    /// for attributes only and forbids UI, so detection never shows a dialog.
    static func isInstalled() -> Bool {
        if FileManager.default.fileExists(atPath: credentialsFile()) { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let status = KeychainReader.copyMatching(query, allowPrompt: false, result: nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed || status == errSecAuthFailed
    }

    // MARK: Credentials

    enum Credential: Equatable {
        case token(String)
        case expired
        case unusable
    }

    struct Snapshot {
        var access: String
        var refresh: String?
        var expiresAt: Date?
        var scopes: [String]
    }

    enum SignInChoice {
        case ready(String)
        case renew(refreshToken: String, scopes: [String], fromKeychain: Bool, updateFile: Bool)
        case stop(String)
    }

    enum SavePlan: Equatable {
        case write
        case adopt(String)
    }

    enum FileSave: Equatable {
        case wrote
        case absent
        case adopt(String)
    }

    /// Extracts the OAuth access token from Claude Code's credential JSON.
    /// API-key setups have no `claudeAiOauth` entry and no plan limits to show.
    static func credential(from data: Data, at now: Date = Date()) -> Credential {
        guard let snapshot = snapshot(from: data) else { return .unusable }
        if let expiresAt = snapshot.expiresAt, expiresAt <= now { return .expired }
        return .token(snapshot.access)
    }

    static func snapshot(from data: Data) -> Snapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let refresh = (oauth["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let expiresAt = UsageParser.percent(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        let scopes = (oauth["scopes"] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
        return Snapshot(access: token, refresh: refresh, expiresAt: expiresAt, scopes: scopes)
    }

    static func isFresh(_ snapshot: Snapshot, now: Date, force: Bool) -> Bool {
        guard !force else { return false }
        guard let expiresAt = snapshot.expiresAt else { return true }
        return expiresAt.timeIntervalSince(now) > refreshLead
    }

    /// Keychain wins when it holds an OAuth sign-in. The file is used only
    /// when the keychain has no sign-in and can be read. A file that still
    /// holds the same refresh token is updated with the keychain.
    static func choose(keychain: Data?, file: Data?, keychainBlocked: Bool, keychainCancelled: Bool,
                       force: Bool, now: Date = Date()) -> SignInChoice {
        let key = keychain.flatMap { snapshot(from: $0) }
        let disk = file.flatMap { snapshot(from: $0) }
        if let key {
            if isFresh(key, now: now, force: force) { return .ready(key.access) }
            if let refresh = key.refresh {
                return .renew(refreshToken: refresh, scopes: key.scopes, fromKeychain: true, updateFile: disk?.refresh == refresh)
            }
            return .stop(expiredSignIn)
        }
        if keychainBlocked { return .stop(promptToRead) }
        if keychainCancelled { return .stop(readCancelled) }
        if let disk {
            if isFresh(disk, now: now, force: force) { return .ready(disk.access) }
            if let refresh = disk.refresh {
                return .renew(refreshToken: refresh, scopes: disk.scopes, fromKeychain: false, updateFile: true)
            }
            return .stop(expiredSignIn)
        }
        if keychain != nil || file != nil { return .stop(noSubscription) }
        return .stop(signInAgain)
    }

    static func refreshBody(refreshToken: String, scopes: [String]) throws -> Data {
        var payload: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ]
        if !scopes.isEmpty { payload["scope"] = scopes.joined(separator: " ") }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Replaces the three rotating fields and leaves every other key alone.
    static func applying(accessToken: String, refreshToken: String?, expiresAtMs: Double, to data: Data) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any] else {
            throw UsageError.message(saveFailed)
        }
        oauth["accessToken"] = accessToken
        if let refreshToken, !refreshToken.isEmpty { oauth["refreshToken"] = refreshToken }
        oauth["expiresAt"] = NSNumber(value: Int64(expiresAtMs.rounded()))
        root["claudeAiOauth"] = oauth
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    /// A store whose refresh token changed was renewed by Claude Code. Keep
    /// that copy. A matching token is safe to replace.
    static func savePlan(expectedRefresh: String, current: Data) -> SavePlan {
        guard let snapshot = snapshot(from: current), let refresh = snapshot.refresh else { return .write }
        if refresh != expectedRefresh { return .adopt(snapshot.access) }
        return .write
    }

    static func refreshResult(from data: Data, status: Int) throws -> (access: String, refresh: String?, expiresIn: TimeInterval) {
        if status == 400 || status == 401 { throw UsageError.message(signInAgain) }
        guard (200...299).contains(status),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access_token"] as? String, !access.isEmpty,
              let expires = object["expires_in"] as? NSNumber,
              CFGetTypeID(expires) != CFBooleanGetTypeID(),
              expires.doubleValue.isFinite, expires.doubleValue > 0 else {
            throw UsageError.message("Claude could not renew the saved sign-in (HTTP \(status)). Try again later.")
        }
        let refresh = (object["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (access, refresh, expires.doubleValue)
    }

    private enum KeychainResult {
        case data(Data), missing, needsPrompt, cancelled
    }

    private static func keychainData(prompt: Bool) -> KeychainResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        switch KeychainReader.copyMatching(query, allowPrompt: prompt, result: &item) {
        case errSecSuccess:
            guard let data = item as? Data, !data.isEmpty else { return .missing }
            return .data(data)
        case errSecItemNotFound: return .missing
        case errSecUserCanceled: return .cancelled
        case errSecInteractionNotAllowed, errSecAuthFailed: return .needsPrompt
        default: return prompt ? .cancelled : .needsPrompt
        }
    }

    @discardableResult
    private static func updateKeychain(_ data: Data, allowPrompt: Bool) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = KeychainReader.withInteraction(allowed: allowPrompt) { context in
            var query = query
            query[kSecUseAuthenticationContext as String] = context
            return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        return status == errSecSuccess
    }

    /// Writes the rotated fields only when the file still holds `expectedRefresh`.
    /// A file Claude Code changed is left as it is. A missing file is not created.
    static func writeFile(accessToken: String, refreshToken: String?, expiresAtMs: Double, expectedRefresh: String, path: String) throws -> FileSave {
        guard FileManager.default.fileExists(atPath: path) else { return .absent }
        let lockPath = path + ".lock"
        let fd = Darwin.open(lockPath, Darwin.O_CREAT | Darwin.O_RDWR, mode_t(0o600))
        guard fd >= 0 else { throw UsageError.message(saveFailed) }
        defer { Darwin.close(fd) }
        guard cadence_flock(fd, LOCK_EX) == 0 else { throw UsageError.message(saveFailed) }
        defer { _ = cadence_flock(fd, LOCK_UN) }
        guard let current = FileManager.default.contents(atPath: path) else { return .absent }
        if case .adopt(let access) = savePlan(expectedRefresh: expectedRefresh, current: current) { return .adopt(access) }
        let updated = try applying(accessToken: accessToken, refreshToken: refreshToken, expiresAtMs: expiresAtMs, to: current)
        let temp = path + ".cadence-\(UUID().uuidString).tmp"
        do {
            try updated.write(to: URL(fileURLWithPath: temp), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: temp))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            try? FileManager.default.removeItem(atPath: temp)
            throw UsageError.message(saveFailed)
        }
        return .wrote
    }

    /// Saves a rotated sign-in. A store that no longer holds the refresh token
    /// we used is left alone. Failing to save a new refresh token into the
    /// keychain we read it from is an error, and that access token is not used.
    static func commit(accessToken: String, refreshToken: String?, expiresIn: TimeInterval, expectedRefresh: String,
                       fromKeychain: Bool, updateFile: Bool, allowPrompt: Bool, now: Date = Date(),
                       filePath: String = credentialsFile(),
                       readKeychain: (() -> Data?)? = nil,
                       writeKeychain: ((Data, Bool) -> Bool)? = nil) throws -> String {
        let read = readKeychain ?? { if case .data(let data) = keychainData(prompt: allowPrompt) { return data }; return nil }
        let write = writeKeychain ?? { data, prompt in updateKeychain(data, allowPrompt: prompt) }
        let expiresAtMs = now.timeIntervalSince1970 * 1000 + expiresIn * 1000
        let rotated = refreshToken != nil && refreshToken != expectedRefresh
        var wrote = false
        var keychainAdopted: String?
        var fileAdopted: String?
        var keychainWriteFailed = false
        if fromKeychain {
            if let current = read() {
                switch savePlan(expectedRefresh: expectedRefresh, current: current) {
                case .write:
                    let updated = try applying(accessToken: accessToken, refreshToken: refreshToken, expiresAtMs: expiresAtMs, to: current)
                    if write(updated, allowPrompt) { wrote = true } else { keychainWriteFailed = true }
                case .adopt(let access):
                    keychainAdopted = access
                }
            } else {
                keychainWriteFailed = true
            }
        }
        if updateFile {
            switch try writeFile(accessToken: accessToken, refreshToken: refreshToken, expiresAtMs: expiresAtMs,
                                 expectedRefresh: expectedRefresh, path: filePath) {
            case .wrote: wrote = true
            case .absent: break
            case .adopt(let access): fileAdopted = access
            }
        }
        // The keychain is the copy Claude Code will read next. Its renewal wins,
        // and a failed write of a token we rotated must not be used.
        if let keychainAdopted { return keychainAdopted }
        if keychainWriteFailed { throw UsageError.message(saveFailed) }
        if wrote { return accessToken }
        if let fileAdopted { return fileAdopted }
        if rotated || fromKeychain || updateFile { throw UsageError.message(saveFailed) }
        return accessToken
    }

    private static func resolve(allowPrompt: Bool, forceRefresh: Bool, now: Date = Date(),
                                refresh: (String, [String]) async throws -> (access: String, refresh: String?, expiresIn: TimeInterval) = refreshAccess) async throws -> String {
        let keychain = keychainData(prompt: allowPrompt)
        let file = FileManager.default.contents(atPath: credentialsFile())
        let choice = choose(keychain: { if case .data(let data) = keychain { return data }; return nil }(),
                            file: file,
                            keychainBlocked: { if case .needsPrompt = keychain { return true }; return false }(),
                            keychainCancelled: { if case .cancelled = keychain { return true }; return false }(),
                            force: forceRefresh, now: now)
        switch choice {
        case .ready(let token):
            return token
        case .stop(let message):
            throw UsageError.message(message)
        case .renew(let refreshToken, let scopes, let fromKeychain, let updateFile):
            let renewed = try await refresh(refreshToken, scopes)
            return try commit(accessToken: renewed.access, refreshToken: renewed.refresh, expiresIn: renewed.expiresIn,
                              expectedRefresh: refreshToken, fromKeychain: fromKeychain, updateFile: updateFile,
                              allowPrompt: allowPrompt, now: now)
        }
    }

    // MARK: Parsing

    private static let windows: [(key: String, label: String, minutes: Double)] = [
        ("five_hour", "5 hours", 300),
        ("seven_day", "Weekly", 10080),
    ]

    static func parse(_ data: Data, at now: Date = Date()) throws -> [Quota] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.message("Claude returned an unrecognized limits response.")
        }
        // Function-local formatters: ISO8601DateFormatter is not Sendable.
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        var quotas: [Quota] = []
        for window in windows {
            // A window with no active period comes back null or without a reset.
            guard let entry = root[window.key] as? [String: Any],
                  let used = UsageParser.percent(entry["utilization"]), used <= 100,
                  let raw = entry["resets_at"] as? String,
                  let reset = fractional.date(from: raw) ?? plain.date(from: raw),
                  reset.timeIntervalSince(now) > -60,
                  reset.timeIntervalSince(now) <= window.minutes * 60 + 3600 else { continue }
            quotas.append(Quota(id: "claude-\(window.key)", name: "Claude · \(window.label)", used: used,
                                reset: reset, updated: now, windowMinutes: window.minutes,
                                staleAfter: staleAfter))
        }
        guard !quotas.isEmpty else { throw UsageError.message("Claude has no active usage windows for this account.") }
        return quotas.sorted { $0.reset < $1.reset }
    }

    // MARK: Network

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: CursorAPIRedirectGuard(), delegateQueue: nil)
    }()

    static func fetch(allowPrompt: Bool) async throws -> [Quota] {
        // Keychain and credential-file reads are blocking. Keep them off the
        // main actor so a locked item cannot freeze the menu bar.
        try await Task.detached(priority: .utility) {
            do {
                let token = try await resolve(allowPrompt: allowPrompt, forceRefresh: false)
                return try await usage(token)
            } catch let error as UsageError {
                guard case .rejected = error else { throw error }
                let token = try await resolve(allowPrompt: allowPrompt, forceRefresh: true)
                return try await usage(token)
            }
        }.value
    }

    private static func usage(_ token: String) async throws -> [Quota] {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("Cadence (macOS menu bar)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw UsageError.message("No response from Claude.") }
        switch response.statusCode {
        case 200: return try parse(data)
        case 401: throw UsageError.rejected("Claude rejected the sign-in. Use Claude Code once to renew it, then retry.")
        case 403: throw UsageError.message("Claude rejected the sign-in. Use Claude Code once to renew it, then retry.")
        case 429: throw RateLimited(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default: throw UsageError.message("Claude API error (HTTP \(response.statusCode)). Try refreshing later.")
        }
    }

    private static func refreshAccess(refreshToken: String, scopes: [String]) async throws -> (access: String, refresh: String?, expiresIn: TimeInterval) {
        guard let url = URL(string: "https://platform.claude.com/v1/oauth/token") else {
            throw UsageError.message(signInAgain)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = try refreshBody(refreshToken: refreshToken, scopes: scopes)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Cadence (macOS menu bar)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw UsageError.message("No response from Claude.") }
        return try refreshResult(from: data, status: response.statusCode)
    }
}
