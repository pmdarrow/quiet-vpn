import Darwin
import Foundation
import Security

// Checks from OpenVPN 3 Linux's openvpninc.json v1 profile, plus the macOS antivirus process check
// that OpenVPN Connect answers. Core handles ACC negotiation, encoding and fragmentation on the TLS channel.
enum DevicePosture {
    // The gateway may ask about the Falcon sensor. It cannot choose which
    // programs we inspect, or turn a matching filename into proof of protection.
    private static let agent = "com.crowdstrike.falcon.Agent"
    private static let allowedTerms: Set<String> = [
        "crowdstrike", "CrowdStrike", "falcon", "Falcon", "com.crowdstrike.falcon", agent
    ]
    private static let agentRequirement: SecRequirement? = {
        let rule = """
        anchor apple generic and identifier "\(agent)" and certificate leaf[subject.OU] = "X9E956P446"
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    struct RunningProcess: Equatable {
        let pid: Int32
        let name: String
        let path: String

        var isSensorPath: Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard name == agent, parts.count == 8, UUID(uuidString: String(parts[3])) != nil else { return false }
            return path == "/Library/SystemExtensions/\(parts[3])/\(agent).systemextension/Contents/MacOS/\(agent)"
        }
    }

    private static func signedByCrowdStrike(_ pid: Int32) -> Bool {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard let agentRequirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], agentRequirement) == errSecSuccess
    }

    static func respond(_ request: Data) -> Data? {
        response(to: request, at: Date(), in: .current)
    }

    static func response(to data: Data, at now: Date, in zone: TimeZone,
                         verify: (Int32) -> Bool = signedByCrowdStrike,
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
        var antivirusLimit: Int?
        for (name, value) in request {
            if ["ver", "correlation_id", "timestamp"].contains(name) { continue }
            if name == "antivirus" {
                guard let limit = sensorLimit(value) else { return nil }
                antivirusLimit = limit
                continue
            }
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            if !flag.boolValue { continue }
            guard name == "client_info" || name == "localtime" else { return nil }
            checks.insert(name)
        }
        guard !checks.isEmpty || antivirusLimit != nil else { return nil }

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
        if let antivirusLimit {
            // Fail rather than claim that nothing is running when the process list is unavailable.
            guard let running = processes() else { return nil }
            let found = running.filter(\.isSensorPath)
            guard found.allSatisfy({ verify($0.pid) }) else { return nil }
            reply["antivirus"] = ["processes": found.prefix(antivirusLimit).map {
                ["name": $0.name, "path": $0.path, "status": "ON"]
            }]
        }
        return try? JSONSerialization.data(withJSONObject: ["dpc_response": reply])
    }

    // Resolve the request against a fixed name before reading the process list.
    // Never use a string from the gateway to search the Mac.
    private static func sensorLimit(_ value: Any) -> Int? {
        guard let options = value as? [String: Any], options.count == 2,
              let terms = options["process_contains"] as? [String], (1...32).contains(terms.count),
              terms.allSatisfy(allowedTerms.contains), terms.contains(where: { agent.contains($0) }),
              let max = options["process_max"] as? NSNumber, CFGetTypeID(max) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(max), (1...50).contains(max.intValue) else { return nil }
        return max.intValue
    }

    // The kernel truncates command names. Only resolve paths for possible
    // sensor processes, independently of the gateway's requested search terms.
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
        var sensors = [RunningProcess]()
        let command = String(agent.prefix(Int(MAXCOMLEN)))
        for info in list.prefix(size / MemoryLayout<kinfo_proc>.stride) {
            let pid = info.kp_proc.p_pid
            let shortName = withUnsafeBytes(of: info.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard pid > 0, shortName == command else { continue }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            let path = String(cString: buffer)
            let process = RunningProcess(pid: pid, name: (path as NSString).lastPathComponent, path: path)
            if process.isSensorPath { sensors.append(process) }
        }
        return sensors.sorted { $0.pid < $1.pid }
    }
}
