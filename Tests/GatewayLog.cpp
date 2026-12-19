#include <cstdio>
#include <string>

void quietvpn_log_gateway_message(const std::string &msg) noexcept;

int main() {
    for (const char *msg : {
        "AUTH_FAILED",
        "AUTH_FAILED,  Unsupported client, device posture",
        "INFO_PRE,ACC:2048 6:A test",
        "INFO,ACC:2048 6:A test",
        "ACC,unknown,4,A,ping",
        "ACC,test,4,AF,part",
        "ACC,test,4,6,dHdv"
    }) {
        std::puts(msg); // Expected stderr when tracing is enabled.
        quietvpn_log_gateway_message(msg);
    }
    for (const char *msg : {
        "INFO_PRE,WEB_AUTH::https://example.invalid/private",
        "INFO,OPEN_URL:https://example.invalid/ACC:",
        "INFO,AUTH_FAILED,unrelated",
        "PUSH_REPLY,auth-token,private",
        "AUTH_FAILED_OTHER",
        "AUTH_PENDING,timeout 60"
    }) {
        quietvpn_log_gateway_message(msg);
    }
}
