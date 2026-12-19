#include "UTun.h"
#include <fcntl.h>
#include <net/if.h>
#include <net/if_utun.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/socket.h>
#include <sys/sys_domain.h>
#include <unistd.h>

int QVOpenTunnel(char *name, size_t length) {
    if (length < IFNAMSIZ) return -1;
    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) return -1;
    struct ctl_info ctl = {0};
    strlcpy(ctl.ctl_name, UTUN_CONTROL_NAME, sizeof(ctl.ctl_name));
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || ioctl(fd, CTLIOCGINFO, &ctl) < 0) goto fail;
    struct sockaddr_ctl addr = {
        .sc_len = sizeof(addr), .sc_family = AF_SYSTEM, .ss_sysaddr = AF_SYS_CONTROL,
        .sc_id = ctl.ctl_id, .sc_unit = 0
    };
    socklen_t len = IFNAMSIZ;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
        getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &len) < 0) goto fail;
    name[IFNAMSIZ - 1] = '\0';
    return fd;
fail:
    close(fd);
    return -1;
}
