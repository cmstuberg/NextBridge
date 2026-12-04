#!/bin/sh
# export-growl116.sh OUTDIR: make src/growl-1.1.6-hg.tar.bz2 (Growl 1.1.6's source) from
# Growl's Mercurial history in the Google Code Archive. Needs `hg` on PATH (Mercurial
# isn't on the quad; on a Mac: python3 -m venv /tmp/hg && /tmp/hg/bin/pip install
# mercurial, then PATH=/tmp/hg/bin:$PATH). Checks the archive, the tag's changeset and
# the result against versions.sh. Copy the tarball to the quad's growl/src/.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/versions.sh"
OUT=${1:-$HERE/src}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
curl -fL --retry 3 -o "$W/source-archive.zip" "$GROWL116_ARCHIVE_URL"
got=$(openssl dgst -sha256 "$W/source-archive.zip" | sed 's/.*= //')
[ "$got" = "$GROWL116_ARCHIVE_SHA256" ] || { echo "archive checksum mismatch: $got" >&2; exit 1; }
(cd "$W" && unzip -q source-archive.zip)
node=$(cd "$W/growl" && hg log -r "$GROWL116_HG_TAG" --template '{node}')
[ "$node" = "$GROWL116_HG_NODE" ] || { echo "tag $GROWL116_HG_TAG is $node, not $GROWL116_HG_NODE" >&2; exit 1; }
mkdir -p "$OUT"
(cd "$W/growl" && hg archive -r "$GROWL116_HG_NODE" --type tbz2 --prefix "growl-$GROWL116_VERSION/" "$W/$GROWL116_TARBALL")
got=$(openssl dgst -sha256 "$W/$GROWL116_TARBALL" | sed 's/.*= //')
[ "$got" = "$GROWL116_TARBALL_SHA256" ] || { echo "export checksum mismatch: $got" >&2; exit 1; }
mv "$W/$GROWL116_TARBALL" "$OUT/"
echo "export: $OUT/$GROWL116_TARBALL OK"
