#include "GreedCShims.h"

#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <sys/sockio.h>
#include <net/if.h>

greed_if_functional_type_t greed_if_functional_type(const char *name) {
    if (name == NULL || strlen(name) >= IFNAMSIZ) {
        return GREED_IF_UNKNOWN;
    }

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        return GREED_IF_UNKNOWN;
    }

    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strlcpy(ifr.ifr_name, name, sizeof(ifr.ifr_name));

    greed_if_functional_type_t result = GREED_IF_UNKNOWN;
    if (ioctl(fd, SIOCGIFFUNCTIONALTYPE, &ifr) == 0) {
        switch (ifr.ifr_ifru.ifru_functional_type) {
        case IFRTYPE_FUNCTIONAL_LOOPBACK:
            result = GREED_IF_LOOPBACK;
            break;
        case IFRTYPE_FUNCTIONAL_WIRED:
            result = GREED_IF_WIRED;
            break;
        case IFRTYPE_FUNCTIONAL_WIFI_INFRA:
            result = GREED_IF_WIFI;
            break;
        case IFRTYPE_FUNCTIONAL_WIFI_AWDL:
            result = GREED_IF_AWDL;
            break;
        case IFRTYPE_FUNCTIONAL_CELLULAR:
            result = GREED_IF_CELLULAR;
            break;
        case IFRTYPE_FUNCTIONAL_UNKNOWN:
            result = GREED_IF_UNKNOWN;
            break;
        default:
            result = GREED_IF_OTHER;
            break;
        }
    }

    close(fd);
    return result;
}
