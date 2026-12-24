# Build separately from the general image builder. Docker caches the expensive
# tracking library and exports just the driver tree for the read-only /usr layer.
ARG BUILDER_BASE
FROM $BUILDER_BASE AS build
ARG DEBIAN_SNAPSHOT
RUN set -eu; \
    rm -f /etc/apt/sources.list.d/debian.sources; \
    printf 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/%s trixie main\n' "$DEBIAN_SNAPSHOT" > /etc/apt/sources.list; \
    apt-get -o Acquire::Retries=5 update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl build-essential cmake ninja-build patch pkgconf glslang-tools \
        python3 python3-jinja2 python3-jsonschema libeigen3-dev libusb-1.0-0-dev libudev-dev libvulkan-dev
COPY build.sh direct-display.c monado-psvr2.patch sense_tracking.c sense_tracking.h /
RUN bash /build.sh /sources /export

FROM scratch
COPY --from=build /export/ /
