#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string_view>
#include <sys/sysctl.h>
#include <openvpn/io/io.hpp>
#include <client/ovpncli.hpp>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOKitKeys.h>
#import <os/log.h>
#import "Core.h"

extern "C" void OPENSSL_thread_stop(void);

// Called by the receive hook in scripts/bootstrap.sh after Core validates UTF-8
// and rejects control characters. Keep the general Core logger disabled.
void quietvpn_log_gateway_message(const std::string &msg) noexcept {
    static const bool enabled = [] {
        const char *value = std::getenv("QUIETVPN_LOG_GATEWAY");
        return value && std::string_view(value) == "1";
    }();
    if (!enabled) return;
    if (msg == "AUTH_FAILED" || msg.rfind("AUTH_FAILED,", 0) == 0 ||
        msg.rfind("ACC,", 0) == 0 || msg.rfind("INFO_PRE,ACC:", 0) == 0 ||
        msg.rfind("INFO,ACC:", 0) == 0) {
        std::fprintf(stderr, "%s\n", msg.c_str());
    }
}

namespace {
namespace api = openvpn::ClientAPI;

// OpenSSL keeps data for each thread that uses a session's context, and cleans it up when the thread
// exits. The session is usually freed first, on the main thread, so clean up before leaving the thread.
struct ThreadCleanup {
    ~ThreadCleanup() { OPENSSL_thread_stop(); }
};

NSString *str(const std::string &s) {
    return [NSString stringWithUTF8String:s.c_str()] ?: @"";
}

// OpenVPN Connect for macOS release presented with connectIdentity.
// Only these non-secret software identifiers change.
constexpr char connectRelease[] = "3.9.1-6051";

// Read the current Mac's identity locally. No ID is persisted or read from Connect.
// Core includes config.peerInfo only for profiles requesting push-peer-info.
bool addDeviceInfo(api::Config &config, NSString *version, bool clientVersion) {
    NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (!version.length || !build.length) return false;
    char product[64] = {}, release[64] = {};
    size_t productLength = sizeof(product), releaseLength = sizeof(release);
    if (sysctlbyname("kern.osproductversion", product, &productLength, nullptr, 0) ||
        sysctlbyname("kern.osversion", release, &releaseLength, nullptr, 0) ||
        !product[0] || !release[0]) return false;

    io_service_t platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"));
    if (!platform) return false;
    id value = CFBridgingRelease(IORegistryEntryCreateCFProperty(platform, CFSTR(kIOPlatformUUIDKey), nullptr, 0));
    IOObjectRelease(platform);
    if (![value isKindOfClass:NSString.class]) return false;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:value];
    if (!uuid) return false;

    config.peerInfo.emplace_back("UV_UUID", uuid.UUIDString.UTF8String);
    config.peerInfo.emplace_back("UV_PLAT_REL", std::string(product) + "." + release);
    if (clientVersion)
        config.peerInfo.emplace_back("UV_ASCLI_VER", std::string(version.UTF8String) + "-" + build.UTF8String);
    return true;
}

// Only numeric network settings cross the bridge. Core owns the returned utun descriptor.
struct Plan {
    NSInteger mtu = 1500;
    NSMutableArray *addresses = [NSMutableArray array];
    NSMutableArray *routes = [NSMutableArray array];
    NSMutableArray *dns = [NSMutableArray array];
    bool unsupported = false;
};

class Client final : public api::OpenVPNClient {
public:
    QVEvent report;
    QVEstablish establish;
    QVPostureResponder posture = nil;
    std::atomic_bool cancelled{false};
    Plan plan;

    NSString *prepare(NSData *data, bool shareDeviceInfo, bool connectIdentity) {
        if (!data.length || data.length > 1024 * 1024 || memchr(data.bytes, 0, data.length)) return @"PROFILE_INVALID";
        api::Config config;
        config.content.assign(static_cast<const char *>(data.bytes), data.length);
        NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (connectIdentity) {
            // Match the macOS Connect handshake. Device fields below stay this Mac's own.
            config.guiVersion = std::string("OCmacOS_") + connectRelease;
            config.peerInfo.emplace_back("UV_ASCLI_VER", connectRelease);
        } else {
            config.guiVersion = std::string("QuietVPN ") + (version.UTF8String ?: "1.0");
        }
        if (shareDeviceInfo && !addDeviceInfo(config, version, !connectIdentity)) return @"DEVICE_INFO_UNAVAILABLE";
        config.ssoMethods = "webauth,openurl";
        if (posture) config.appCustomProtocols = "dpc1";
        config.info = true;
        config.tunPersist = true;
        config.autologinSessions = true;
        config.retryOnAuthFailed = false;
        const auto check = eval_config(config);
        if (check.error || !check.autologin || check.externalPki ||
            check.privateKeyPasswordRequired || check.remoteHost.empty()) return @"PROFILE_INVALID";
        return nil;
    }
    // connect_run starts once Core accepts cross-thread stop requests. Cover cancellation
    // during setup here without a periodic wakeup on an otherwise idle Mac.
    void connect_run() override {
        if (cancelled) stop();
        api::OpenVPNClient::connect_run();
    }
    void event(const api::Event &e) override {
        @autoreleasepool {
            // Never forward raw logs, certificates, server errors or session tokens to the UI.
            NSString *detail = @"";
            if (e.name == "INFO" && (e.info.rfind("WEB_AUTH:", 0) == 0 || e.info.rfind("OPEN_URL:", 0) == 0))
                detail = str(e.info);
            if (e.name == "AUTH_FAILED" || e.fatal) {
                NSString *message = str(e.info);
                // The gateway's reason can name the account, so macOS redacts it by default.
                static os_log_t gateway = os_log_create("me.pmdarrow.QuietVPN", "gateway");
                os_log(gateway, "%{public}s: %{private}@", e.name.c_str(), message);
                if ([message localizedCaseInsensitiveContainsString:@"OpenVPN Connect client installed on this device is not compatible"])
                    detail = @"clientVersionRejected";
                else if ([message localizedCaseInsensitiveContainsString:@"device posture"])
                    detail = @"postureRejected";
                else if ([message localizedCaseInsensitiveContainsString:@"unsupported client"])
                    detail = @"clientRejected";
            }
            report(str(e.name), detail, e.fatal);
        }
    }
    // Core's log can hold server messages and addresses, so pass on only lines that explain a reconnect.
    void log(const api::LogInfo &info) override {
        static const char *reasons[] = {"Server poll timeout", "Session invalidated:", "Transport Error:",
                                        "Client terminated,"};
        static os_log_t core = os_log_create("me.pmdarrow.QuietVPN", "core");
        const std::string &text = info.text;
        for (const char *reason : reasons) {
            if (text.rfind(reason, 0) != 0) continue;
            std::string line = text.substr(0, 160);
            while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
            os_log(core, "%{public}s", line.c_str());
            return;
        }
    }
    void acc_event(const api::AppCustomControlMessageEvent &e) override {
        // Core can deliver protocols announced by the server even if we didn't offer them.
        if (cancelled || e.protocol != "dpc1") return;
        if (!posture) {
            report(@"POSTURE_DISABLED", @"", NO);
            return;
        }
        @autoreleasepool {
            NSData *reply = posture([NSData dataWithBytes:e.payload.data() length:e.payload.size()]);
            if (!reply.length) {
                cancelled = true;
                report(@"POSTURE_UNSUPPORTED", @"", YES);
                stop();
                return;
            }
            if (!cancelled)
                send_app_control_channel_msg(e.protocol, std::string(static_cast<const char *>(reply.bytes), reply.length));
        }
    }
    bool pause_on_connection_timeout() override { return false; }
    void external_pki_cert_request(api::ExternalPKICertRequest &r) override { r.error = true; }
    void external_pki_sign_request(api::ExternalPKISignRequest &r) override { r.error = true; }

    bool tun_builder_new() override { plan = Plan{}; return true; }
    bool tun_builder_set_layer(int layer) override { return layer == 3; }
    bool tun_builder_set_session_name(const std::string &) override { return true; }
    bool tun_builder_set_mtu(int mtu) override { plan.mtu = mtu; return true; }
    bool tun_builder_set_remote_address(const std::string &, bool) override { return true; }
    bool tun_builder_add_address(const std::string &ip, int prefix, const std::string &,
                                 bool, bool) override {
        [plan.addresses addObject:[NSString stringWithFormat:@"%@/%d", str(ip), prefix]];
        return true;
    }
    bool tun_builder_add_route(const std::string &ip, int prefix, int, bool) override {
        [plan.routes addObject:[NSString stringWithFormat:@"%@/%d", str(ip), prefix]];
        return true;
    }
    bool tun_builder_set_allow_family(int, bool allow) override {
        plan.unsupported |= !allow;
        return true;
    }
    bool tun_builder_set_allow_local_dns(bool allow) override {
        plan.unsupported |= !allow;
        return true;
    }
    bool tun_builder_reroute_gw(bool v4, bool v6, unsigned int) override {
        plan.unsupported |= v4 || v6;
        return true;
    }
    bool tun_builder_exclude_route(const std::string &, int, int, bool) override {
        plan.unsupported = true;
        return true;
    }
    bool tun_builder_set_dns_options(const openvpn::DnsOptions &options) override {
        @autoreleasepool {
            // Core can continue after rejecting a DNS option. Publish only a complete set.
            plan.dns = [NSMutableArray array];
            NSMutableArray *servers = [NSMutableArray array];
            NSArray *domains = nil;
            for (const auto &[_, server] : options.servers) {
                using Server = openvpn::DnsServer;
                if (server.transport == Server::Transport::HTTPS || server.transport == Server::Transport::TLS ||
                    server.dnssec == Server::Security::Yes) return false;
                NSMutableArray *matches = [NSMutableArray array];
                for (const auto &d : server.domains) [matches addObject:str(d.domain)];
                if (domains && ![domains isEqual:matches]) return false;
                domains = matches;
                for (const auto &a : server.addresses) {
                    if (a.port && a.port != 53) return false;
                    [servers addObject:str(a.address)];
                }
            }
            plan.dns = servers;
            return true;
        }
    }
    int tun_builder_establish() override {
        @autoreleasepool {
            if (cancelled) return -1;
            if (plan.unsupported) {
                report(@"UNSUPPORTED_SETTINGS", @"", YES);
                return -1;
            }
            return establish(plan.addresses, plan.routes, plan.dns, plan.mtu);
        }
    }
    void tun_builder_teardown(bool) override {
        if (report) report(@"TUN_RELEASE", @"", NO);
    }
};
}

@implementation QVCore {
    std::unique_ptr<Client> _client;
}
- (instancetype)init {
    if ((self = [super init])) _client = std::make_unique<Client>();
    return self;
}
+ (BOOL)accepts:(NSData *)data {
    try { return Client().prepare(data, false, false) == nil; } catch (...) { return NO; }
}
- (void)run:(NSData *)data shareDeviceInfo:(BOOL)shareDeviceInfo connectIdentity:(BOOL)connectIdentity
    posture:(QVPostureResponder)posture
      event:(QVEvent)event establish:(QVEstablish)establish {
    ThreadCleanup cleanup;
    try {
        _client->posture = [posture copy];
        _client->report = [event copy];
        _client->establish = [establish copy];
        if (NSString *error = _client->prepare(data, shareDeviceInfo, connectIdentity)) { event(error, @"", YES); return; }
        if (_client->cancelled) return;
        const auto status = _client->connect();
        if (status.error && !_client->cancelled) event(@"CORE_ERROR", @"", YES);
    } catch (...) { event(@"CORE_ERROR", @"", YES); }
}
- (void)stop { _client->cancelled = true; _client->stop(); }
- (void)pause { _client->pause("system sleep"); }
- (void)resume { _client->resume(); }
- (void)reconnect { _client->reconnect(0); }
@end
