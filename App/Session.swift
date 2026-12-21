import Foundation

final class Session {
    enum Event {
        case connecting, connected, login(URL), finished(TunnelIssue)
    }
    private let core = QVCore()
    private let worker = DispatchQueue(label: "QuietVPN.core", qos: .userInitiated)
    private let notify: (Session, Event) -> Void

    init(notify: @escaping (Session, Event) -> Void) { self.notify = notify }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [self] in notify(self, event) }
    }

    func start(_ profile: Profile, config: Data) {
        worker.async { [self] in
            var failure: TunnelIssue?
            var waiting = false
            // Core repeats some events, such as RECONNECTING every few seconds offline. Log each run once.
            var last = "", repeats = 0
            let link = TunnelLink { [weak self] in self?.stop() }
            do {
                try link.prepare()
                let domains = try SplitDNS.parse(profile.domains.joined(separator: "\n"))
                core.run(config, shareDeviceInfo: true, connectIdentity: true,
                         posture: DevicePosture.respond, event: { [weak self, weak link] name, detail, fatal in
                    guard let self else { return }
                    if name == last && !fatal { repeats += 1 } else {
                        if repeats > 0 { log.notice("Gateway event: \(last, privacy: .public) repeated \(repeats) more times") }
                        log.notice("Gateway event: \(name, privacy: .public)\(fatal ? " (fatal)" : "", privacy: .public)")
                        last = name
                        repeats = 0
                    }
                    if name == "TUN_RELEASE" { link?.releaseTunnel(); return }
                    guard failure == nil else { return }
                    if let issue = TunnelIssue.rejection(detail) {
                        log.notice("Gateway rejected the client: \(detail, privacy: .public)")
                        failure = issue; self.stop(); return
                    }
                    switch name {
                    case "INFO" where !detail.isEmpty:
                        guard let url = Login.url(from: detail) else {
                            failure = .failed
                            self.stop()
                            return
                        }
                        waiting = true
                        self.send(.login(url))
                    case "CONNECTED":
                        waiting = false
                        self.send(.connected)
                    case "RECONNECTING", "PAUSE":
                        if waiting { failure = .login; self.stop() }
                        else { self.send(.connecting) }
                    case "SESSION_EXPIRED", "NEED_CREDS", "AUTH_FAILED":
                        failure = .login
                    case "PROFILE_INVALID":
                        failure = .profile
                    case "POSTURE_UNSUPPORTED":
                        failure = .posture
                    case "DEVICE_INFO_UNAVAILABLE":
                        failure = .deviceInfo
                    case "CONNECTION_TIMEOUT", "INACTIVE_TIMEOUT", "TRANSPORT_ERROR":
                        if fatal { failure = waiting ? .login : .network }
                    default:
                        if fatal { failure = waiting ? .login : .failed }
                    }
                    if failure != nil { self.stop() }
                }, establish: { [weak self, weak link] addresses, routes, dns, mtu in
                    guard let link, failure == nil else { return -1 }
                    let plan = NetworkRequest(addresses: addresses, routes: routes, resolvers: dns,
                                              mtu: mtu, domains: domains)
                    do { return try link.establish(plan) }
                    catch {
                        log.error("Tunnel setup failed: \(String(describing: error), privacy: .public)")
                        failure = (error as? TunnelIssue) ?? .failed
                        self?.stop()
                        return -1
                    }
                })
            } catch {
                log.error("Helper or setup error: \(String(describing: error), privacy: .public)")
                failure = (error as? TunnelIssue) ?? .helper
            }
            link.close()
            send(.finished(failure ?? (waiting ? .login : .network)))
        }
    }

    func stop() { core.stop() }
    func reconnect() { core.reconnect() }
    func sleep() { core.pause() }
    func wake() { core.resume() }
}
