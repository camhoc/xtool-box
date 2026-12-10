#!/usr/bin/env bash
# Checks the distro on the x86-64 runner before it is published: the same commands
# the app runs first on the phone, plus a real Swift build.
#
#   test-distro.sh ROOT_DIR
set -euo pipefail
root="${1:?distro root folder}"
image=xtool-box-test
sudo tar -C "$root" -c . | docker import - "$image" >/dev/null

run() {
    echo "::group::$*"
    docker run --rm --platform linux/amd64 -u 1000:1000 -w /home/user "$image" \
        /bin/bash -lc "set -o pipefail; $*"
    echo "::endgroup::"
}

run 'cat /etc/xtool-box/versions'
run 'swift --version'
run 'command -v xtool && ls -la /usr/local/bin /opt/xtool && xtool --help > /tmp/h.txt && head -20 /tmp/h.txt'
# A real compile and link with the toolchain, in the user's home, as on the phone.
run 'mkdir -p /tmp/hello && cd /tmp/hello && swift package init --type executable --name hello >/dev/null && swift build -c release 2>&1 | tail -5 && .build/release/hello'
docker rmi "$image" >/dev/null
echo "distro checks passed"
