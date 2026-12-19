#!/usr/bin/env bash
# Containerized firmware builder wrapper for ImmortalWrt Airoha AN7581
#
# Usage:
#   bash scripts/docker-build.sh image                 # Build / rebuild Docker image
#   bash scripts/docker-build.sh check [2010.config]   # Verify host prereqs & config isolation
#   bash scripts/docker-build.sh download [2010.config]# Fetch all package tarballs (dl/)
#   bash scripts/docker-build.sh build [2010.config]   # Full automated firmware build + post-checks
#   bash scripts/docker-build.sh shell                 # Interactive shell inside build container
#   bash scripts/docker-build.sh run <cmd...>          # Run arbitrary command (e.g. make menuconfig)
#
# Optional env vars:
#   IMAGE_TAG=immortalwrt-an7581-builder:ubuntu24.04
#   JOBS=$(nproc)
#   REFRESH_FEEDS=0|1   (force `./scripts/feeds update -a && install -a` when 1)

set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE_TAG="${IMAGE_TAG:-immortalwrt-an7581-builder:ubuntu24.04}"
JOBS="${JOBS:-$(nproc)}"
REFRESH_FEEDS="${REFRESH_FEEDS:-0}"
DEFAULT_SEED="2010.config"

usage() {
	sed -n '2,16s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

build_image() {
	local uid gid
	uid="$(id -u)"
	gid="$(id -g)"
	if [[ "$uid" == "0" ]]; then
		echo "Error: OpenWrt must not be built as root. Run this script as a normal user." >&2
		exit 1
	fi
	echo "==> Building Docker image ${IMAGE_TAG} (UID=${uid}, GID=${gid})..."
	# Use docker/ as isolated build context so gigabytes of feeds/dl/build_dir are never scanned
	docker build \
		--build-arg "USER_UID=${uid}" \
		--build-arg "USER_GID=${gid}" \
		-t "${IMAGE_TAG}" \
		"${ROOT_DIR}/docker"
}

ensure_image() {
	if ! docker image inspect "${IMAGE_TAG}" >/dev/null 2>&1; then
		build_image
	fi
}

run_in_container() {
	ensure_image
	local -a tty_flags=()
	if [[ -t 0 && -t 1 ]]; then
		tty_flags=(-it)
	fi

	local ccache_host_dir="${CCACHE_DIR:-${HOME}/.cache/ccache}"
	local sccache_host_dir="${SCCACHE_DIR:-${HOME}/.cache/sccache}"
	mkdir -p "${ccache_host_dir}" "${sccache_host_dir}" "${ROOT_DIR}/.ccache" "${ROOT_DIR}/.sccache"

	docker run --rm --init "${tty_flags[@]}" \
		--user "$(id -u):$(id -g)" \
		--ulimit nofile=65536:65536 \
		-v "${ROOT_DIR}:${ROOT_DIR}" \
		-v "${ccache_host_dir}:${ROOT_DIR}/.ccache" \
		-v "${sccache_host_dir}:${ROOT_DIR}/.sccache" \
		-w "${ROOT_DIR}" \
		-e "JOBS=${JOBS}" \
		-e "REFRESH_FEEDS=${REFRESH_FEEDS}" \
		-e "CCACHE_DIR=${ROOT_DIR}/.ccache" \
		-e "SCCACHE_DIR=${ROOT_DIR}/.sccache" \
		"${IMAGE_TAG}" \
		"$@"
}

container_prepare_script='
set -Eeuo pipefail
seed="$1"

if [[ ! -f "$seed" ]]; then
	echo "Config seed not found: $seed" >&2
	exit 1
fi

# Re-run OpenWrt host tool discovery inside the container if .prereq-build was created on host
if [[ ! -f staging_dir/host/.prereq-docker-stamp ]]; then
	rm -f staging_dir/host/.prereq-build
fi

if [[ "${REFRESH_FEEDS:-0}" == "1" || ! -d feeds/packages || ! -d feeds/luci || ! -d feeds/pon_drivers || ! -d feeds/onu_config ]]; then
	echo "==> Updating and installing feeds..."
	./scripts/feeds update -a
	./scripts/feeds install -a
elif [[ ! -d package/feeds/packages ]]; then
	echo "==> Installing feed symlinks..."
	./scripts/feeds install -a
fi

bash scripts/fix-stale-golang-host.sh
bash scripts/select-feed-providers.sh
bash scripts/apply-feed-patches.sh

echo "==> Checking host LLVM/BPF toolchain..."
for llvm_tool in clang llc opt llvm-dis llvm-strip; do
	if ! command -v "$llvm_tool" >/dev/null 2>&1; then
		echo "Error: required LLVM tool not found on PATH: $llvm_tool" >&2
		exit 1
	fi
done
clang_major="$(clang --version | sed -n "1s/.*version \([0-9][0-9]*\).*/\1/p")"
if [[ -z "$clang_major" || "$clang_major" -lt 12 ]]; then
	echo "Error: clang >= 12 required for include/bpf.mk, found: $(clang --version | head -1)" >&2
	exit 1
fi

echo "==> Preparing .config from ${seed}..."
bash scripts/prepare-firmware-config.sh "$seed" .config
make defconfig
bash scripts/set-build-version.sh .config

echo "==> Running pre-build profile isolation & distfeeds checks..."
bash scripts/check-distfeeds.sh
bash scripts/check-gemtek-profile-isolation.sh --config .config
bash scripts/check-ap-profile.sh --config .config
bash scripts/prepare-honk-core.sh .config
make prereq
mkdir -p staging_dir/host && touch staging_dir/host/.prereq-docker-stamp
echo "==> Environment and .config verified for ${seed}."
'

container_build_script='
set -Eeuo pipefail
seed="$1"

if [[ -d bin/targets/airoha/an7581 ]]; then
	find bin/targets/airoha/an7581 -mindepth 1 -delete
fi

echo "==> Downloading sources (-j${JOBS})..."
make download -j"${JOBS}" BUILD_LOG=1 2>&1 | tee download.log

echo "==> Building firmware (-j${JOBS})..."
if ! make -j"${JOBS}" world BUILD_LOG=1 2>&1 | tee build.log; then
	echo "==> Parallel build failed; summarizing and retrying failed package with V=s -j1..."
	bash scripts/summarize-build-errors.sh build.log || true
	failed_pkg="$(grep "ERROR:.*failed to build" build.log | head -1 | sed "s/.*ERROR: \(.*\) failed to build.*/\1/" || true)"
	if [[ -n "$failed_pkg" ]]; then
		make "${failed_pkg}/compile" BUILD_LOG=1 V=s -j1 2>&1 | tee build-verbose.log
	fi
	exit 1
fi

echo "==> Running post-build artifact & kernel/manifest isolation checks..."
bash scripts/check-firmware-artifacts.sh --config .config --directory bin/targets/airoha/an7581
kernel_config="$(find build_dir/target-aarch64_cortex-a53_musl/linux-airoha_an7581 -path "*/linux-*/.config" -print -quit)"
manifest="$(find bin/targets/airoha/an7581 -maxdepth 1 -type f -name "*manifest" -print -quit)"
test -n "$kernel_config"
test -n "$manifest"
bash scripts/check-ap-profile.sh --config .config --manifest "$manifest"
bash scripts/check-gemtek-profile-isolation.sh --config .config --kernel-config "$kernel_config" --manifest "$manifest"

echo "==> Build succeeded! Firmware artifacts in bin/targets/airoha/an7581/:"
ls -lh bin/targets/airoha/an7581/*.itb bin/targets/airoha/an7581/sha256sums
cat bin/targets/airoha/an7581/sha256sums
'

cmd="${1:-help}"
shift || true

case "$cmd" in
	image)
		build_image
		;;
	shell)
		run_in_container /bin/bash
		;;
	check)
		seed="${1:-$DEFAULT_SEED}"
		run_in_container bash -c "$container_prepare_script" _ "$seed"
		;;
	download)
		seed="${1:-$DEFAULT_SEED}"
		run_in_container bash -c "$container_prepare_script"$'\n''make download -j"${JOBS}" BUILD_LOG=1 2>&1 | tee download.log' _ "$seed"
		;;
	build)
		seed="${1:-$DEFAULT_SEED}"
		run_in_container bash -c "$container_prepare_script"$'\n'"$container_build_script" _ "$seed"
		;;
	run)
		if (( $# == 0 )); then
			echo "Error: 'run' requires a command (e.g. bash scripts/docker-build.sh run make menuconfig)" >&2
			exit 2
		fi
		run_in_container "$@"
		;;
	-h|--help|help)
		usage
		;;
	*)
		echo "Unknown subcommand: $cmd" >&2
		usage >&2
		exit 2
		;;
esac
