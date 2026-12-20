/* Pure host test: no interfaces opened and no packets sent. */
#include "../../tools/tetherctl/withdraw.c"
#include <assert.h>

int main(void)
{
    struct in6_addr prefix;
    assert(!withdrawal_prefix("fd1::/48", &prefix));
    assert(!withdrawal_prefix("fd1::/64", &prefix)); /* not fc00::/7 */
    assert(!withdrawal_prefix("fd12::7/64", &prefix));
    assert(!withdrawal_prefix("240e:abcd::/64", &prefix));
    assert(!withdrawal_prefix("fe80::/64", &prefix));
    assert(!withdrawal_prefix("fd12::/64junk", &prefix));
    assert(!withdrawal_prefix("fd12:::1/64", &prefix));
    assert(withdrawal_prefix("fd12:3456:789a:bcde::/64", &prefix));

    uint8_t want[48] = {
        134, 0, 0, 0, 64, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        3, 4, 64, 192, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0xfd, 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde
    };
    uint8_t got[48];
    make_withdrawal(got, &prefix, 0);
    assert(!memcmp(want, got, sizeof(got)));
    make_withdrawal(got, &prefix, 1);
    want[6] = 2; want[7] = 88;
    assert(!memcmp(want, got, sizeof(got)));
    assert(withdrawal_device("ap_br_wlan2") && withdrawal_device("ncm0"));
    assert(!withdrawal_device("lo") && !withdrawal_device("../rmnet") &&
           !withdrawal_device("") && !withdrawal_device("-i") &&
           !withdrawal_device("abcdefghijklmnop"));
    char *bad[] = {"withdraw", "-iface", "ncm0", "-prefix", "fd01::/64", "-advertise"};
    assert(withdraw(6, bad) == 2);
    return 0;
}
