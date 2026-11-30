# vitals-ps3's build environment: RPCS3's PS3DK (GCC 16 for the PPU, PSL1GHT, prx-gen for PRX and
# SPRX modules), built from source at a pinned commit, as PS3DK only ships prebuilt for Windows.
#   docker build -t vitals-ps3-sdk .
#   docker run --rm -v "$PWD":/src -w /src vitals-ps3-sdk <command>
# Two stages: the toolchain is built in the first, with everything building it takes (about 25 GB:
# GCC's and binutils' build trees, their sources, Rust); the image is the second, the installed SDK
# with its host programs stripped, and only what running them needs (about 1 GB)
FROM ubuntu:24.04 AS builder

ARG PS3DK_REPOSITORY=https://github.com/FirebirdTA01/PS3DK
ARG PS3DK_COMMIT=85c35f1
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential gcc-12 g++-12 cmake ninja-build texinfo bison flex libgmp-dev libmpfr-dev \
        libmpc-dev libisl-dev zlib1g-dev libreadline-dev libncurses-dev libexpat1-dev libssl-dev \
        libelf-dev python3 python3-dev git wget curl ca-certificates patch autoconf automake libtool \
        zip unzip pkg-config \
    && rm -rf /var/lib/apt/lists/*

# Rust 1.88+ for PS3DK's host tools (nidgen, prx-gen); Ubuntu's is too old
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
ENV PATH=/root/.cargo/bin:$PATH

RUN git clone "$PS3DK_REPOSITORY" /opt/ps3dk-src && cd /opt/ps3dk-src && git checkout "$PS3DK_COMMIT"
WORKDIR /opt/ps3dk-src

# The toolchain, PSL1GHT and the SDK, in PS3DK's own order (env.sh sets PS3DEV and the prefixes)
RUN bash -c 'source scripts/env.sh && ./scripts/bootstrap.sh'
RUN bash -c 'source scripts/env.sh && ./scripts/build-ppu-toolchain.sh'
RUN bash -c 'source scripts/env.sh && ./scripts/build-spu-toolchain.sh'
RUN bash -c 'source scripts/env.sh && ./scripts/build-psl1ght.sh'
# The host tools first (nidgen, prx-gen, rsx-cg-compiler, sprx-linker): the SDK's own build needs
# rsx-cg-compiler, which build-sdk.sh would only install after it
RUN bash -c 'source scripts/env.sh && ./scripts/install-host-tools.sh'
RUN bash -c 'source scripts/env.sh && ./scripts/build-sdk.sh --no-host-tools'

# vitals' changes to PS3DK's tools (patches/): prx-gen rebuilt with them, in place of PS3DK's
#   prx-gen-split-segments.patch: a module with its code and data in separate segments, as Sony's.
#   TOC-relative accesses are checked against the TOC's segment rather than the instruction's,
#   branches against where the linked instruction goes (not the .opd descriptor its symbol names),
#   and .TOC. past the end of the data segment is relocated against it rather than frozen
# The sources go back as they were once it's installed: PS3DK's CMake refuses a "dirty" source tree
# (its version, from git, no longer matches the installed SDK's)
COPY patches /opt/vitals-patches
RUN bash -c 'source scripts/env.sh && git apply /opt/vitals-patches/prx-gen-split-segments.patch && \
    (cd tools && cargo build --release -p prx-gen) && install -m 0755 tools/target/release/prx-gen "$PS3DEV/bin/prx-gen" && \
    git apply -R /opt/vitals-patches/prx-gen-split-segments.patch && test -z "$(git status --porcelain)"'

# What the image doesn't need: the build trees (/root/ps3tc), the downloaded sources and the Rust
# target directory (both git-ignored, so PS3DK's checkout stays clean for its CMake's check), and
# the host programs' symbols (strip: only this machine's own ELF files, never the PPU's and SPU's)
RUN rm -rf /root/ps3tc src/upstream tools/target && \
    find stage -type f -exec sh -c 'file -b "$1" | grep -q "ELF.*$(uname -m | sed s/arm64/aarch64/)" && strip --strip-unneeded "$1" || true' _ {} \; && \
    test -z "$(git status --porcelain)"

# A stock big-endian ppc64 C compiler (GCC and binutils, no libc), for code that runs inside lv2
# itself: kernel plugins and payloads. lv2 uses 64-bit pointers and 64-bit function descriptors,
# while PS3DK's ppu-gcc emits the userland ABI's 32-bit ones. Cobra and Mamba are built with such a
# compiler. Ubuntu packages one only for x86-64 hosts, so it is built here, in a stage of its own.
#   powerpc64-linux-gnu-gcc -m64 -mabi=elfv1 -ffreestanding -nostdlib ...
FROM ubuntu:24.04 AS ppc64
ARG BINUTILS_VERSION=2.43.1
ARG BINUTILS_SHA256=13f74202a3c4c51118b797a39ea4200d3f6cfbe224da6d1d95bb938480132dfd
ARG GCC_VERSION=14.2.0
ARG GCC_SHA256=a7b39bc69cbf9e25826c5a60ab26477001f7c08d85cec04bc0e29cabed6f3cc9
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential texinfo bison flex libgmp-dev libmpfr-dev libmpc-dev zlib1g-dev \
        curl ca-certificates xz-utils \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /tmp/ppc64
RUN curl -sSfLO "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VERSION.tar.xz" && \
    curl -sSfLO "https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VERSION/gcc-$GCC_VERSION.tar.xz" && \
    printf '%s  %s\n' "$BINUTILS_SHA256" "binutils-$BINUTILS_VERSION.tar.xz" \
                      "$GCC_SHA256" "gcc-$GCC_VERSION.tar.xz" | sha256sum -c - && \
    tar xf "binutils-$BINUTILS_VERSION.tar.xz" && tar xf "gcc-$GCC_VERSION.tar.xz"
RUN mkdir build-binutils && cd build-binutils && \
    "../binutils-$BINUTILS_VERSION/configure" --target=powerpc64-linux-gnu --prefix=/opt/ppc64 \
        --disable-nls --disable-werror --disable-gdb --disable-gdbserver --disable-sim \
        --disable-gprofng && \
    make -j"$(nproc)" && make install-strip
# The compiler only (all-gcc): no libc, no libgcc. Freestanding code links with -nostdlib, and the
# linker itself provides the register save/restore helpers -Os uses
RUN mkdir build-gcc && cd build-gcc && \
    PATH=/opt/ppc64/bin:$PATH "../gcc-$GCC_VERSION/configure" --target=powerpc64-linux-gnu \
        --prefix=/opt/ppc64 --enable-languages=c --without-headers --without-isl \
        --disable-shared --disable-threads --disable-multilib --disable-nls --disable-libssp \
        --disable-libgomp --disable-libquadmath --disable-libatomic --disable-libsanitizer && \
    PATH=/opt/ppc64/bin:$PATH make -j"$(nproc)" all-gcc && make install-strip-gcc
# A pointer must be 8 bytes (PS3DK's ppu-gcc says 4)
RUN rm -rf /opt/ppc64/share && echo 'int f(void *p) { return sizeof p; }' > t.c && \
    /opt/ppc64/bin/powerpc64-linux-gnu-gcc -m64 -ffreestanding -Os -c t.c && \
    /opt/ppc64/bin/powerpc64-linux-gnu-objdump -d t.o | grep -q 'li *r3,8'

FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
# CMake, Ninja and patch (vitals-ssl/crypto's Mbed TLS patches) for vitals' builds, Python and git
# for PS3DK's scripts (env.sh's SOURCE_DATE_EPOCH, its CMake's installed-SDK check), and the
# libraries PS3DK's host programs (GCC, binutils, the PKG and SFO tools) are linked with
RUN apt-get update && apt-get install -y --no-install-recommends \
        cmake ninja-build make python3 git ca-certificates patch \
        libgmp10 libmpfr6 libmpc3 libisl23 zlib1g libzstd1 libelf1t64 libexpat1 libssl3t64 \
        libpython3.12t64 libreadline8t64 libncursesw6 libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /opt/ps3dk-src /opt/ps3dk-src
COPY --from=ppc64 /opt/ppc64 /opt/ppc64
ENV PATH=/opt/ppc64/bin:$PATH
WORKDIR /opt/ps3dk-src
RUN git config --global --add safe.directory /opt/ps3dk-src

# Every later shell gets the toolchain
RUN echo 'source /opt/ps3dk-src/scripts/env.sh' >> /root/.bashrc
SHELL ["/bin/bash", "-lc"]
