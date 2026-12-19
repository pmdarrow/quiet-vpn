import Foundation

func testUptime() {
    let start = Date(timeIntervalSince1970: 1_000_000)
    func at(_ seconds: Double) -> String { Uptime.text(since: start, now: start.addingTimeInterval(seconds)) }
    check(at(0) == "Connected · 00:00:00", "uptime starts at zero")
    check(at(59.9) == "Connected · 00:00:59", "uptime seconds only")
    check(at(60) == "Connected · 00:01:00", "uptime minutes")
    check(at(3600 + 4 * 60 + 9) == "Connected · 01:04:09", "uptime hours")
    check(at(26 * 3600) == "Connected · 26:00:00", "uptime past a day")
    check(at(-5) == "Connected · 00:00:00", "uptime never negative")
}
