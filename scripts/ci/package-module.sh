#!/bin/sh

set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 OUTPUT.zip" >&2
  exit 2
fi

package_path=$1
case "$package_path" in
  *.zip) ;;
  *)
    echo "Package path must end in .zip: $package_path" >&2
    exit 2
    ;;
esac

mkdir -p "$(dirname "$package_path")"
package_tmp="${package_path%.zip}.tmp.$$.zip"

cleanup() {
  rm -f "$package_tmp"
}
trap cleanup 0 1 2 15

# Two private CLI entrypoints share a single static musl runtime. No
# platform linker, Android SDK, compression loader or network needed.
"${ZIG:-zig}" cc -target aarch64-linux-musl -std=c11 -Oz -static -s \
  -Wall -Wextra -Werror -Wl,-z,max-page-size=65536 -Wl,--build-id=none \
  tools/tetherctl/policy.c tools/tetherctl/withdraw.c -o wgksu-policy
cp tools/tetherctl/ra-wrapper.sh wgksu-ra
chmod 755 wgksu-ra
cp tools/tetherctl/MUSL-COPYRIGHT third-party-notices.txt

zip -qr "$package_tmp" \
  META-INF webroot translations companion/wgksu-status.apk \
  boot-completed.sh customize.sh uninstall.sh \
  wgksu wg wgksu-ra wgksu-policy scripts/tether6-check.sh TETHER6_CN.md third-party-notices.txt wg0.conf.example \
  module.prop

mv -f "$package_tmp" "$package_path"
trap - 0 1 2 15
