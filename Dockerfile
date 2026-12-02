FROM mirror.gcr.io/redroid/redroid@sha256:58e548d78c4854f032912757dc0782d7a86b9d602ffc10b2f09fb9e86731adf3 AS android

FROM debian:trixie-slim AS kernel
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash bc bison build-essential ca-certificates curl dwarves flex libelf-dev libssl-dev python3 xz-utils \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /build
RUN curl -fsSL --retry 3 https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.19.14.tar.xz -o linux.tar.xz \
    && echo 'cde8bf6739be4a0777fedbbba5330b8188c55680c45a922a4dfa289cbec6f185  linux.tar.xz' | sha256sum --check \
    && tar -xJf linux.tar.xz && rm linux.tar.xz
COPY build-kernel.sh ./
RUN bash build-kernel.sh

FROM debian:trixie-slim AS bridge
RUN apt-get update && apt-get install -y --no-install-recommends gcc musl-tools \
    && rm -rf /var/lib/apt/lists/*
COPY android-bridge.c /build/android-bridge.c
RUN musl-gcc -static -O2 -Wall -Wextra -Werror -o /android-bridge /build/android-bridge.c

FROM debian:trixie-slim AS filesystem
RUN apt-get update && apt-get install -y --no-install-recommends e2fsprogs qemu-utils && rm -rf /var/lib/apt/lists/*
COPY --from=android / /rootfs/
COPY --from=bridge /android-bridge /rootfs/system/bin/railway-android-bridge
COPY prepare-rootfs.sh /build/prepare-rootfs.sh
RUN bash /build/prepare-rootfs.sh \
    && qemu-img convert -q -f raw -O qcow2 /android.ext4 /android-base.qcow2

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends adb ca-certificates e2fsprogs python3-aiohttp python3-pil qemu-system-x86 qemu-utils util-linux \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=kernel /artifacts/linux-android /app/linux-android
COPY --from=filesystem /android-base.qcow2 /app/android-base.qcow2
COPY phone.py server.py resources.py catalog.json launch.sh LICENSE-upstream ./
COPY web ./web
ENV PYTHONUNBUFFERED=1 HOME=/tmp PORT=8080
EXPOSE 8080
CMD ["/bin/sh", "/app/launch.sh"]
