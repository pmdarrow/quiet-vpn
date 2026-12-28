import Foundation
import Security
import Synchronization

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

// What the sign-in choice needs from 1Password, so tests can stand in for it.
protocol LoginReader: AnyObject {
    func accounts() async throws -> [OnePassword.Account]
    func choices(in account: OnePassword.Account) async throws -> [OnePassword.Choice]
    func validate(_ choice: OnePassword.Choice) async throws
    func cancel()
}

// Only request individual fields from the signed CLI. A full item can include the OTP seed,
// notes and unrelated secrets. Never fall back to reading one, even if a field is missing.
final class OnePassword: LoginReader, Sendable {
    enum Factor: String { case password, code }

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
    private struct State {
        var process: Process?
        var late = false
        var cancelled = false
    }
    private let state = Mutex(State())
    typealias Simulation = @MainActor @Sendable ([String], Bool) throws -> Data
    private let simulate: Simulation?

    init(simulate: Simulation? = nil) { self.simulate = simulate }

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
        let accounts = try Self.accounts(try await run(["account", "list", "--format", "json"]))
        guard !accounts.isEmpty else { throw Problem.disconnected }
        return accounts
    }

    // Google logins in one account. 1Password asks you to approve each account separately.
    func choices(in account: Account) async throws -> [Choice] {
        try Self.choices(try await run(["item", "list", "--categories", "Login", "--account", account.id,
                                       "--format", "json"]), account: account.id)
    }

    // Validate IDs before putting them into a secret reference. Neither the profile nor a saved
    // preference may supply a field name, a query string or an extra command-line option.
    private func checkAccount(_ item: OnePasswordItem, expected: String) async throws {
        for id in [item.account, item.vault, item.id] {
            guard (1...128).contains(id.utf8.count),
                  id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { throw Problem.failed }
        }
        let value = try await field(.username, in: item)
        guard let user = Login.email(value) else { throw Problem.noPassword }
        guard user == expected else { throw Problem.failed }
    }

    private enum Field: String {
        case username, password
        case passwordPurpose = "password?attribute=purpose"
    }

    private func field(_ field: Field, in item: OnePasswordItem) async throws -> String {
        let reference = "op://\(item.vault)/\(item.id)/\(field.rawValue)"
        let data = try await run(["read", reference, "--account", item.account, "--no-newline"])
        // Preserve whitespace in the password, including a trailing newline.
        guard let value = String(data: data, encoding: .utf8), !value.isEmpty else { throw Problem.noPassword }
        return value
    }

    // --otp returns only the generated code, even if the OTP field has a custom label.
    private func codeArguments(_ item: OnePasswordItem) -> [String] {
        ["item", "get", item.id, "--vault", item.vault, "--account", item.account, "--otp"]
    }

    func validate(_ choice: Choice) async throws {
        try await checkAccount(choice.item, expected: choice.user)
        guard try await field(.passwordPurpose, in: choice.item).lowercased() == "password" else { throw Problem.noPassword }
        // Setup needs the exit status only. Send the code directly to /dev/null.
        _ = try await run(codeArguments(choice.item), discardOutput: true)
    }

    func read(_ factor: Factor, in item: OnePasswordItem, expected: String) async throws -> String {
        try await checkAccount(item, expected: expected)
        switch factor {
        case .password: return try await field(.password, in: item)
        case .code:
            let data = try await run(codeArguments(item))
            let digits = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard digits.utf8.count == 6, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { throw Problem.noCode }
            return digits
        }
    }

    // Takes down a request that no longer matters.
    func cancel() {
        state.withLock {
            $0.cancelled = true
            if $0.process?.isRunning == true { $0.process?.terminate() }
        }
    }

    private func run(_ arguments: [String], discardOutput: Bool = false) async throws -> Data {
        guard !state.withLock({ $0.cancelled }) else { throw Problem.declined }
        if let simulate { return try await simulate(arguments, discardOutput) }
        guard let tool = Self.tool() else { throw Problem.missing }
        return try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(with: Result { try self.launch(tool, arguments, discardOutput: discardOutput) })
            }
        }
    }

    private func launch(_ tool: URL, _ arguments: [String], discardOutput: Bool) throws -> Data {
        let process = Process(), output = discardOutput ? nil : Pipe(), errors = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        // Leave out anything that could point the tool at another account or server.
        process.environment = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR"].contains($0.key) }
        process.standardInput = FileHandle.nullDevice
        if let output { process.standardOutput = output }
        else { process.standardOutput = FileHandle.nullDevice }
        process.standardError = errors
        try state.withLock {
            guard !$0.cancelled else { throw Problem.declined }
            guard $0.process == nil else { throw Problem.failed }
            try process.run()
            $0.process = process
            $0.late = false
        }
        let limit = DispatchWorkItem {
            self.state.withLock {
                guard $0.process === process, process.isRunning else { return }
                $0.late = true
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: limit)
        var complaint = Data()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) { complaint = errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        reading.wait()
        process.waitUntilExit()
        limit.cancel()
        let late = try state.withLock {
            $0.process = nil
            guard !$0.cancelled else { throw Problem.declined }
            return $0.late
        }
        guard process.terminationStatus == 0 else {
            throw late ? Problem.slow : Self.problem(String(decoding: complaint, as: UTF8.self))
        }
        return data
    }

    // Sort the tool's error into a known kind. Its own words may name accounts or items, so don't pass them on.
    static func problem(_ message: String) -> Problem {
        let message = message.lowercased()
        if ["dismissed", "denied", "cancel"].contains(where: message.contains) { return .declined }
        if ["timeout", "timed out"].contains(where: message.contains) { return .slow }
        if ["not signed in", "no account", "connect", "integration"].contains(where: message.contains) { return .disconnected }
        if ["one-time password", "otp field", "totp"].contains(where: message.contains) { return .noCode }
        if message.contains("field") && message.contains("password") { return .noPassword }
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
}
