#!/bin/sh
# Fetch + verify + extract the pinned Growl source into growl/src/, with our patches
# (patches/growl/*.diff) applied.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$HERE/src; PATCHES=$HERE/patches
. "$HERE/versions.sh"
. "$HERE/../tools/fetch-src.sh"
fetch_get growl "$GROWL_URL" "$GROWL_SHA256"
fetch_prepare growl "growl-$GROWL_VERSION" \
  tar -xzf "$SRC/$GROWL_VERSION" -C "$SRC"
