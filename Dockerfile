# Reproducer build environment for the qemu-edu-escape PoC.
#
# Builds qemu-system-x86_64 from source with CONFIG_TEST_DEVICES=y (so
# `-device edu` exists), and installs everything the Makefile needs to boot
# an Ubuntu cloud guest. The PoC itself is mounted in at run time so you
# can iterate on poc.c from your host.
#
# Build:
#   docker build -t qemu-edu-escape .
#
# Run (KVM passthrough, host loopback for the reverse shell):
#   docker run -it --rm \
#     --device /dev/kvm \
#     --network host \
#     -v "$PWD":/work \
#     qemu-edu-escape
#
# Then inside the container:
#   cd /work
#   make run         (terminal A)
#   make exploit     (terminal B - run via `docker exec`)
#   nc -nvlp 4444    (terminal C - run on the host, listener for reverse shell)
#   make ssh         (terminal B - then `sudo ./pwn` inside the guest)

FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive

# Build deps for QEMU + tooling for the Makefile
RUN apt-get update && apt-get install -y --no-install-recommends \
        bison \
        build-essential \
        ca-certificates \
        curl \
        flex \
        gcc \
        gdb \
        genisoimage \
        git \
        libglib2.0-dev \
        libpixman-1-dev \
        libslirp-dev \
        ncat \
        ninja-build \
        openssh-client \
        pkg-config \
        python3 \
        python3-venv \
        wget \
    && rm -rf /var/lib/apt/lists/*

# Build QEMU from source with CONFIG_TEST_DEVICES=y (default for x86_64-softmmu).
ARG QEMU_VERSION=9.1.0
WORKDIR /build
RUN curl -L "https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz" -o qemu.tar.xz \
 && tar -xf qemu.tar.xz \
 && rm qemu.tar.xz \
 && mv "qemu-${QEMU_VERSION}" qemu

WORKDIR /build/qemu
RUN ./configure \
        --target-list=x86_64-softmmu \
        --enable-kvm \
        --enable-slirp \
        --disable-fdt \
        --disable-docs \
        --disable-werror \
        --prefix=/usr/local \
 && make -j"$(nproc)" \
 && make install \
 && cd / && rm -rf /build

# Sanity: confirm -device edu is in the resulting binary.
RUN qemu-system-x86_64 -device help 2>&1 | grep -q 'name "edu"' \
 || (echo "EDU not built into QEMU"; exit 1)

WORKDIR /work
CMD ["/bin/bash"]
