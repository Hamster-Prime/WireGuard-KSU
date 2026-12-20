/* Withdraw one ULA prefix previously advertised by this module. */
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int withdrawal_prefix(const char *s, struct in6_addr *out)
{
    const char *slash = strchr(s, '/');
    char ip[INET6_ADDRSTRLEN];
    if (!slash || strcmp(slash, "/64") || (size_t)(slash - s) >= sizeof(ip))
        return 0;
    memcpy(ip, s, (size_t)(slash - s));
    ip[slash - s] = '\0';
    return inet_pton(AF_INET6, ip, out) == 1 &&
           (out->s6_addr[0] & 0xfe) == 0xfc &&
           !memcmp(out->s6_addr + 8, (unsigned char[8]){0}, 8);
}

static int withdrawal_device(const char *s)
{
    const char *chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_.-";
    size_t n = strlen(s);
    return n && n < IF_NAMESIZE && *s != '-' && strcmp(s, "lo") &&
           strspn(s, chars) == n;
}

/* RFC 4861: RA + Prefix Information Option; zero valid and preferred
 * lifetimes. Only retain router lifetime if Android advertises another GUA. */
static void make_withdrawal(uint8_t bytes[48], const struct in6_addr *prefix,
                            int keep_router)
{
    memset(bytes, 0, 48);
    bytes[0] = 134;
    bytes[4] = 64;
    if (keep_router) {
        bytes[6] = 2;
        bytes[7] = 88; /* 600 seconds, network byte order */
    }
    bytes[16] = 3;
    bytes[17] = 4;
    bytes[18] = 64;
    bytes[19] = 0xc0;
    memcpy(bytes + 32, prefix->s6_addr, 16);
}

static int send_withdrawal(const char *dev, const struct in6_addr *prefix,
                           int keep_router)
{
    struct sockaddr_in6 src = {.sin6_family = AF_INET6};
    struct sockaddr_in6 dst = {.sin6_family = AF_INET6,
        .sin6_addr = {.s6_addr = {0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}}};
    struct ifaddrs *list;
    unsigned idx = if_nametoindex(dev);
    if (!idx || getifaddrs(&list)) return -1;
    for (const struct ifaddrs *a = list; a; a = a->ifa_next) {
        if (!a->ifa_addr || a->ifa_addr->sa_family != AF_INET6 ||
            (a->ifa_flags & (IFF_UP | IFF_MULTICAST)) != (IFF_UP | IFF_MULTICAST) ||
            strcmp(a->ifa_name, dev)) continue;
        const struct sockaddr_in6 *addr = (const struct sockaddr_in6 *)a->ifa_addr;
        if (!IN6_IS_ADDR_LINKLOCAL(&addr->sin6_addr)) continue;
        src.sin6_addr = addr->sin6_addr;
        src.sin6_scope_id = idx;
        break;
    }
    freeifaddrs(list);
    if (!src.sin6_scope_id) { errno = EADDRNOTAVAIL; return -1; }
    dst.sin6_scope_id = idx;
    int fd = socket(AF_INET6, SOCK_RAW | SOCK_CLOEXEC, IPPROTO_ICMPV6);
    if (fd < 0) return -1;
    uint8_t packet[48];
    int hops = 255, loop = 0, rc = -1;
    make_withdrawal(packet, prefix, keep_router);
    /* Linux computes the IPv6 pseudo-header checksum on this socket. */
    if (setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, dev, strlen(dev)+1) == 0 &&
        bind(fd, (struct sockaddr *)&src, sizeof(src)) == 0 &&
        setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &idx, sizeof(idx)) == 0 &&
        setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, sizeof(hops)) == 0 &&
        setsockopt(fd, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &loop, sizeof(loop)) == 0 &&
        sendto(fd, packet, sizeof(packet), 0, (struct sockaddr *)&dst, sizeof(dst)) == sizeof(packet))
        rc = 0;
    int saved = errno;
    close(fd);
    errno = saved;
    return rc;
}

int withdraw(int argc, char **argv)
{
    struct in6_addr prefix;
    if ((argc != 6 && argc != 7) || strcmp(argv[1], "-iface") ||
        !withdrawal_device(argv[2]) || strcmp(argv[3], "-prefix") ||
        !withdrawal_prefix(argv[4], &prefix) || strcmp(argv[5], "-withdraw") ||
        (argc == 7 && strcmp(argv[6], "-keep-router"))) {
        fputs("usage: withdraw -iface DEV -prefix ULA/64 -withdraw [-keep-router]\n", stderr);
        return 2;
    }
    if (send_withdrawal(argv[2], &prefix, argc == 7) < 0) {
        perror("withdraw");
        return 1;
    }
    return 0;
}
