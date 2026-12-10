#!/usr/bin/env bash
# Builds the xtool-box Linux distro: Debian 13 (trixie) x86-64 + Swift + xtool.
# This is the same system a PC user sets up in WSL, packed as one archive that the
# iOS app unpacks and runs on Madeira's Linux engine (LKD + FEX).
#
#   build-distro.sh SWIFT_VERSION XTOOL_TAG OUTPUT_DIR
#
# Needs Docker on an x86-64 Linux host (GitHub's ubuntu runners).
set -euo pipefail
swift_version="${1:?Swift version, e.g. 6.4.3}"
xtool_tag="${2:?xtool release tag}"
out="${3:?output folder}"
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
name=xtool-box-build
docker rm -f "$name" >/dev/null 2>&1 || true

# Everything runs inside a clean Debian trixie amd64 container; its file system
# becomes the distro.
docker run --name "$name" --platform linux/amd64 \
    -e SWIFT_VERSION="$swift_version" -e XTOOL_TAG="$xtool_tag" \
    -v "$here/inside.sh:/inside.sh:ro" \
    debian:trixie bash /inside.sh

docker export "$name" -o "$out/rootfs.tar"
docker rm -f "$name" >/dev/null

# Drop what Docker adds that a guest root must not carry.
mkdir -p "$out/root"
sudo tar -C "$out/root" -xpf "$out/rootfs.tar" --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*'
rm -f "$out/rootfs.tar"
sudo rm -f "$out/root/.dockerenv" "$out/root/inside.sh"
# Docker mounts its own resolv.conf and hosts, so the exported ones are empty.
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' | sudo tee "$out/root/etc/resolv.conf" >/dev/null
printf '127.0.0.1 localhost\n::1 localhost\n' | sudo tee "$out/root/etc/hosts" >/dev/null
echo xtool-box | sudo tee "$out/root/etc/hostname" >/dev/null
sudo du -sh "$out/root"
