import Foundation

// Run the production XPC listener and session code, substituting only the network changes.
private final class MockTunnel: TunnelLease {
    let peer: FileHandle
    let handle: FileHandle
    let released: DispatchSemaphore

    init(released: DispatchSemaphore) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { throw TunnelIssue.setup }
        peer = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        handle = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        self.released = released
    }

    deinit { released.signal() }
}

final class MockHelper {
    private let listener = NSXPCListener.anonymous()
    private var delegate: HelperListener?
    private weak var tunnel: MockTunnel?
    let released = DispatchSemaphore(value: 0)

    func connect(hash: String, user: uid_t = geteuid()) -> TunnelLink {
        let requirement = Service.requirement(hash: hash)!.replacingOccurrences(
            of: Service.app, with: "me.pmdarrow.QuietVPN.Tests")
        listener.setConnectionCodeSigningRequirement(requirement)
        delegate = HelperListener(user: user) { [weak self] _ in
            guard let self else { throw TunnelIssue.setup }
            let active = try MockTunnel(released: self.released)
            self.tunnel = active
            return active
        }
        listener.delegate = delegate
        listener.resume()
        return client()
    }

    func client() -> TunnelLink {
        TunnelLink(connection: NSXPCConnection(listenerEndpoint: listener.endpoint), onLoss: {})
    }

    func roundTrip(_ fd: Int32) -> Bool {
        guard let peer = tunnel?.peer else { return false }
        let bytes: [UInt8] = [0, 0, 0, UInt8(AF_INET), 0x45, 0x00]
        var buffer = [UInt8](repeating: 0, count: bytes.count)
        return send(fd, bytes, bytes.count, 0) == bytes.count &&
               recv(peer.fileDescriptor, &buffer, buffer.count, MSG_DONTWAIT) == bytes.count &&
               buffer == bytes
    }
}
