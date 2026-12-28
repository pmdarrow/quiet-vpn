import Foundation
import os

// Connection history, kept in ~/Library/Logs/QuietVPN.log and in macOS's log, which can drop entries
// within hours. Use fixed stages and error codes, never URL components, cookie metadata, account
// names or external error text. Every message is stored as readable text.
struct Log {
    private let system = Logger(subsystem: "me.pmdarrow.QuietVPN", category: "app")
    private let file: LogFile?

    init(file: LogFile?) { self.file = file }

    func notice(_ message: String) {
        system.notice("\(message, privacy: .public)")
        file?.write(message)
    }

    func error(_ message: String) {
        system.error("\(message, privacy: .public)")
        file?.write("Error: " + message)
    }
}

// Only the app writes the file, so tests never add to it.
let log = Log(file: Bundle.main.bundleIdentifier == "me.pmdarrow.QuietVPN" ? LogFile(LogFile.standard) : nil)

// A log file readable only by you. When it reaches the limit it replaces the previous one, so the
// two together never use more than twice the limit.
final class LogFile {
    static let standard = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/QuietVPN.log")

    private let path: String
    private let previous: String
    private let limit: Int
    private let lock = NSLock()
    private let time: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return format
    }()

    init(_ url: URL, limit: Int = 1_000_000) {
        path = url.path
        previous = url.deletingPathExtension().appendingPathExtension("old.log").path
        self.limit = limit
    }

    // Write each line straight away so the last ones survive a crash.
    func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let text = message.components(separatedBy: .controlCharacters).joined(separator: " ")
        let line = Data("\(time.string(from: Date())) \(text)\n".utf8)
        var info = stat()
        if lstat(path, &info) == 0, Int(info.st_size) + line.count > limit { rename(path, previous) }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}
