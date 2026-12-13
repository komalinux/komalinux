FROM rust:1.92-bookworm

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        autoconf \
        automake \
        apt-utils \
        bash \
        bc \
        binutils \
        bison \
        build-essential \
        busybox-static \
        ca-certificates \
        cpio \
        curl \
        dirmngr \
        dosfstools \
        dpkg-dev \
        dwarves \
        e2fsprogs \
        fakeroot \
        file \
        flex \
        gdisk \
        gettext \
        git \
        gnupg \
        gpgv \
        gperf \
        grub-common \
        grub-efi-amd64-bin \
        grub2-common \
        kmod \
        libacl1-dev \
        libblkid-dev \
        libcap-dev \
        libelf-dev \
        liblzma-dev \
        libmount-dev \
        libncurses-dev \
        libpcre2-dev \
        libssl-dev \
        libzstd-dev \
        mmdebstrap \
        mtools \
        ninja-build \
        openssl \
        ovmf \
        pkg-config \
        python3 \
        python3-cryptography \
        qemu-system-x86 \
        shellcheck \
        tar \
        util-linux \
        xz-utils \
        zlib1g-dev \
        zstd \
    && rm -rf /var/lib/apt/lists/*

RUN rustup target add x86_64-unknown-linux-musl \
    && rustup component add clippy rustfmt

WORKDIR /workspace

CMD ["/bin/bash"]
