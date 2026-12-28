import Foundation
import Security

// The 1Password item with your Google login. These IDs aren't secret: reading it still needs your approval.
struct OnePasswordItem: Codable, Equatable {
    private static let key = "googleOnePasswordItem"

    let account: String, vault: String, id: String

    static func saved(_ store: UserDefaults = .standard) -> OnePasswordItem? {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(OnePasswordItem.self, from: $0) }
    }
    func save(_ store: UserDefaults = .standard) { store.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static func delete(_ store: UserDefaults = .standard) { store.removeObject(forKey: key) }
}

struct GoogleCredentials {
    let account: String, password: String, code: String?
    let read = Date()
    // Codes change every 30 seconds, and Google accepts the one before, so a recent code still works.
    var codeIsFresh: Bool { code != nil && Date().timeIntervalSince(read) < 20 }
}

// What the sign-in choice needs from 1Password, so tests can stand in for it.
protocol LoginReader: AnyObject {
    func accounts() async throws -> [OnePassword.Account]
    func choices(in account: OnePassword.Account) async throws -> [OnePassword.Choice]
    func read(_ item: OnePasswordItem) async throws -> GoogleCredentials
    func cancel()
}

// Reads one item through 1Password's command-line tool. 1Password asks you to approve, and nothing read is
// kept, written down or logged. QuietVPN never changes anything in 1Password.
final class OnePassword: LoginReader {
    enum Problem: Error, CustomStringConvertible {
        case missing, disconnected, declined, slow, noPassword, noCode, failed
        var description: String {
            switch self {
            case .missing: "1Password's command-line tool isn't installed."
            case .disconnected: "1Password's app isn't connected to its command-line tool. In 1Password, open Settings > Developer and turn on “Integrate with 1Password CLI”."
            case .declined: "The request wasn't approved in 1Password."
            case .slow: "1Password didn't answer in time."
            case .noPassword: "That item has no email address or password."
            case .noCode: "That item has no one-time password. Add one in 1Password so QuietVPN can answer Google's 2FA."
            case .failed: "1Password couldn't open that item."
            }
        }
    }

    struct Account: Equatable {
        let id: String, email: String, address: String
    }

    struct Choice: Equatable {
        let item: OnePasswordItem
        let title: String, user: String, vault: String
    }

    private static let places = ["/opt/homebrew/bin/op", "/usr/local/bin/op"]
    private static let signer = "identifier \"com.1password.op\" and anchor apple generic and certificate leaf[subject.OU] = \"2BUA8C4S2C\""
    private let lock = NSLock()
    private var process: Process?
    private var late = false
    private var cancelled = false

    // Only a tool signed by 1Password may be asked for your password.
    static func tool() -> URL? {
        places.lazy.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }.first { url in
            var code: SecStaticCode?, requirement: SecRequirement?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(signer as CFString, [], &requirement) == errSecSuccess else { return false }
            return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
        }
    }

    // The accounts the 1Password app is signed in to. Listing them doesn't unlock anything.
    func accounts() async throws -> [Account] {
        let accounts = try Self.accounts(try await run(["account", "list"]))
        guard !accounts.isEmpty else { throw Problem.disconnected }
        return accounts
    }

    // Google logins in one account. 1Password asks you to approve each account separately.
    func choices(in account: Account) async throws -> [Choice] {
        try Self.choices(try await run(["item", "list", "--categories", "Login", "--account", account.id]), account: account.id)
    }

    func read(_ item: OnePasswordItem) async throws -> GoogleCredentials {
        try Self.credentials(try await run(["item", "get", item.id, "--vault", item.vault, "--account", item.account]))
    }

    // Takes down a request that no longer matters.
    func cancel() {
        lock.withLock {
            cancelled = true
            if process?.isRunning == true { process?.terminate() }
        }
    }

    private func run(_ arguments: [String]) async throws -> Data {
        guard let tool = Self.tool() else { throw Problem.missing }
        return try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(with: Result { try self.launch(tool, arguments + ["--format", "json"]) })
            }
        }
    }

    private func launch(_ tool: URL, _ arguments: [String]) throws -> Data {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        // Leave out anything that could point the tool at another account or server.
        process.environment = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR"].contains($0.key) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try lock.withLock {
            guard !cancelled else { throw Problem.declined }
            try process.run()
            self.process = process
            late = false
        }
        let limit = DispatchWorkItem {
            self.lock.withLock { self.late = true }
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: limit)
        var complaint = Data()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) { complaint = errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        process.waitUntilExit()
        limit.cancel()
        guard process.terminationStatus == 0 else {
            throw lock.withLock({ late }) ? Problem.slow : Self.problem(String(decoding: complaint, as: UTF8.self))
        }
        return data
    }

    // Sort the tool's error into a known kind. Its own words may name accounts or items, so don't pass them on.
    static func problem(_ message: String) -> Problem {
        let message = message.lowercased()
        if ["dismissed", "denied", "cancel"].contains(where: message.contains) { return .declined }
        if ["timeout", "timed out"].contains(where: message.contains) { return .slow }
        if ["not signed in", "no account", "connect", "integration"].contains(where: message.contains) { return .disconnected }
        return .failed
    }

    static func accounts(_ data: Data) throws -> [Account] {
        struct Item: Decodable { let account_uuid: String, email: String?, url: String? }
        return try JSONDecoder().decode([Item].self, from: data).map {
            Account(id: $0.account_uuid, email: $0.email ?? "", address: $0.url ?? "")
        }
    }

    static func choices(_ data: Data, account: String) throws -> [Choice] {
        struct Item: Decodable {
            struct Vault: Decodable { let id: String, name: String? }
            struct Link: Decodable { let href: String? }
            let id: String, title: String?, vault: Vault, urls: [Link]?, additional_information: String?
        }
        return try JSONDecoder().decode([Item].self, from: data).compactMap { item in
            let google = (item.urls ?? []).contains { link in
                guard let text = link.href, let host = URL(string: text.contains("://") ? text : "https://" + text)?.host?.lowercased()
                else { return false }
                return host == "google.com" || host.hasSuffix(".google.com")
            }
            guard google, let user = item.additional_information.flatMap(Login.email) else { return nil }
            return Choice(item: OnePasswordItem(account: account, vault: item.vault.id, id: item.id),
                          title: item.title ?? "Google", user: user, vault: item.vault.name ?? "")
        }
    }

    static func credentials(_ data: Data) throws -> GoogleCredentials {
        struct Item: Decodable {
            struct Field: Decodable { let type: String?, purpose: String?, value: String?, totp: String? }
            let fields: [Field]?
        }
        let fields = (try? JSONDecoder().decode(Item.self, from: data))?.fields ?? []
        guard let user = fields.first(where: { $0.purpose == "USERNAME" })?.value.flatMap(Login.email),
              let password = fields.first(where: { $0.purpose == "PASSWORD" })?.value, !password.isEmpty else { throw Problem.noPassword }
        let code = fields.first { $0.type == "OTP" && $0.totp?.isEmpty == false }?.totp
        return GoogleCredentials(account: user, password: password, code: code)
    }
}
