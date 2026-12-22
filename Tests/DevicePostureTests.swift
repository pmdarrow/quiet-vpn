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

    let agent = "com.crowdstrike.falcon.Agent"
    let root = "/Library/SystemExtensions/01234567-89AB-CDEF-0123-456789ABCDEF"
    let path = "\(root)/\(agent).systemextension/Contents/MacOS/\(agent)"
    let sensor = DevicePosture.RunningProcess(pid: 7, name: agent, path: path)
    let running = [
        DevicePosture.RunningProcess(pid: 1, name: "Falcon Notes", path: "/Users/private/Falcon Notes"),
        DevicePosture.RunningProcess(pid: 2, name: agent, path: "/Users/private/" + agent),
        DevicePosture.RunningProcess(pid: 3, name: agent, path: ""),
        DevicePosture.RunningProcess(pid: 4, name: agent, path: root + "/" + agent),
        DevicePosture.RunningProcess(pid: 5, name: "falcon-helper", path: path),
        sensor
    ]
    func antivirus(_ options: String, _ list: [DevicePosture.RunningProcess]? = running,
                   verify: (Int32) -> Bool = { $0 == 7 }) -> Data? {
        DevicePosture.response(to: request(#""antivirus":\#(options)"#), at: now, in: zone, verify: verify) { list }
    }
    func found(_ result: Data?) throws -> [[String: String]]? {
        let message = try JSONSerialization.jsonObject(with: result ?? Data()) as? [String: Any]
        let response = message?["dpc_response"] as? [String: Any]
        check(response?.count == 4 && response?["correlation_id"] as? String == "unit-1", "antivirus reply envelope")
        let av = response?["antivirus"] as? [String: Any]
        check(av?.count == 1, "only the process list")
        return av?["processes"] as? [[String: String]]
    }
    let valid = #"{"process_contains":["crowdstrike","falcon"],"process_max":10}"#
    let matches = try found(antivirus(valid))
    check(matches == [["name": agent, "path": path, "status": "ON"]], "only disclose the verified sensor once")
    let gateway = #"{"process_contains":["falcon","Falcon"],"process_max":10}"#
    check(try found(antivirus(gateway)) == matches, "CloudConnexa's Falcon filters return only the signed sensor")
    check(try found(antivirus(valid, [])) == [], "no matching sensor")
    check(antivirus(valid, nil) == nil, "decline when processes cannot be listed")
    check(antivirus(valid, verify: { _ in false }) == nil, "decline an unverified sensor")
    let two = [sensor, DevicePosture.RunningProcess(pid: 12, name: agent, path: path)]
    check(try found(antivirus(#"{"process_contains":["falcon"],"process_max":1}"#, two, verify: { _ in true }))?.count == 1,
          "honor process_max")
    let mixed = DevicePosture.response(to: request(#""client_info":true,"antivirus":\#(valid)"#),
                                       at: now, in: zone, verify: { $0 == 7 }) { running }
    let mixedReply = (try JSONSerialization.jsonObject(with: mixed ?? Data()) as? [String: Any])?["dpc_response"] as? [String: Any]
    check(mixedReply?.count == 5 && mixedReply?["client_info"] != nil && mixedReply?["antivirus"] != nil, "antivirus with other checks")
    for terms in [#""a""#, #"".""#, #""Chrome""#, #""falcon","Safari""#, #""com.""#, #""falcon ""#] {
        let query = request(#""client_info":true,"antivirus":{"process_contains":[\#(terms)],"process_max":50}"#)
        let refused = DevicePosture.response(to: query, at: now, in: zone,
                                             processes: { fatalError("Unapproved process search") })
        check(refused == nil, "reject unrestricted terms before process lookup, with no partial reply")
    }
    for options in [#"{"process_contains":["falcon"],"process_max":0}"#, #"{"process_contains":["falcon"],"process_max":51}"#,
                    #"{"process_contains":["falcon"],"process_max":1.5}"#, #"{"process_contains":["falcon"],"process_max":"5"}"#,
                    #"{"process_contains":["falcon"],"process_max":true}"#, #"{"process_contains":[],"process_max":5}"#,
                    #"{"process_contains":[""],"process_max":5}"#, #"{"process_contains":"falcon","process_max":5}"#,
                    #"{"process_contains":[1],"process_max":5}"#, #"{"process_max":5}"#, #"{"process_contains":["falcon"]}"#,
                    #"{"process_contains":["falcon"],"process_max":5,"extra":1}"#, "true", "{}"] {
        check(antivirus(options) == nil, "decline malformed antivirus request " + options)
    }
    let live = DevicePosture.runningProcesses()
    check(live?.allSatisfy { $0.isSensorPath && $0.pid != getpid() } == true, "exclude unrelated processes from inventory")
    for invalid in [request(#""client_info":false"#), request(#""localtime":1"#),
                    request(#""client_info":"true""#), request(#""client_info":true,"unknown":true"#),
                    request(#""client_info":true,"unknown":{}"#), request(#""localtime":true,"timestamp":123"#),
                    Data(#"{"dpc_request":{"ver":"1.0","client_info":true}}"#.utf8),
                    Data(#"{"dpc_request":{"ver":"2.0","correlation_id":"x","client_info":true}}"#.utf8),
                    Data("invalid".utf8), Data(repeating: 32, count: 16_384) + request(#""client_info":true"#)] {
        check(DevicePosture.respond(invalid) == nil, "decline malformed or unsupported posture request")
    }
}
