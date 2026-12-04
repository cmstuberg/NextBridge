#!/bin/sh
# Check + extract Growl 1.1.6's source (src/growl-1.1.6-hg.tar.bz2, made by
# export-growl116.sh) into src/growl-1.1.6, with patches/growl116/*.diff applied.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$HERE/src; PATCHES=$HERE/patches
. "$HERE/versions.sh"
. "$HERE/../tools/fetch-src.sh"
t=$SRC/$GROWL116_TARBALL
[ -f "$t" ] || { echo "fetch: $t missing: run export-growl116.sh where Mercurial is (see versions.sh)" >&2; exit 1; }
got=$(fetch_sha256 "$t")
[ "$got" = "$GROWL116_TARBALL_SHA256" ] || { echo "fetch: $GROWL116_TARBALL checksum mismatch: $got" >&2; exit 1; }
echo "fetch: growl116 OK ($got)"
# hg archive stores 1970 times: -m gives the files the time of extraction
fetch_prepare growl116 "growl-$GROWL116_VERSION" tar -xmjf "$t" -C "$SRC"
