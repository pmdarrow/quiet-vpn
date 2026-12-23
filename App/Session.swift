import Foundation

final class Session {
    enum Event {
        case connecting, connected, login(Login), finished(TunnelIssue)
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
            // While offline, Core cycles through the same events on every attempt. Log the first attempt
            // in full and count the rest until something else happens.
            let cycle: Set<String> = ["RECONNECTING", "RESOLVE", "WAIT", "CONNECTING"]
            var retrying = false, attempts = 0
            let link = TunnelLink { [weak self] in self?.stop() }
            do {
                try link.prepare()
                let domains = try SplitDNS.parse(profile.domains.joined(separator: "\n"))
                core.run(config, shareDeviceInfo: true, connectIdentity: true,
                         posture: DevicePosture.respond, event: { [weak self, weak link] name, detail, fatal in
                    guard let self else { return }
                    if name == "LOG" { log.notice("OpenVPN: \(detail)"); return }
                    if retrying && name == "RECONNECTING" && !fatal { attempts += 1 }
                    else if !(retrying && cycle.contains(name) && !fatal) {
                        if attempts > 0 { log.notice("Gateway event: \(attempts) more reconnect attempts") }
                        retrying = name == "RECONNECTING"
                        attempts = 0
                        log.notice("Gateway event: \(name)\(fatal ? " (fatal)" : "")")
                    }
                    if name == "TUN_RELEASE" { link?.releaseTunnel(); return }
                    guard failure == nil else { return }
                    if let issue = TunnelIssue.rejection(detail) {
                        log.notice("Gateway rejected the client: \(detail)")
                        failure = issue; self.stop(); return
                    }
                    switch name {
                    case "INFO" where !detail.isEmpty:
                        guard let login = Login(message: detail, profile: config) else {
                            log.error("Gateway sent a sign-in link for an unexpected site: \(Login.site(message: detail))")
                            failure = .untrustedLogin
                            self.stop()
                            return
                        }
                        waiting = true
                        self.send(.login(login))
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
                        log.error("Tunnel setup failed: \(String(describing: error))")
                        failure = (error as? TunnelIssue) ?? .failed
                        self?.stop()
                        return -1
                    }
                })
            } catch {
                log.error("Helper or setup error: \(String(describing: error))")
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
