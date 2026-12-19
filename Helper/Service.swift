import Foundation

protocol TunnelLease: AnyObject {
    var handle: FileHandle { get }
}

extension Tunnel: TunnelLease {}

// One authenticated connection owns all network state. The queue also serializes
// invalidation with setup, including when the app quits in the middle of an XPC call.
private final class Session: NSObject, QuietVPNNetworking {
    private static let queue = DispatchQueue(label: Service.name)
    private static weak var owner: Session?
    private var closed = false
    private var tunnel: TunnelLease?
    private let open: (NetworkPlan) throws -> TunnelLease

    init(open: @escaping (NetworkPlan) throws -> TunnelLease) { self.open = open }

    func prepare(withReply reply: @escaping (Int) -> Void) {
        Self.queue.async { [self] in
            guard !closed, Self.owner == nil || Self.owner === self else {
                reply(TunnelIssue.busy.rawValue)
                return
            }
            Self.owner = self
            reply(0)
        }
    }

    func establish(_ request: Data, withReply reply: @escaping (FileHandle?, Int) -> Void) {
        Self.queue.async { [self] in
            guard !closed, Self.owner === self, tunnel == nil else {
                reply(nil, TunnelIssue.busy.rawValue)
                return
            }
            do {
                let plan = try NetworkPlan(data: request)
                let active = try open(plan)
                tunnel = active
                reply(active.handle, 0)
            } catch {
                reply(nil, ((error as? TunnelIssue) ?? .failed).rawValue)
            }
        }
    }

    func releaseTunnel(withReply reply: @escaping () -> Void) {
        Self.queue.async { [self] in
            tunnel = nil
            reply()
        }
    }

    func close() {
        Self.queue.async { [self] in
            closed = true
            tunnel = nil
            if Self.owner === self { Self.owner = nil }
        }
    }
}

final class HelperListener: NSObject, NSXPCListenerDelegate {
    private let user: uid_t
    private let open: (NetworkPlan) throws -> TunnelLease

    init(user: uid_t, open: @escaping (NetworkPlan) throws -> TunnelLease) {
        self.user = user
        self.open = open
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == user else { return false }
        let session = Session(open: open)
        connection.exportedInterface = NSXPCInterface(with: QuietVPNNetworking.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.close() }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        return true
    }
}
