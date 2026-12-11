// Fetches the Claude limits straight from Anthropic, like Claude Code's
// `/usage` command: GET api.anthropic.com/api/oauth/usage with Claude Code's
// own login (its OAuth access token in the "Claude Code-credentials"
// Keychain item, read with /usr/bin/security, so macOS doesn't prompt). Works whether
// Claude Code runs in a terminal, an editor or another app.
//
// The token is read from the Keychain (through /usr/bin/security, like
// Claude Code) once per launch (kept in memory only,
// read again if Anthropic answers 401) and sent only to api.anthropic.com;
// it is never logged or written anywhere but its own Keychain item.
// Claude Code renews the token (about every 9 hours) only while it runs, so
// a login that isn't used for a while (a second account) expires. Then
// Sysbar renews it the way Claude Code does (its refresh token, sent only
// to platform.claude.com) and saves the new tokens back into the same
// Keychain item, so Claude Code keeps working with them. This endpoint is
// internal to Claude Code and undocumented, so it may change.

import Foundation
import Security

@MainActor
final class ClaudeUsageFetcher {
    enum Status: Equatable { case idle, fetching, ok(Date), failed(String) }

    private(set) var status: Status = .idle { didSet { onChange(status) } }
    var onChange: (Status) -> Void = { _ in }
    /// The last fetch's error per account ("" = default login); empty when all worked.
    private(set) var accountErrors: [String: String] = [:] { didSet { onAccountErrors(accountErrors) } }
    var onAccountErrors: ([String: String]) -> Void = { _ in }
    private var lastAttempt = Date.distantPast
    /// Automatic fetches; the refresh button fetches at any time.
    static let interval: TimeInterval = 300

    /// Called every tick; fetches when due.
    func tick() {
        guard Settings.claudeFetch, Date().timeIntervalSince(lastAttempt) >= Self.interval else { return }
        fetch()
    }

    /// `force` (the refresh button) skips the wait Anthropic asked for after a 429.
    func fetch(force: Bool = false) {
        guard status != .fetching else { return }
        if force { Self.loginsLock.withLock { Self.backoff.removeAll() } }
        lastAttempt = Date()
        status = .fetching
        Task.detached(priority: .utility) {
            let accounts = Self.loginServices()
            var results: [(String, Result<[String: Any], FetchError>)] = []
            for (service, account) in accounts {
                results.append((account, await Self.request(service: service)))
            }
            await MainActor.run {
                var failures: [String] = []
                var errors: [String: String] = [:]
                for (account, result) in results {
                    switch result {
                    case .success(let entry): ClaudeUsageStore.append(entry, account: account)
                    case .failure(let error):
                        errors[account] = error.message
                        failures.append(accounts.count > 1
                            ? "\(account.isEmpty ? tr("Main account", "Conta principal") : account): \(error.message)"
                            : error.message)
                    }
                }
                self.accountErrors = errors
                if accounts.isEmpty {
                    self.status = .failed(tr("No Claude Code login found in the Keychain.",
                                             "Nenhum login do Claude Code encontrado no Chaves."))
                } else {
                    self.status = failures.isEmpty ? .ok(Date()) : .failed(failures.joined(separator: "\n"))
                }
            }
        }
    }

    /// Claude Code's logins: its Keychain items "Claude Code-credentials"
    /// (default) and "Claude Code-credentials-<id>" (other config dirs).
    /// Listing reads only names, so it doesn't prompt.
    nonisolated static func loginServices() -> [(service: String, account: String)] {
        let base = "Claude Code-credentials"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let list = items as? [[String: Any]] else { return [] }
        let services = Set(list.compactMap { $0[kSecAttrService as String] as? String }
            .filter { $0 == base || $0.hasPrefix(base + "-") })
        return services.sorted().map { service in
            let id = service == base ? "" : String(service.dropFirst(base.count + 1))
            return (service, id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        }
    }

    struct FetchError: Error { let message: String }

    nonisolated private static func request(service: String) async -> Result<[String: Any], FetchError> {
        if let wait = loginsLock.withLock({ backoff[service] }), wait.until > Date() {
            return .failure(FetchError(message: wait.message))
        }
        guard var login = cachedLogin(service: service) else {
            return .failure(FetchError(message: tr("Claude Code login not found or not allowed in the Keychain.",
                                                   "Login do Claude Code não encontrado ou não permitido no Chaves.")))
        }
        // An expired token isn't sent: Anthropic answers it with 429 (not
        // 401), which looks like rate limiting. Renew it first.
        if let expires = login.expires, expires < Date().addingTimeInterval(60) {
            switch await renew(service: service) {
            case .success(let renewed):
                login = renewed
                loginsLock.withLock { logins[service] = renewed }
            case .failure(let error):
                return .failure(error)
            }
        }
        let (token, plan) = (login.token, login.plan)
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Sysbar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            return .failure(FetchError(message: tr("No connection to Anthropic.", "Sem conexão com a Anthropic.")))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { forgetLogin(service: service) }  // renewed by Claude Code: read it again next time
        if code == 429 {
            forgetLogin(service: service)  // read again: Claude Code may have renewed it
            // Rate limited: wait as long as Anthropic asks (Retry-After,
            // seconds), else 15 minutes, instead of retrying every 5.
            let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
            let seconds = header.flatMap(Double.init).map { min(max($0, 60), 3600) } ?? 900
            let until = Date().addingTimeInterval(seconds)
            let detail = errorDetail(data).map { " (\($0))" } ?? ""
            let message = tr("Anthropic answered HTTP 429, too many requests\(detail). Next try at \(until.formatted(date: .omitted, time: .shortened)), or press Refresh.",
                             "A Anthropic respondeu HTTP 429, requisições demais\(detail). Próxima tentativa às \(until.formatted(date: .omitted, time: .shortened)), ou aperte Atualizar.")
            loginsLock.withLock { backoff[service] = (until, message) }
            return .failure(FetchError(message: message))
        }
        loginsLock.withLock { _ = backoff.removeValue(forKey: service) }
        guard code == 200 else {
            let detail = errorDetail(data).map { ": \($0)" } ?? "."
            return .failure(FetchError(message: code == 401
                ? expiredMessage(service)
                : tr("Anthropic answered HTTP \(code)\(detail)", "A Anthropic respondeu HTTP \(code)\(detail)")))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(FetchError(message: tr("Unexpected answer from Anthropic.", "Resposta inesperada da Anthropic.")))
        }
        var entry: [String: Any] = ["t": Date().timeIntervalSince1970]
        if let plan { entry["plan"] = plan }
        for (key, name) in [("five_hour", "five"), ("seven_day", "seven")] {
            guard let w = obj[key] as? [String: Any],
                  let p = (w["utilization"] as? NSNumber)?.doubleValue, p >= 0, p <= 1000 else { continue }
            let reset: Double? = (w["resets_at"] as? String).flatMap(parseDate)?.timeIntervalSince1970
                ?? (w["resets_at"] as? NSNumber)?.doubleValue
            guard let reset else { continue }
            entry[name] = ["p": p, "r": reset]
        }
        guard entry["five"] != nil || entry["seven"] != nil else {
            return .failure(FetchError(message: tr("No limits in Anthropic's answer (fields: \(obj.keys.sorted().joined(separator: ", "))).",
                                                   "Sem limites na resposta da Anthropic (campos: \(obj.keys.sorted().joined(separator: ", ")))).")))
        }
        return .success(entry)
    }

    /// Claude Code's OAuth client (its CLIENT_ID and TOKEN_URL).
    nonisolated private static let oauthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    nonisolated private static let oauthTokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!

    /// Renews an expired login like Claude Code does and saves it back into
    /// its Keychain item. Reads the item again first: if Claude Code renewed
    /// it meanwhile, that token is used and nothing is sent.
    nonisolated private static func renew(service: String) async -> Result<(token: String, plan: String?, expires: Date?), FetchError> {
        let failed = { (why: String) in
            Result<(token: String, plan: String?, expires: Date?), FetchError>.failure(FetchError(message:
                tr("Login expired and couldn't be renewed (\(why)). Open Claude Code with this account once.",
                   "Login expirado e não foi possível renová-lo (\(why)). Abra o Claude Code com esta conta uma vez.")))
        }
        guard var item = keychainItem(service: service),
              var oauth = item["claudeAiOauth"] as? [String: Any] else {
            return .failure(FetchError(message: tr("Claude Code login not found or not allowed in the Keychain.",
                                                   "Login do Claude Code não encontrado ou não permitido no Chaves.")))
        }
        if let fresh = parse(oauth), let expires = fresh.expires, expires > Date().addingTimeInterval(60) {
            return .success(fresh)
        }
        guard let refreshToken = oauth["refreshToken"] as? String, !refreshToken.isEmpty else {
            return .failure(FetchError(message: expiredMessage(service)))
        }
        var body: [String: Any] = ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": oauthClientID]
        if let scopes = oauth["scopes"] as? [String], !scopes.isEmpty { body["scope"] = scopes.joined(separator: " ") }
        var request = URLRequest(url: oauthTokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Sysbar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            return failed(tr("no connection", "sem conexão"))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200,
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = answer["access_token"] as? String, !access.isEmpty,
              let lifetime = (answer["expires_in"] as? NSNumber)?.doubleValue else {
            // The token endpoint's errors are {"error": "invalid_grant", ...}.
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return failed("HTTP \(code)" + (reason.map { ", \($0)" } ?? ""))
        }
        oauth["accessToken"] = access
        if let newRefresh = answer["refresh_token"] as? String, !newRefresh.isEmpty { oauth["refreshToken"] = newRefresh }
        oauth["expiresAt"] = NSNumber(value: Int64((Date().timeIntervalSince1970 + lifetime) * 1000))
        if let scope = answer["scope"] as? String, !scope.isEmpty {
            oauth["scopes"] = scope.split(separator: " ").map(String.init)
        }
        item["claudeAiOauth"] = oauth
        // The refresh token may have been rotated: if this save fails, the
        // old one in the Keychain no longer works and Claude Code must log in
        // again, so say so.
        guard saveKeychainItem(item, service: service), let renewed = parse(oauth) else {
            return failed(tr("couldn't save it in the Keychain", "não deu para salvar no Chaves"))
        }
        return .success(renewed)
    }

    nonisolated private static func expiredMessage(_ service: String) -> String {
        service == "Claude Code-credentials"
            ? tr("Login expired: open Claude Code once to renew it.", "Login expirado: abra o Claude Code uma vez para renová-lo.")
            : tr("Login expired: open Claude Code with this account (its CLAUDE_CONFIG_DIR) once to renew it.",
                 "Login expirado: abra o Claude Code com esta conta (o CLAUDE_CONFIG_DIR dela) uma vez para renová-lo.")
    }

    /// Anthropic's error message ({"error": {"type", "message"}}), shortened.
    /// The answer to a usage request carries no credentials.
    nonisolated private static func errorDetail(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = obj["error"] as? [String: Any] else { return nil }
        let text = (error["message"] as? String) ?? (error["type"] as? String) ?? ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(140))
    }

    /// Per login: no requests before this date (after an HTTP 429).
    nonisolated(unsafe) fileprivate static var backoff: [String: (until: Date, message: String)] = [:]

    nonisolated private static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Logins read this session, so the Keychain (and its password prompt)
    /// is used once per account per launch, and again only after a 401.
    nonisolated(unsafe) private static var logins: [String: (token: String, plan: String?, expires: Date?)] = [:]
    nonisolated fileprivate static let loginsLock = NSLock()

    nonisolated private static func cachedLogin(service: String) -> (token: String, plan: String?, expires: Date?)? {
        if let cached = loginsLock.withLock({ logins[service] }),
           cached.expires.map({ $0 > Date() }) ?? true { return cached }
        guard let fresh = login(service: service) else { return nil }
        loginsLock.withLock { logins[service] = fresh }
        return fresh
    }

    nonisolated private static func forgetLogin(service: String) {
        loginsLock.withLock { _ = logins.removeValue(forKey: service) }
    }

    /// A login's OAuth access token (and plan), read from the Keychain.
    nonisolated private static func login(service: String) -> (token: String, plan: String?, expires: Date?)? {
        (keychainItem(service: service)?["claudeAiOauth"] as? [String: Any]).flatMap(parse)
    }

    nonisolated private static func parse(_ oauth: [String: Any]) -> (token: String, plan: String?, expires: Date?)? {
        guard let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let expires = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return (token, oauth["subscriptionType"] as? String, expires)
    }

    // The Keychain is used through /usr/bin/security, the same tool Claude
    // Code uses, never through the Security API: the item's access list and
    // partition list already allow that tool, so macOS never asks for the
    // password, also not after a Sysbar update (an unsigned app looks new to
    // the Keychain at every build) or after Claude Code saves a renewed token.

    /// Claude Code's whole Keychain item (JSON).
    nonisolated private static func keychainItem(service: String) -> [String: Any]? {
        guard let out = securityTool(["find-generic-password", "-s", service, "-w"]), !out.isEmpty else { return nil }
        let text = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    /// Saves the item like Claude Code does (`security -i`, so the secret is
    /// passed on stdin, never as an argument), then reads it back to check.
    nonisolated private static func saveKeychainItem(_ item: [String: Any], service: String) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: item, options: [.withoutEscapingSlashes]),
              let account = keychainAccount(service: service),
              !account.contains("\""), !service.contains("\"") else { return false }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        _ = securityTool(["-i"], input: "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -X \"\(hex)\"\n")
        let saved = (keychainItem(service: service)?["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String
        return saved != nil && saved == (item["claudeAiOauth"] as? [String: Any])?["accessToken"] as? String
    }

    /// The item's account name (attributes only: no password prompt).
    nonisolated private static func keychainAccount(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [String: Any])?[kSecAttrAccount as String] as? String
    }

    /// Runs /usr/bin/security; nil if it fails or takes over 30 s.
    nonisolated private static func securityTool(_ arguments: [String], input: String? = nil) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let output = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do { try process.run() } catch { return nil }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timer)
        if let input {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        return process.terminationStatus == 0 ? data : nil
    }
}
