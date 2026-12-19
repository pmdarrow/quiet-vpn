import Darwin
import Foundation

// Checks from OpenVPN 3 Linux's openvpninc.json v1 profile, plus the macOS antivirus process check
// that OpenVPN Connect answers. Core handles ACC negotiation, encoding and fragmentation on the TLS channel.
enum DevicePosture {
    struct RunningProcess: Equatable {
        let pid: Int32
        let name: String
        let path: String
    }

    static func respond(_ request: Data) -> Data? {
        response(to: request, at: Date(), in: .current, processes: runningProcesses)
    }

    static func response(to data: Data, at now: Date, in zone: TimeZone,
                         processes: () -> [RunningProcess]? = runningProcesses) -> Data? {
        guard data.count <= 16_384,
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope.count == 1, let request = envelope["dpc_request"] as? [String: Any],
              request["ver"] as? String == "1.0",
              let id = request["correlation_id"] as? String, (1...256).contains(id.utf8.count),
              id.rangeOfCharacter(from: .controlCharacters) == nil,
              request["timestamp"] == nil || request["timestamp"] is String else { return nil }

        // Don't send a partial answer when a requested check isn't supported.
        var checks = Set<String>()
        var antivirus: (terms: [String], limit: Int)?
        for (name, value) in request {
            if ["ver", "correlation_id", "timestamp"].contains(name) { continue }
            if name == "antivirus" {
                guard let options = antivirusOptions(value) else { return nil }
                antivirus = options
                continue
            }
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            if !flag.boolValue { continue }
            guard name == "client_info" || name == "localtime" else { return nil }
            checks.insert(name)
        }
        guard !checks.isEmpty || antivirus != nil else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE MMM dd HH:mm:ss.SSS yyyy"
        var reply: [String: Any] = [
            "ver": "1.0", "correlation_id": id, "timestamp": formatter.string(from: now)
        ]
        if checks.contains("client_info") {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            reply["client_info"] = ["os": ["type": "macOS", "version": version]]
        }
        if checks.contains("localtime") {
            formatter.timeZone = zone
            formatter.dateFormat = "yyyy-MM-dd"
            let date = formatter.string(from: now)
            formatter.dateFormat = "HH:mm:ss"
            let time = formatter.string(from: now)
            formatter.dateFormat = "Z"
            reply["localtime"] = ["date": date, "time": time, "zone": formatter.string(from: now)]
        }
        if let antivirus {
            // Fail rather than claim that nothing is running when the process list is unavailable.
            guard let running = processes() else { return nil }
            let found = running.filter { process in antivirus.terms.contains { process.name.contains($0) } }
            reply["antivirus"] = ["processes": found.prefix(antivirus.limit).map {
                ["name": $0.name, "path": $0.path, "status": "ON"]
            }]
        }
        return try? JSONSerialization.data(withJSONObject: ["dpc_response": reply])
    }

    // OpenVPN Connect's request schema: process_contains is a list of names, process_max is 1 to 50.
    private static func antivirusOptions(_ value: Any) -> (terms: [String], limit: Int)? {
        guard let options = value as? [String: Any], options.count == 2,
              let terms = options["process_contains"] as? [String], (1...32).contains(terms.count),
              terms.allSatisfy({ (1...256).contains($0.utf8.count) }),
              let max = options["process_max"] as? NSNumber, CFGetTypeID(max) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(max), (1...50).contains(max.intValue) else { return nil }
        return (terms, max.intValue)
    }

    // Every process on this Mac, ordered by process ID. Names come from the executable path,
    // because the kernel's short name is cut off at 16 characters.
    static func runningProcesses() -> [RunningProcess]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        var list: [kinfo_proc] = []
        for _ in 0..<3 {
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return nil }
            list = Array(repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
            size = list.count * MemoryLayout<kinfo_proc>.stride
            if sysctl(&mib, u_int(mib.count), &list, &size, nil, 0) == 0 { break }
            guard errno == ENOMEM else { return nil }
            list = []
        }
        guard !list.isEmpty else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return list.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { info -> RunningProcess? in
            let pid = info.kp_proc.p_pid
            guard pid > 0 else { return nil }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            let path = length > 0 ? String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
            let name = path.isEmpty ? withUnsafeBytes(of: info.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            } : (path as NSString).lastPathComponent
            return name.isEmpty ? nil : RunningProcess(pid: pid, name: name, path: path)
        }.sorted { $0.pid < $1.pid }
    }
}
