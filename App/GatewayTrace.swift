import Foundation

// The helper pins the installed app's signature. Allow a diagnostic build to
// observe one handshake without reinstalling it or touching the network setup.
func traceGateway(_ args: ArraySlice<String>) -> Int32 {
    let flags = args.prefix { $0.hasPrefix("--") }
    let paths = args.dropFirst(flags.count)
    guard paths.count <= 1, Set(flags).count == flags.count,
          Set(flags).isSubset(of: ["--summary"]) else {
        print("Usage: QuietVPN --trace-gateway [--summary] [profile.ovpn]")
        return 2
    }
    let data: Data
    do {
        if let path = paths.first {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } else if let profile = Profile.read() {
            data = try profile.load()
        } else {
            print("No OpenVPN Connect profile chosen. Pass the path to a trusted .ovpn file.")
            return 1
        }
    } catch {
        print("Could not read the VPN profile.")
        return 1
    }
    let summary = flags.contains("--summary")
    setenv("QUIETVPN_LOG_GATEWAY", summary ? "0" : "1", 1)
    let core = QVCore()
    var result: String?
    var status: Int32 = 1
    var posture = "No complete device posture request reached QuietVPN."
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { core.stop() }
    // Traces send the same device information and posture answers as the menu app.
    let responder: QVPostureResponder = { request in
        guard let reply = DevicePosture.respond(request) else {
            posture = "QuietVPN declined a malformed or unsupported device posture request."
            return nil
        }
        posture = "QuietVPN prepared a device posture reply."
        if !summary { print("Prepared device posture response", String(decoding: reply, as: UTF8.self)) }
        return reply
    }
    core.run(data, shareDeviceInfo: true, connectIdentity: true, posture: responder, event: { name, detail, fatal in
        guard result == nil else { return }
        if name == "INFO" && !detail.isEmpty {
            result = "Gateway requested browser sign-in. Stopped before opening a browser."
            status = 0
            core.stop()
        } else if fatal || name == "RECONNECTING" || name == "AUTH_FAILED" {
            if let issue = TunnelIssue.rejection(detail) {
                result = "\(issue.description) (\(name))."
            } else {
                result = "Trace stopped (\(name))."
            }
            if name == "AUTH_FAILED" { status = 0 }
            core.stop()
        }
    }, establish: { _, _, _, _ in
        if result == nil {
            result = "Gateway allowed tunnel setup. No interface was created."
            status = 0
        }
        return -1
    })
    if summary { print(posture) }
    print(result ?? "Trace timed out or the connection ended before tunnel setup.")
    return status
}
