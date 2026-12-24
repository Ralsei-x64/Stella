#!/bin/bash
# Build the nested compositor plugin against the KWin and Qt that will load it.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${STEAMAC_WORK:-$REPO/work}
. "$REPO/scripts/config.env"
. "$REPO/scripts/steps/lib.sh"

out=${1:?expected destination plugin path}
cache=$WORK/cache/rootfs/$STEAMOS_BUILDID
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
# Keep the signed OS as the single source of the sandbox, backend and signing key.
for f in usr/bin/flatpak usr/bin/bwrap usr/lib/qt6/plugins/discover/flatpak-backend.so \
         etc/flatpak/remotes.d/flathub.flatpakrepo usr/share/wayland-sessions/plasma.desktop; do
    [[ -s $root/$f ]] || { echo "[desktop] missing SteamOS component $f" >&2; exit 1; }
done
mount --bind "$temp/build" "$root/tmp"
mount --bind /dev "$root/dev"
mount -t proc proc "$root/proc"
cp -R "$REPO/guest/desktop-display" "$temp/build/src"
chroot "$root" /usr/bin/env HOME=/tmp TMPDIR=/tmp cmake -S /tmp/src -B /tmp/out -GNinja -DCMAKE_BUILD_TYPE=Release
chroot "$root" cmake --build /tmp/out
install -Dm0755 "$temp/build/out/stella_desktop.so" "$out"
