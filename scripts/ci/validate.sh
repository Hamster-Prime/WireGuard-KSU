#!/bin/sh

set -eu

scripts="
customize.sh
boot-completed.sh
uninstall.sh
wgksu
translations/en/strings.sh
translations/ru/strings.sh
translations/zh/strings.sh
tests/test_endpoint_route_locks.sh
tests/test_start_endpoints.sh
tests/test_boot_start.sh
tests/test_command_mount.sh
tests/test_localized_description.sh
tests/test_ipv6_routing.sh
tests/test_autotunnel.sh
tests/test_dns_redirect.sh
tests/test_tether_ra.sh
tests/test_tether_wide_table.sh
tests/test_tether_legacy_cleanup.sh
tests/test_tether_auto_prefix.sh
tests/test_tether_handoff.sh
scripts/tether6-check.sh
tests/test_dns_resolution.sh
tests/test_underlay_poll.sh
tests/test_uninstall_cleanup.sh
tests/test_notification.sh
tests/helpers/busybox
tests/helpers/mock-settings
tests/helpers/mock-nft
tests/helpers/busybox-no-flock
tests/helpers/delayed-wgksu-holder
tests/helpers/wgksu-fail-once
scripts/ci/validate.sh
scripts/ci/build-wg.sh
scripts/ci/package-module.sh
tools/tetherctl/ra-wrapper.sh
scripts/ci/verify-package.sh
scripts/ci/publish-update.sh
"

for script in $scripts; do
  sh -n "$script"
  if [ "$script" = "customize.sh" ] || [ "$script" = "wgksu" ]; then
    shellcheck -x "$script"
  else
    shellcheck "$script"
  fi
done

sh tests/test_endpoint_route_locks.sh
sh tests/test_start_endpoints.sh
sh tests/test_boot_start.sh
sh tests/test_command_mount.sh
sh tests/test_localized_description.sh
sh tests/test_ipv6_routing.sh
sh tests/test_autotunnel.sh
sh tests/test_dns_redirect.sh
sh tests/test_tether_ra.sh
sh tests/test_tether_wide_table.sh
sh tests/test_tether_legacy_cleanup.sh
sh tests/test_tether_auto_prefix.sh
sh tests/test_tether_handoff.sh
sh tests/test_dns_resolution.sh
sh tests/test_underlay_poll.sh
sh tests/test_uninstall_cleanup.sh
mkdir -p dist
cc -std=c11 -Wall -Wextra -Werror tests/helpers/test-ra-withdraw.c -o dist/test-ra-withdraw
dist/test-ra-withdraw
cc -std=c11 -Wall -Wextra -Werror tools/tetherctl/policy.c tools/tetherctl/withdraw.c -o dist/tetherctl-host
cc -std=c11 -Wall -Wextra -Werror tests/helpers/test-tether-policy.c -o dist/test-tether-policy
dist/test-tether-policy
sh tests/test_notification.sh
python3 tests/test_notification_builder.py
python3 tests/test_release_update.py
