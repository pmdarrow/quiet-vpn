import Foundation
import SystemConfiguration

// Network changes are scoped to two handles. Closing the last utun descriptor removes
// its interface routes, and closing the dynamic-store session removes its temporary DNS key.
final class Tunnel {
    let handle: FileHandle
    private let store: SCDynamicStore

    init(plan: NetworkPlan) throws {
        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        let fd = QVOpenTunnel(&name, name.count)
        guard fd >= 0 else { throw TunnelIssue.setup }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let device = String(cString: name)
        guard device.hasPrefix("utun"), device.count > 4,
              device.dropFirst(4).allSatisfy({ $0.isASCII && $0.isNumber }) else { throw TunnelIssue.setup }
        for command in Self.commands(plan, device: device) {
            try Self.run(command)
        }
        // Verify resolver routing before publishing any match domains. A pre-existing
        // host route on another interface must never silently capture a VPN lookup.
        for server in plan.resolvers {
            let output = try Self.run(["/sbin/route", "-n", "get", server.contains(":") ? "-inet6" : "-inet", server])
            guard output.split(separator: "\n").contains(where: {
                $0.split(whereSeparator: \.isWhitespace) == ["interface:", Substring(device)]
            }) else { throw TunnelIssue.setup }
        }
        let key = "State:/Network/Service/\(Service.name).\(device)/DNS"
        guard let session = SCDynamicStoreCreate(nil, Service.name as CFString, nil, nil),
              SCDynamicStoreAddTemporaryValue(session, key as CFString, plan.dnsSettings as CFDictionary)
        else { throw TunnelIssue.dns }
        store = session
        handle = socket
    }

    // Both families use point-to-point addresses and explicit interface routes.
    static func commands(_ plan: NetworkPlan, device: String) -> [[String]] {
        var result = [["/sbin/ifconfig", device, "mtu", String(plan.mtu), "up"]]
        for host in plan.addresses {
            let address = host.ipv6
                ? ["inet6", host.address + "/128", "alias"]
                : ["inet", host.address, host.address, "netmask", "255.255.255.255"]
            result.append(["/sbin/ifconfig", device] + address)
        }
        for route in plan.routes {
            let host = route.bits == route.prefix
            var args = ["/sbin/route", "-n", "add", host ? "-host" : "-net"]
            if route.ipv6 { args.append("-inet6") }
            args.append(route.address)
            if !host && route.ipv6 {
                args += ["-prefixlen", String(route.prefix)]
            } else if !host {
                let mask = UInt32.max << (32 - route.prefix)
                let octets = [24, 16, 8, 0].map { String((mask >> $0) & 255) }
                args += ["-netmask", octets.joined(separator: ".")]
            }
            result.append(args + ["-interface", device])
        }
        return result
    }

    @discardableResult private static func run(_ command: [String]) throws -> String {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: command[0])
        child.arguments = Array(command.dropFirst())
        child.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let output = Pipe()
        child.standardOutput = output
        child.standardError = output
        child.standardInput = FileHandle.nullDevice
        do { try child.run() } catch { throw TunnelIssue.setup }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        child.waitUntilExit()
        guard child.terminationReason == .exit, child.terminationStatus == 0,
              !text.contains("File exists"), !text.contains("not in table") else { throw TunnelIssue.setup }
        return text
    }
}
