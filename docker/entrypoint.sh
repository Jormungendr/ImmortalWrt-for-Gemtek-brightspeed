#!/usr/bin/env bash
set -euo pipefail

# OpenWrt include/prereq-build.mk strictly enforces umask 022 (000..022)
umask 022

if [[ $# -eq 0 ]]; then
	exec /bin/bash
fi

exec "$@"
