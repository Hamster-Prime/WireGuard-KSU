/* Validate request encoding and rule readback without modifying any routes. */
#define POLICY_TEST
#include "../../tools/tetherctl/policy.c"
#include <assert.h>

int main(void) {
    (void)exchange;
    struct req q;
    char line[160];
    char *v[] = {"-4", "rule", "add", "pref", "0", "to", "192.168.43.0/24", "lookup", "1052"};
    assert(make_request(9, v, &q) == 0);
    assert(q.n.nlmsg_type == RTM_NEWRULE && q.rule.table == RT_TABLE_UNSPEC);
    assert(q.rule.dst_len == 24 && q.rule.family == AF_INET);
    struct rtattr *a = (void *)q.attrs;
    assert(a->rta_type == FRA_TABLE && a->rta_len == RTA_LENGTH(4));
    assert(word(RTA_DATA(a)) == 1052);
    assert(format_rule(line, sizeof(line), AF_INET, &q.n) > 0);
    assert(!strcmp(line, "0: from all to 192.168.43.0/24 lookup 1052"));
    uint32_t mark = 123;
    putattr(&q, FRA_FWMARK, &mark, sizeof(mark));
    assert(format_rule(line, sizeof(line), AF_INET, &q.n) > 0);
    assert(!strcmp(line, "0: foreign lookup 1052"));
    --q.n.nlmsg_len;
    assert(format_rule(line, sizeof(line), AF_INET, &q.n) < 0);
    v[8] = "255";
    assert(make_request(9, v, &q) < 0);
    v[8] = "4294967296";
    assert(make_request(9, v, &q) < 0);
    v[8] = "1052";
    v[6] = "192.168.43.1/24";
    assert(make_request(9, v, &q) < 0);
    v[0] = "-6"; v[6] = "240e:1234::/64"; v[2] = "del";
    assert(make_request(9, v, &q) == 0 && q.n.nlmsg_type == RTM_DELRULE);
    assert(format_rule(line, sizeof(line), AF_INET6, &q.n) > 0);
    assert(!strcmp(line, "0: from all to 240e:1234::/64 lookup 1052"));
    v[5] = "iif"; v[6] = "ncm0"; v[8] = "2000052";
    assert(make_request(9, v, &q) == 0);
    assert(format_rule(line, sizeof(line), AF_INET6, &q.n) > 0);
    assert(!strcmp(line, "0: from all iif ncm0 lookup 2000052"));
    v[2] = "add";
    assert(make_request(9, v, &q) < 0);
    puts("Native wide-table IPv4/IPv6 and legacy cleanup policy tests passed");
    return 0;
}
