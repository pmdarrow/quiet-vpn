import Foundation

let args = CommandLine.arguments
guard geteuid() == 0, args.count == 3, let uid = uid_t(args[1]), uid > 0,
      let requirement = Service.requirement(hash: args[2]) else { exit(EX_USAGE) }
private let delegate = HelperListener(user: uid) { try Tunnel(plan: $0) }
let listener = NSXPCListener(machServiceName: Service.name)
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = delegate
listener.resume()
dispatchMain()
