import Foundation

// Synchronous from Core's worker only. No packet data or authentication material uses XPC.
final class TunnelLink {
    private let connection: NSXPCConnection
    private var active = false
    private let lock = NSLock()
    private var onLoss: (() -> Void)?

    init(connection: NSXPCConnection = NSXPCConnection(machServiceName: Service.name, options: .privileged),
         onLoss: @escaping () -> Void) {
        self.connection = connection
        self.onLoss = onLoss
        connection.remoteObjectInterface = NSXPCInterface(with: QuietVPNNetworking.self)
        connection.interruptionHandler = { [weak self] in self?.lostConnection() }
        connection.invalidationHandler = { [weak self] in self?.lostConnection() }
        connection.resume()
    }

    private func lostConnection() {
        lock.lock()
        let callback = onLoss
        onLoss = nil
        lock.unlock()
        callback?()
    }

    private final class Response {
        let ready = DispatchSemaphore(value: 0)
        var code = TunnelIssue.helper.rawValue
        var file: FileHandle?
        func finish(_ result: Int, file: FileHandle? = nil) {
            self.file = file
            code = result
            ready.signal()
        }
    }

    private func call(_ send: (QuietVPNNetworking, Response) -> Void) throws -> FileHandle? {
        let result = Response()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
            result.finish(TunnelIssue.helper.rawValue)
        }
        guard let service = proxy as? QuietVPNNetworking else { throw TunnelIssue.helper }
        send(service, result)
        guard result.ready.wait(timeout: .now() + 15) == .success else { throw TunnelIssue.helper }
        guard result.code == 0 else { throw TunnelIssue(rawValue: result.code) ?? .failed }
        return result.file
    }

    func prepare() throws {
        _ = try call { service, response in service.prepare { response.finish($0) } }
    }

    func establish(_ request: NetworkRequest) throws -> Int32 {
        // Core can retain the old descriptor during a reconnect. A changed plan needs a
        // fresh engine so the old descriptor is closed before adding overlapping routes.
        guard !active else { throw TunnelIssue.network }
        let data = try JSONEncoder().encode(request)
        _ = try NetworkPlan(data: data)
        let file = try call { service, response in
            service.establish(data) { handle, code in response.finish(code, file: handle) }
        }
        guard let file else { throw TunnelIssue.setup }
        defer { try? file.close() }
        let fd = fcntl(file.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw TunnelIssue.setup }
        active = true
        return fd
    }

    func releaseTunnel() {
        guard active else { return }
        active = false
        do {
            _ = try call { service, response in service.releaseTunnel { response.finish(0) } }
        } catch { lostConnection() }
    }

    func close() {
        lock.lock()
        onLoss = nil
        lock.unlock()
        connection.invalidate()
    }
}
