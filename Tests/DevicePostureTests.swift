import Foundation

func testDevicePosture() throws {
    let now = Date(timeIntervalSince1970: 0.125)
    let zone = TimeZone(secondsFromGMT: -12_600)!
    func request(_ fields: String) -> Data {
        Data(#"{"dpc_request":{"ver":"1.0","correlation_id":"unit-1",\#(fields)}}"#.utf8)
    }
    func reply(_ fields: String) throws -> [String: Any] {
        let result = DevicePosture.response(to: request(fields), at: now, in: zone)
        let message = try JSONSerialization.jsonObject(with: result ?? Data()) as? [String: Any]
        check(message?.count == 1, "one response envelope")
        return message?["dpc_response"] as? [String: Any] ?? [:]
    }
    let info = try reply(#""client_info":true,"localtime":false,"timestamp":"server time""#)
    check(info["correlation_id"] as? String == "unit-1" && info["ver"] as? String == "1.0", "request correlation")
    check(info["timestamp"] as? String == "Thu Jan 01 00:00:00.125 1970", "fresh UTC timestamp")
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    let client = info["client_info"] as? [String: [String: String]]
    check(info.count == 4 && client == ["os": ["type": "macOS", "version": version]], "only real OS details")
    let clock = try reply(#""localtime":true"#)
    check(clock.count == 4 && clock["localtime"] as? [String: String] == [
        "date": "1969-12-31", "time": "20:30:00", "zone": "-0330"
    ], "local day and fractional UTC offset")
    let both = try reply(#""client_info":true,"localtime":true"#)
    check(both.count == 5 && both["localtime"] != nil && both["client_info"] != nil, "combined request")

    let running = [
        DevicePosture.RunningProcess(pid: 7, name: "com.example.sentry.Agent", path: "/opt/agent/com.example.sentry.Agent"),
        DevicePosture.RunningProcess(pid: 9, name: "SENTRYGUN", path: "/bin/SENTRYGUN"),
        DevicePosture.RunningProcess(pid: 12, name: "Sentry Notifications", path: "/Applications/Sentry.app/Notify"),
        DevicePosture.RunningProcess(pid: 15, name: "sentryd", path: "")
    ]
    func antivirus(_ options: String, _ list: [DevicePosture.RunningProcess]? = running) -> Data? {
        DevicePosture.response(to: request(#""antivirus":\#(options)"#), at: now, in: zone) { list }
    }
    func found(_ result: Data?) throws -> [[String: String]]? {
        let message = try JSONSerialization.jsonObject(with: result ?? Data()) as? [String: Any]
        let response = message?["dpc_response"] as? [String: Any]
        check(response?.count == 4 && response?["correlation_id"] as? String == "unit-1", "antivirus reply envelope")
        let av = response?["antivirus"] as? [String: Any]
        check(av?.count == 1, "only the process list")
        return av?["processes"] as? [[String: String]]
    }
    let matches = try found(antivirus(#"{"process_contains":["sentry","Sentry"],"process_max":10}"#))
    check(matches == [
        ["name": "com.example.sentry.Agent", "path": "/opt/agent/com.example.sentry.Agent", "status": "ON"],
        ["name": "Sentry Notifications", "path": "/Applications/Sentry.app/Notify", "status": "ON"],
        ["name": "sentryd", "path": "", "status": "ON"]
    ], "case-sensitive name matches, each process once")
    check(try found(antivirus(#"{"process_contains":["sentry","Sentry"],"process_max":2}"#))?.count == 2, "honor process_max")
    check(try found(antivirus(#"{"process_contains":["Norton"],"process_max":5}"#)) == [], "report no matching process")
    let mixed = DevicePosture.response(to: request(#""client_info":true,"antivirus":{"process_contains":["sentryd"],"process_max":1}"#),
                                       at: now, in: zone) { running }
    let mixedReply = (try JSONSerialization.jsonObject(with: mixed ?? Data()) as? [String: Any])?["dpc_response"] as? [String: Any]
    check(mixedReply?.count == 5 && mixedReply?["client_info"] != nil && mixedReply?["antivirus"] != nil, "antivirus with other checks")
    check(antivirus(#"{"process_contains":["sentry"],"process_max":5}"#, nil) == nil, "decline when processes cannot be listed")
    for options in [#"{"process_contains":["sentry"],"process_max":0}"#, #"{"process_contains":["sentry"],"process_max":51}"#,
                    #"{"process_contains":["sentry"],"process_max":1.5}"#, #"{"process_contains":["sentry"],"process_max":"5"}"#,
                    #"{"process_contains":["sentry"],"process_max":true}"#, #"{"process_contains":[],"process_max":5}"#,
                    #"{"process_contains":[""],"process_max":5}"#, #"{"process_contains":"sentry","process_max":5}"#,
                    #"{"process_contains":[1],"process_max":5}"#, #"{"process_max":5}"#, #"{"process_contains":["sentry"]}"#,
                    #"{"process_contains":["sentry"],"process_max":5,"extra":1}"#, "true", "{}"] {
        check(antivirus(options) == nil, "decline malformed antivirus request " + options)
    }
    let live = DevicePosture.runningProcesses()
    let me = getpid()
    check(live?.contains { $0.pid == me && !$0.path.isEmpty && $0.name == ($0.path as NSString).lastPathComponent } == true,
          "list this process by executable name")
    check(live?.contains { $0.pid == 1 && $0.name == "launchd" } == true, "list other users' processes")
    check(live.map { $0.map(\.pid) == $0.map(\.pid).sorted() } == true, "ordered by process ID")
    for invalid in [request(#""client_info":false"#), request(#""localtime":1"#),
                    request(#""client_info":"true""#), request(#""client_info":true,"unknown":true"#),
                    request(#""client_info":true,"unknown":{}"#), request(#""localtime":true,"timestamp":123"#),
                    Data(#"{"dpc_request":{"ver":"1.0","client_info":true}}"#.utf8),
                    Data(#"{"dpc_request":{"ver":"2.0","correlation_id":"x","client_info":true}}"#.utf8),
                    Data("invalid".utf8), Data(repeating: 32, count: 16_384) + request(#""client_info":true"#)] {
        check(DevicePosture.respond(invalid) == nil, "decline malformed or unsupported posture request")
    }
}
