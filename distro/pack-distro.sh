#!/usr/bin/env bash
# Packs the distro root into the archive the app downloads, and writes its manifest.
#
#   pack-distro.sh ROOT_DIR OUTPUT_DIR NAME
set -euo pipefail
root="${1:?distro root folder}"
out="${2:?output folder}"
name="${3:?archive name, without extension}"
mkdir -p "$out"
archive="$out/$name.tar.xz"
# Numeric owners: the phone has no "root" or "user" accounts to map names to.
# One xz block (-T1): the app decodes it with Apple's LZMA decoder, as Madeira does.
sudo tar -C "$root" --numeric-owner --format=gnu -cf - . | xz -T1 -6 > "$archive"
size=$(stat -c %s "$archive")
sha=$(sha256sum "$archive" | cut -d' ' -f1)
unpacked=$(sudo du -sb "$root" | cut -f1)
versions=$(sudo cat "$root/etc/xtool-box/versions" | python3 -c 'import sys,json; print(json.dumps(dict(l.strip().split("=",1) for l in sys.stdin if "=" in l)))')
python3 - "$out/$name.json" "$name.tar.xz" "$size" "$sha" "$unpacked" "$versions" <<'EOF'
import json, sys
path, file, size, sha, unpacked, versions = sys.argv[1:]
json.dump({"file": file, "size": int(size), "sha256": sha,
           "unpacked_size": int(unpacked), "versions": json.loads(versions)},
          open(path, "w"), indent=2)
EOF
cat "$out/$name.json"
