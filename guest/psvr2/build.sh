#!/bin/bash
# Native SteamVR plugin. SteamOS supplies libusb, udev, glibc and the C++ runtime.
set -euo pipefail
cache=$1
out=$2
[[ $(uname -m) == aarch64 ]] || { echo 'PS VR2 requires an ARM64 builder' >&2; exit 1; }
mkdir -p "$cache" "$out"
cc -std=c11 -O2 -Wall -Wextra "$(dirname "$0")/direct-display.c" -o "$out/direct-display" -lvulkan
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
fetch() {
    local url=$1 file=$cache/$2 hash=$3 dest=$4
    if [[ ! -f $file ]]; then curl -fLsS --retry 3 "$url" -o "$file"; fi
    echo "$hash  $file" | sha256sum -c -
    mkdir -p "$dest"
    tar xzf "$file" -C "$dest" --strip-components=1
}
rev=5654211edea30a2a5d45dd1db84a0af883d8a6e2
fetch "https://gitlab.freedesktop.org/monado/monado/-/archive/$rev/monado-$rev.tar.gz" monado.tar.gz \
    73b36167e33a85c96de825c72a47bff40c08b20bd3e7b5dda3be3a0ec2182de4 "$temp/monado"
patch -d "$temp/monado" -p1 -F0 < "$(dirname "$0")/monado-psvr2.patch"
cp "$(dirname "$0")"/sense_tracking.{c,h} "$temp/monado/src/xrt/drivers/psvr2/"
fetch https://codeload.github.com/ceres-solver/ceres-solver/tar.gz/refs/tags/2.2.0 ceres.tar.gz \
    12efacfadbfdc1bbfa203c236e96f4d3c210bed96994288b3ff0c8e7c6f350d4 "$temp/ceres"

# The Sense tracking code needs Ceres. Use EigenSparse and the built-in logger
# to avoid pulling in a second system's BLAS, SuiteSparse and logging libraries.
cmake -GNinja -S "$temp/ceres" -B "$temp/ceres-build" -DCMAKE_INSTALL_PREFIX="$temp/deps" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DBUILD_BENCHMARKS=OFF \
    -DMINIGLOG=ON -DGFLAGS=OFF -DUSE_CUDA=OFF -DSUITESPARSE=OFF \
    -DEIGENMETIS=OFF -DSCHUR_SPECIALIZATIONS=OFF -DLAPACK=OFF
cmake --build "$temp/ceres-build" -j4
cmake --install "$temp/ceres-build"

cd "$temp/monado"
flags=()
for name in $(grep -Eo 'XRT_BUILD_DRIVER_[A-Z0-9_]+' CMakeLists.txt | sort -u); do
    case "$name" in XRT_BUILD_DRIVER_PSVR2|XRT_BUILD_DRIVER_PSSENSE) continue ;; esac
    flags+=("-D$name=OFF")
done
cmake -GNinja -B "$temp/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$temp/deps" \
    -DBUILD_TESTING=OFF -DXRT_MODULE_COMPOSITOR=OFF -DXRT_MODULE_IPC=OFF \
    -DXRT_MODULE_OPENXR_STATE_TRACKER=OFF -DXRT_FEATURE_STEAMVR_PLUGIN=ON \
    -DXRT_BUILD_DRIVER_PSVR2=ON -DXRT_BUILD_DRIVER_PSSENSE=ON \
    -DXRT_MODULE_CONSTELLATION_TRACKING=ON -DXRT_HAVE_LIBUSB=ON \
    -DXRT_HAVE_LIBUDEV=ON -DXRT_HAVE_VULKAN=OFF "${flags[@]}"
cmake --build "$temp/build" --target driver_monado -j4
cd "$temp/build/steamvr-monado"
# Monado uses linux64 for all 64-bit Linux builds. Frame's loader uses linuxarm64.
mv bin/linux64 bin/linuxarm64
driver=bin/linuxarm64/driver_monado.so
strip --strip-unneeded "$driver"
readelf -h "$driver" | grep 'Machine:.*AArch64'
nm -D "$driver" | grep ' T HmdDriverFactory$'
python3 -c 'import ctypes,sys; ctypes.CDLL(sys.argv[1]).HmdDriverFactory' "$driver"
cp -a bin resources driver.vrdrivermanifest "$out/"
mkdir -p "$out/licenses"
cp "$temp/ceres/LICENSE" "$out/licenses/Ceres.txt"
cp /usr/share/doc/libeigen3-dev/copyright "$out/licenses/Eigen.txt"
cd "$temp/monado"
cp LICENSE "$out/licenses/Monado.txt"
cp -a LICENSES "$out/licenses/Monado"
cp src/external/openvr_includes/LICENSE "$out/licenses/OpenVR.txt"
cp src/external/cjson/cjson/LICENSE "$out/licenses/cJSON.txt"
cp src/external/nanopb/LICENSE.txt "$out/licenses/nanopb.txt"
cp src/external/hungarian/LICENSE "$out/licenses/Hungarian.txt"
cp src/external/bcdec/bcdec.h "$out/licenses/bcdec.h"
printf 'Monado %s\nCeres Solver 2.2.0\n' "$rev" > "$out/versions"
