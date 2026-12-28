import AppKit
import CryptoKit
import LocalAuthentication
import WebKit

// QuietVPN's own passkey for your Google account, so Google's regular "is it you?" check takes one touch.
// The Secure Enclave made the key and only this Mac's can use it, after Touch ID or your Mac password.
// What's saved here is useless anywhere else.
struct Passkey: Codable, Equatable {
    static let site = "google.com"
    static let setupHost = "myaccount.google.com"
    private static let key = "googlePasskey"

    let id: Data, user: Data, key: Data

    static func saved(_ store: UserDefaults = .standard) -> Passkey? {
        store.data(forKey: key).flatMap { try? JSONDecoder().decode(Passkey.self, from: $0) }
    }
    func save(_ store: UserDefaults = .standard) { store.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static func delete(_ store: UserDefaults = .standard) { store.removeObject(forKey: key) }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64URL text: String) {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        self.init(base64Encoded: text)
    }
}

// Asks for Touch ID or your Mac password. A Touch ID unlock in the last few minutes counts too.
final class Presence {
    private var context: LAContext?
    private var cancelled = false

    static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    func confirm(_ reason: String) async throws -> LAContext? {
        // Nobody can answer a prompt behind the lock screen, so wait for you to unlock the Mac.
        while Self.screenLocked && !cancelled { try await Task.sleep(for: .milliseconds(500)) }
        guard !cancelled else { throw LAError(.appCancel) }
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = LATouchIDAuthenticationMaximumAllowableReuseDuration
        self.context = context
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
            throw LAError(.authenticationFailed)
        }
        return context
    }

    // Takes down a prompt that no longer matters.
    func cancel() {
        cancelled = true
        context?.invalidate()
    }
}

// Answers a page's passkey (WebAuthn) requests. The caller supplies the host from WebKit, never from the page.
struct PasskeyAuthenticator {
    enum Refusal: Error, CustomStringConvertible {
        case invalid, exists, missing
        var description: String {
            switch self {
            case .invalid: "the request wasn't one QuietVPN answers"
            case .exists: "this Mac's passkey is already on the account"
            case .missing: "the account doesn't list this Mac's passkey"
            }
        }
    }

    // Tests replace these, since nobody is there to touch the sensor.
    var access: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]
    var confirm: (String) async throws -> LAContext? = Presence().confirm

    // Make a new passkey while Google's settings page is adding one.
    func create(_ body: Any, host: String, existing: Passkey?) async throws -> (Passkey, [String: Any]) {
        guard host == Passkey.setupHost, let request = body as? [String: Any], request["op"] as? String == "create",
              request["site"] as? String == Passkey.site, let challenge = Self.data(request["challenge"]),
              let user = Self.data(request["user"]), user.count <= 64,
              let algorithms = request["algorithms"] as? [Int], algorithms.contains(-7),
              let listed = request["ids"] as? [String] else { throw Refusal.invalid }
        if let existing, listed.contains(existing.id.base64URL) { throw Refusal.exists }
        let context = try await confirm("add a passkey to your Google account")
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, access, nil)
        else { throw Refusal.invalid }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
        let id = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }

        // The public key as a CBOR map: {1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}
        let point = key.publicKey.rawRepresentation
        var info = Self.header(newKey: true)
        info.append(Data(count: 16)) // no authenticator model
        info.append(contentsOf: [0, UInt8(id.count)])
        info.append(id)
        info.append(contentsOf: [0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20])
        info.append(point.prefix(32))
        info.append(contentsOf: [0x22, 0x58, 0x20])
        info.append(point.suffix(32))
        // {"fmt": "none", "attStmt": {}, "authData": info}
        var attestation = Data([0xA3, 0x63]) + Data("fmt".utf8) + Data([0x64]) + Data("none".utf8)
        attestation += Data([0x67]) + Data("attStmt".utf8) + Data([0xA0, 0x68]) + Data("authData".utf8)
        attestation += Data([0x58, UInt8(info.count)]) + info

        return (Passkey(id: id, user: user, key: key.dataRepresentation), [
            "id": id.base64URL, "client": Self.client("webauthn.create", challenge, host).base64URL,
            "attestation": attestation.base64URL, "info": info.base64URL,
            "publicKey": key.publicKey.derRepresentation.base64URL,
        ])
    }

    // Sign Google's one-time challenge, to sign in or to try the passkey on the settings page.
    func sign(_ body: Any, host: String, with passkey: Passkey) async throws -> [String: Any] {
        guard host == Login.googleHost || host == Passkey.setupHost, let request = body as? [String: Any], request["op"] as? String == "get",
              request["site"] as? String == Passkey.site, let challenge = Self.data(request["challenge"]),
              let listed = request["ids"] as? [String] else { throw Refusal.invalid }
        guard listed.isEmpty || listed.contains(passkey.id.base64URL) else { throw Refusal.missing }
        let context = try await confirm(host == Passkey.setupHost ? "try your new passkey" : "sign in to Google for the VPN")
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: passkey.key, authenticationContext: context)
        let info = Self.header(newKey: false), client = Self.client("webauthn.get", challenge, host)
        let signature = try key.signature(for: info + Data(SHA256.hash(data: client)))
        return ["id": passkey.id.base64URL, "client": client.base64URL, "info": info.base64URL,
                "signature": signature.derRepresentation.base64URL, "user": passkey.user.base64URL]
    }

    // For the log. System errors here describe Touch ID or the key, never the account.
    static func reason(_ error: Error) -> String {
        (error as? Refusal)?.description ?? error.localizedDescription
    }

    private static func data(_ value: Any?) -> Data? {
        guard let data = (value as? String).flatMap(Data.init(base64URL:)), !data.isEmpty else { return nil }
        return data
    }

    private static func client(_ type: String, _ challenge: Data, _ host: String) -> Data {
        Data(#"{"type":"\#(type)","challenge":"\#(challenge.base64URL)","origin":"https://\#(host)","crossOrigin":false}"#.utf8)
    }

    // The site's hash, then flags: you were present (1) and verified (4), and a new key follows (0x40).
    // Both are true, since nothing gets here without `confirm`. The use counter stays at zero.
    private static func header(newKey: Bool) -> Data {
        Data(SHA256.hash(data: Data(Passkey.site.utf8))) + Data([newKey ? 0x45 : 0x05, 0, 0, 0, 0])
    }

    // Without a passkey of its own, QuietVPN can't answer Google's passkey page. Tell Google this browser
    // has none, so it asks for a password, code or phone prompt instead.
    static let unsupported = WKUserScript(
        source: "if (location.origin === 'https://\(Login.googleHost)') delete window.PublicKeyCredential;",
        injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    // WebKit offers passkeys only to approved browsers, so stand in for that part of the page's API.
    // The page gets no more than a website normally would: a signature for the site it's on, after you agree.
    static func script(host: String) -> WKUserScript {
        WKUserScript(source: """
        (() => {
          if (location.origin !== 'https://\(host)' || !window.PublicKeyCredential || !navigator.credentials) return;
          const native = window.webkit.messageHandlers.passkey;
          const encode = b => btoa(String.fromCharCode(...(b instanceof ArrayBuffer ? new Uint8Array(b)
            : new Uint8Array(b.buffer, b.byteOffset, b.byteLength)))).replace(/[+]/g, '-').replace(/[/]/g, '_').replace(/=+$/, '');
          const decode = s => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), c => c.charCodeAt(0)).buffer;
          const make = (type, values) => {
            const made = Object.create(type.prototype);
            for (const name in values) Object.defineProperty(made, name, { value: values[name], enumerable: true });
            return made;
          };
          const credential = (r, response, json, extensions) => make(PublicKeyCredential, {
            id: r.id, rawId: decode(r.id), type: 'public-key', authenticatorAttachment: 'platform', response,
            getClientExtensionResults: () => extensions,
            toJSON: () => ({ id: r.id, rawId: r.id, type: 'public-key', authenticatorAttachment: 'platform',
                             clientExtensionResults: extensions, response: json }) });
          // QuietVPN refuses with a short reason; pages expect these standard errors.
          const ask = (request, signal) => new Promise((done, failed) => {
            const stop = () => failed(signal.reason);
            if (signal?.aborted) return stop();
            signal?.addEventListener('abort', stop);
            native.postMessage(request).then(done, e => failed(new DOMException('The passkey was not used',
              String(e?.message ?? e).includes('exists') ? 'InvalidStateError' : 'NotAllowedError')));
          });
          const box = navigator.credentials, realCreate = box.create.bind(box), realGet = box.get.bind(box);
          const create = async options => {
            const k = options?.publicKey;
            if (!k) return realCreate(options);
            const r = await ask({ op: 'create', site: k.rp.id ?? location.hostname, challenge: encode(k.challenge), user: encode(k.user.id),
              algorithms: k.pubKeyCredParams.map(p => p.alg), ids: (k.excludeCredentials ?? []).map(c => encode(c.id)) }, options.signal);
            return credential(r, make(AuthenticatorAttestationResponse, {
              clientDataJSON: decode(r.client), attestationObject: decode(r.attestation), getTransports: () => ['internal'],
              getAuthenticatorData: () => decode(r.info), getPublicKey: () => decode(r.publicKey), getPublicKeyAlgorithm: () => -7 }),
              { clientDataJSON: r.client, attestationObject: r.attestation, authenticatorData: r.info, publicKey: r.publicKey,
                publicKeyAlgorithm: -7, transports: ['internal'] }, k.extensions?.credProps ? { credProps: { rk: true } } : {});
          };
          const get = async options => {
            const k = options?.publicKey;
            if (!k) return realGet(options);
            // A request to suggest passkeys in the email box. Nothing to show, so leave it waiting.
            if (options.mediation === 'conditional') return new Promise((_, failed) =>
              options.signal?.addEventListener('abort', () => failed(options.signal.reason)));
            const r = await ask({ op: 'get', site: k.rpId ?? location.hostname, challenge: encode(k.challenge),
              ids: (k.allowCredentials ?? []).map(c => encode(c.id)) }, options.signal);
            return credential(r, make(AuthenticatorAssertionResponse, { clientDataJSON: decode(r.client),
              authenticatorData: decode(r.info), signature: decode(r.signature), userHandle: decode(r.user) }),
              { clientDataJSON: r.client, authenticatorData: r.info, signature: r.signature, userHandle: r.user }, {});
          };
          Object.defineProperty(box, 'create', { value: create });
          Object.defineProperty(box, 'get', { value: get });
          PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = async () => true;
          // Google goes straight to the passkey, without a password first, only when this is available.
          PublicKeyCredential.isConditionalMediationAvailable = async () => true;
          if (PublicKeyCredential.getClientCapabilities) PublicKeyCredential.getClientCapabilities = async () => ({
            conditionalGet: true, conditionalCreate: false, hybridTransport: false,
            passkeyPlatformAuthenticator: true, userVerifyingPlatformAuthenticator: true });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }
}

extension WKScriptMessage {
    // The host of a secure page's main frame, as WebKit reports it.
    var secureHost: String? {
        let origin = frameInfo.securityOrigin
        guard frameInfo.isMainFrame, origin.protocol == "https", origin.port == 0 || origin.port == 443 else { return nil }
        return origin.host
    }
}

// WKUserContentController keeps its handlers strongly.
final class WeakReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: WKScriptMessageHandlerWithReply?
    init(_ target: WKScriptMessageHandlerWithReply) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let target else { replyHandler(nil, "refused"); return }
        target.userContentController(controller, didReceive: message, replyHandler: replyHandler)
    }
}
