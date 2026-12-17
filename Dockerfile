# ReHarmony — Lightweight Headless KVM Docker Image for HarmonyOS 7.0.0
#
# Targets:
#   runtime : Minimal emulator runtime + hdc + reharmony_egl.so (~420 MB)
#             Mounts read-only shared system image at /opt/reharmony/images
#   full    : Self-contained image with read-only HarmonyOS 7.0.0 phone_all_x86 system image
#             embedded in an immutable layer (shared via OverlayFS across containers)

FROM debian:bookworm-slim AS builder
ARG APT_MIRROR=deb.debian.org
RUN sed -i "s|deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources \
    && apt-get update && apt-get install -y --no-install-recommends \
      gcc libc6-dev libegl-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /build
COPY preload/reharmony_egl.c .
RUN gcc -shared -fPIC -O2 -Wall -Wextra reharmony_egl.c -o reharmony_egl.so -ldl

FROM debian:bookworm-slim AS runtime
ARG APT_MIRROR=deb.debian.org
LABEL org.opencontainers.image.title="ReHarmony Runtime" \
      org.opencontainers.image.description="Lightweight headless KVM runtime for HarmonyOS 7.0.0 Emulator"

# Minimal runtime shared libs for headless HarmonyOS Emulator, Mesa llvmpipe,
# NVIDIA EGL GLVND dispatch, QCOW2 CoW disk management, and TCP HDC bridging.
# Excludes Xvfb, X11 servers, JDK, Python, and DevEco SDK/hvigor.
RUN sed -i "s|deb.debian.org|${APT_MIRROR}|g" /etc/apt/sources.list.d/debian.sources \
    && apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      libatomic1 \
      libbz2-1.0 \
      libdbus-1-3 \
      libdrm2 \
      libegl1 \
      libegl-mesa0 \
      libfontconfig1 \
      libfreetype6 \
      libgbm1 \
      libgl1 \
      libgl1-mesa-dri \
      libgles2 \
      libglib2.0-0 \
      libpulse0 \
      libwayland-server0 \
      libx11-6 \
      libx11-xcb1 \
      libxcb1 \
      libxcb-icccm4 \
      libxcb-image0 \
      libxcb-keysyms1 \
      libxcb-randr0 \
      libxcb-render-util0 \
      libxcb-render0 \
      libxcb-shape0 \
      libxcb-xinerama0 \
      libxcomposite1 \
      libxcursor1 \
      libxdamage1 \
      libxext6 \
      libxfixes3 \
      libxi6 \
      libxkbcommon0 \
      libxrandr2 \
      libxrender1 \
      libxtst6 \
      procps \
      qemu-utils \
      socat \
    && rm -rf /var/lib/apt/lists/* /usr/share/doc/* /usr/share/man/*

# GLVND NVIDIA EGL vendor ICD (harmlessly ignored when NVIDIA driver isn't mounted)
RUN mkdir -p /usr/share/glvnd/egl_vendor.d /opt/reharmony/lib /opt/reharmony/bin /opt/reharmony/emulator /opt/reharmony/sdk /opt/reharmony/images /data/instances
COPY config/10_nvidia.json /usr/share/glvnd/egl_vendor.d/10_nvidia.json

# Stripped HarmonyOS Emulator runtime (~190 MB vs 8.0 GB full command-line-tools)
# Permissions & symlinks are set in staging to avoid OverlayFS copy-up layer bloat.
COPY _stage/emulator/ /opt/reharmony/emulator/

# Minimal HDC binary + libusb_shared.so (~6.5 MB)
COPY _stage/hdc/ /opt/reharmony/bin/
RUN ln -sf /opt/reharmony/bin/hdc /usr/local/bin/hdc

# Headless EGL + NVIDIA GPU preload shim
COPY --from=builder /build/reharmony_egl.so /opt/reharmony/lib/reharmony_egl.so

# Entrypoint & healthcheck
COPY scripts/reharmony-entrypoint.sh /usr/local/bin/reharmony-entrypoint.sh
COPY scripts/healthcheck.sh /usr/local/bin/reharmony-healthcheck.sh
RUN chmod 755 /usr/local/bin/reharmony-entrypoint.sh /usr/local/bin/reharmony-healthcheck.sh

ENV PATH="/opt/reharmony/bin:/opt/reharmony/emulator:${PATH}" \
    REHARMONY_ROOT="/opt/reharmony" \
    IMAGE_ROOT="/opt/reharmony/images" \
    INSTANCE_ROOT="/data/instances" \
    HDC_PORT="10000" \
    INTERNAL_HDC_PORT="10001" \
    NVIDIA_DRIVER_CAPABILITIES="graphics,utility,compute"

EXPOSE 10000
VOLUME ["/data/instances"]

HEALTHCHECK --interval=15s --timeout=20s --start-period=120s --retries=5 \
  CMD ["/usr/local/bin/reharmony-healthcheck.sh"]

ENTRYPOINT ["/usr/local/bin/reharmony-entrypoint.sh"]
CMD ["run"]

# Self-contained full image with HarmonyOS 7.0.0 system images in an immutable read-only layer
FROM runtime AS full
LABEL org.opencontainers.image.title="ReHarmony HarmonyOS 7.0.0" \
      org.opencontainers.image.description="Self-contained headless KVM HarmonyOS 7.0.0 (API 26) Docker image"
COPY _stage/images/ /opt/reharmony/images/
