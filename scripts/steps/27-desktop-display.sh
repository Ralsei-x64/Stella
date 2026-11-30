#!/bin/bash
# Build the nested compositor plugin against the KWin and Qt that will load it.
set -euo pipefail
. /src/scripts/config.env
. /src/scripts/steps/lib.sh

out=${1:?expected destination plugin path}
cache=/work/cache/rootfs/$STEAMOS_BUILDID
[[ $(cat "$cache/rootfs.img.verified" 2>/dev/null) == "$STEAMOS_ROOTFS_SHA256" ]] || {
    echo "[desktop] run scripts/build-image.sh rootfs to prepare the pinned SteamOS SDK" >&2
    exit 1
}
temp=$(mktemp -d)
root=$temp/root
loop=
cleanup() {
    if mountpoint -q "$root"; then umount -R "$root" || return; fi
    if [[ -n $loop ]]; then losetup -d "$loop"; fi
    rm -rf "$temp"
}
trap cleanup EXIT
mkdir -p "$root" "$temp/build"
loop=$(newloop -r "$cache/rootfs.img")
mount -t btrfs -o ro "$loop" "$root"
mount --bind "$temp/build" "$root/tmp"
mount --bind /dev "$root/dev"
mount -t proc proc "$root/proc"
cp -R /src/guest/desktop-display "$temp/build/src"
chroot "$root" /usr/bin/env HOME=/tmp TMPDIR=/tmp cmake -S /tmp/src -B /tmp/out -GNinja -DCMAKE_BUILD_TYPE=Release
chroot "$root" cmake --build /tmp/out
install -Dm0755 "$temp/build/out/stella_desktop.so" "$out"
