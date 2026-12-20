#!/system/bin/sh
# Compatibility for an installed RA ownership journal. No advertiser daemon.
exec "${0%/*}/wgksu-policy" withdraw "$@"
