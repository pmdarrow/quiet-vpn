import Foundation

// "Connected · 01:04:09". Hours keep counting past a day.
enum Uptime {
    static func text(since start: Date, now: Date = Date()) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        return "Connected · " + String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}
