#!/usr/bin/env bash
# Runs inside the debian:trixie amd64 container started by build-distro.sh.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
: "${SWIFT_VERSION:?}" "${XTOOL_TAG:?}"

apt-get update
# What swift.org lists for Debian, plus the tools xtool and SwiftPM call.
apt-get install -y --no-install-recommends \
    ca-certificates curl gnupg xz-utils zstd unzip zip file less nano git \
    binutils gcc g++ libc6-dev libgcc-14-dev libstdc++-14-dev \
    libcurl4-openssl-dev libedit2 libedit-dev libicu-dev libncurses-dev libpython3-dev \
    libsqlite3-0 libsqlite3-dev libxml2-dev libz3-dev pkg-config tzdata uuid-dev zlib1g-dev
# gold was dropped from newer binutils; Swift falls back to its own lld when it is missing.
apt-get install -y --no-install-recommends binutils-gold || echo "binutils-gold not available, continuing"

# Swift for Debian 13, checked against swift.org's signing keys.
cd /tmp
base="https://download.swift.org/swift-${SWIFT_VERSION}-release/debian13/swift-${SWIFT_VERSION}-RELEASE"
file="swift-${SWIFT_VERSION}-RELEASE-debian13.tar.gz"
curl -fsSLO "$base/$file"
curl -fsSLO "$base/$file.sig"
# swift.org's active signing keys (https://www.swift.org/keys/active).
for key in release-key-swift-6.x automatic-signing-key-4; do
    curl -fsSL "https://swift.org/keys/$key.asc" | gpg --batch --import -
done
gpg --batch --verify "$file.sig" "$file"
tar -xzf "$file" --directory / --strip-components=1
rm -f "$file" "$file.sig"
rm -rf /root/.gnupg

# xtool: the AppImage is unpacked, because there is no FUSE inside the engine.
curl -fsSL -o xtool.AppImage "https://github.com/xtool-org/xtool/releases/download/${XTOOL_TAG}/xtool-x86_64.AppImage"
chmod +x xtool.AppImage
./xtool.AppImage --appimage-extract >/dev/null
rm -rf /opt/xtool
mv squashfs-root /opt/xtool
# The AppImage unpacks its folders as 0700 root: the guest runs as "user", so open them up.
chmod -R a+rX /opt/xtool
rm -f xtool.AppImage
echo "--- /opt/xtool:"; ls -la /opt/xtool; ls -la /opt/xtool/usr/bin 2>/dev/null || true
# A small launcher instead of a symlink, so it works however the AppImage lays out AppRun.
if [ -x /opt/xtool/AppRun ]; then target=/opt/xtool/AppRun; else target=/opt/xtool/usr/bin/xtool; fi
printf '#!/bin/sh\nexec %s "$@"\n' "$target" > /usr/local/bin/xtool
chmod 755 /usr/local/bin/xtool
/usr/local/bin/xtool --help > /tmp/xtool-help.txt; head -5 /tmp/xtool-help.txt

# The engine runs guests as "user" (uid 1000) with /home/user mounted from the app.
id user >/dev/null 2>&1 || useradd -m -u 1000 -s /bin/bash user
cat > /etc/profile.d/xtool-box.sh <<'EOF'
export PATH=/usr/local/bin:/usr/bin:/bin
export HOME=/home/user USER=user LOGNAME=user
# xtool and SwiftPM keep their caches in the home folder, which the app keeps.
export XDG_CACHE_HOME=/home/user/.cache
EOF

# Versions for the app and for the release notes.
mkdir -p /etc/xtool-box
{
    echo "debian=$(cat /etc/debian_version)"
    echo "swift=${SWIFT_VERSION}"
    echo "xtool=${XTOOL_TAG}"
    echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > /etc/xtool-box/versions

# Make it smaller: package caches, docs, manuals, translations.
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/* /var/log/* /tmp/* \
       /usr/share/doc/* /usr/share/man/* /usr/share/info/* \
       /usr/share/locale/*
