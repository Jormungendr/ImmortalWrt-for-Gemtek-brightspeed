# syntax=docker/dockerfile:1
# Dedicated firmware build environment for ImmortalWrt Airoha AN7581 (XR1710G / XG2010G / XG-040G)
# Aligned with .github/workflows/build-firmware.yml (Ubuntu 24.04 LTS)

FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG TZ=Asia/Shanghai
ARG USERNAME=builder
ARG USER_UID=1000
ARG USER_GID=1000

ENV TZ=${TZ} \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    FORCE_UNSAFE_CONFIGURE=0

RUN apt-get update && apt-get install -y --no-install-recommends \
    # Compilers, linkers (mold/lld), LLVM/BPF toolchain & build systems
    build-essential \
    gcc \
    g++ \
    binutils \
    clang \
    llvm \
    lld \
    mold \
    libclang-dev \
    libbpf-dev \
    cmake \
    ninja-build \
    pkg-config \
    ccache \
    make \
    # Autotools, kernel / DTB / BTF (pahole) & codegen utilities
    autoconf \
    automake \
    autopoint \
    libtool \
    libtool-bin \
    m4 \
    bison \
    flex \
    bc \
    cpio \
    device-tree-compiler \
    dwarves \
    kmod \
    gperf \
    help2man \
    texinfo \
    intltool \
    gettext \
    xsltproc \
    swig \
    # Core GNU tools checked by OpenWrt include/prereq-build.mk
    gawk \
    sed \
    grep \
    patch \
    diffutils \
    findutils \
    file \
    tar \
    rsync \
    bzip2 \
    gzip \
    xz-utils \
    zstd \
    unzip \
    zip \
    # Host library headers for tools/*, rustc-host, llvm-bpf, python3-host, u-boot/fiptool
    libncurses-dev \
    libssl-dev \
    zlib1g-dev \
    libelf-dev \
    libffi-dev \
    libgmp-dev \
    libmpc-dev \
    libmpfr-dev \
    libzstd-dev \
    liblzma-dev \
    libbz2-dev \
    libreadline-dev \
    libsqlite3-dev \
    libxml2-dev \
    uuid-dev \
    # VCS, network fetchers, Perl, Python 3 & Node.js (for repo config/OTA unit tests)
    git \
    curl \
    wget \
    ca-certificates \
    perl \
    python3 \
    python3-dev \
    python3-setuptools \
    python3-pyelftools \
    python3-yaml \
    python3-jinja2 \
    python3-venv \
    nodejs \
    jq \
    # Runtime & interactive shell helpers
    locales \
    tzdata \
    sudo \
    time \
    procps \
    less \
    vim-tiny \
    && ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime \
    && echo "${TZ}" > /etc/timezone \
    && rm -rf /var/lib/apt/lists/*

# Replace Ubuntu 24.04's default UID/GID 1000 ('ubuntu') if it collides with requested UID/GID,
# because OpenWrt refuses to build as root and bind-mounted artifacts must match the host user.
RUN set -eux; \
    existing_user="$(getent passwd "${USER_UID}" | cut -d: -f1 || true)"; \
    if [ -n "${existing_user}" ] && [ "${existing_user}" != "${USERNAME}" ]; then \
        userdel -r "${existing_user}" 2>/dev/null || userdel "${existing_user}"; \
    fi; \
    existing_group="$(getent group "${USER_GID}" | cut -d: -f1 || true)"; \
    if [ -n "${existing_group}" ] && [ "${existing_group}" != "${USERNAME}" ]; then \
        groupdel "${existing_group}" 2>/dev/null || groupmod -n "${USERNAME}" "${existing_group}"; \
    fi; \
    getent group "${USERNAME}" >/dev/null || groupadd -g "${USER_GID}" "${USERNAME}"; \
    id -u "${USERNAME}" >/dev/null 2>&1 || useradd -m -u "${USER_UID}" -g "${USER_GID}" -s /bin/bash "${USERNAME}"; \
    echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${USERNAME}"; \
    chmod 0440 "/etc/sudoers.d/${USERNAME}"; \
    echo "umask 022" >> /etc/bash.bashrc; \
    git config --system --add safe.directory '*'

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh

USER ${USERNAME}
WORKDIR /workspace

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/bin/bash"]
