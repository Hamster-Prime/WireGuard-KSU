# Optional status companion

The status notification app is not installed by module installation. It is
built into the module ZIP and installed only after a user runs
`wgksu notification enable`; the setting is off by default on fresh installs.
Upgrades from releases that used the legacy companion preserve its enabled
notification setting unless the user had explicitly disabled notifications.

## Building

`build-apk.sh` uses the Android SDK selected by `ANDROID_SDK_DIR`,
`ANDROID_SDK_ROOT`, or `ANDROID_HOME` (in that order), and chooses the newest
installed platform and build-tools. `ANDROID_JAR` and `ANDROID_BUILD_TOOLS` can
override those paths. CI installs API 35 and build-tools 35.0.0 before packaging.

The generated APK is intentionally not tracked. PR builds without signing
secrets use a temporary key and their APKs cannot update an already-installed
companion. Stable release upgrades require the same private signing key every
time. Configure repository Actions secrets:

* `APKSIGNER_KEYSTORE_BASE64`: base64 of the release JKS/PKCS12 keystore.
* `APKSIGNER_KEYSTORE_PASSWORD`: the keystore and key password.

The signing key alias must be `wgksu`. Keep a secure backup of the key; losing
it prevents in-place updates. The release workflow fails early if these secrets
are missing. Do not add the keystore, password, or generated APK to Git.

The package ID is `io.github.pengdingkang.wireguardksu.status`. Module upgrades clean up the legacy
`com.wireguard.ksu.status` companion (including its notification); Android does
not permit changing an installed app's package ID in place.
