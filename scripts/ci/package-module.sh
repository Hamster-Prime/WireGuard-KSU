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
companion_apk="companion/wgksu-status.apk"
companion_tmp=""
companion_backup=""
had_companion_apk=0
generated_apk=0

cleanup() {
  rm -f "$package_tmp"
  [ -z "$companion_tmp" ] || rm -f "$companion_tmp"
  if [ "$generated_apk" = 1 ]; then
    if [ "$had_companion_apk" = 1 ] && [ -f "$companion_backup" ]; then
      cp "$companion_backup" "$companion_apk"
    else
      rm -f "$companion_apk"
    fi
  fi
  [ -z "$companion_backup" ] || rm -f "$companion_backup"
}
trap cleanup 0 1 2 15

# The companion is optional and is built only for the distributable package;
# no prebuilt APK or signing key is kept in the source tree.  CI provides an
# Android SDK (or callers may set ANDROID_SDK_DIR/ANDROID_JAR explicitly).
generated_apk=1
if [ -f "$companion_apk" ]; then
  had_companion_apk=1
  companion_backup=$(mktemp "${TMPDIR:-/tmp}/wgksu-status-backup.XXXXXX")
  cp "$companion_apk" "$companion_backup"
fi
companion_tmp=$(mktemp "${TMPDIR:-/tmp}/wgksu-status.XXXXXX")
rm -f "$companion_tmp"
companion/build-apk.sh "$companion_tmp"
cp "$companion_tmp" "$companion_apk"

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
  service.sh boot-completed.sh customize.sh uninstall.sh \
  wgksu wg wgksu-ra wgksu-policy scripts/tether6-check.sh TETHER6_CN.md third-party-notices.txt wg0.conf.example \
  module.prop

mv -f "$package_tmp" "$package_path"
if [ "$generated_apk" = 1 ]; then
  if [ "$had_companion_apk" = 1 ]; then
    cp "$companion_backup" "$companion_apk"
  else
    rm -f "$companion_apk"
  fi
  rm -f "$companion_tmp"
  [ -z "$companion_backup" ] || rm -f "$companion_backup"
  companion_tmp=""
  companion_backup=""
  generated_apk=0
fi
trap - 0 1 2 15
