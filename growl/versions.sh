# Pinned upstream source: Growl 1.2.2 (2011-05), the last Growl with PowerPC support.
# Only its Growl.framework is built (Framework/ + Common/ sources). The protocol headers
# (GrowlDefines.h, GrowlPathway.h) are the same as Growl 1.1.6, the last Tiger release,
# so one framework talks to Growl 1.2.x on Leopard and 1.1.x on Tiger. BSD-3-Clause.
GROWL_VERSION=1.2.2
GROWL_SHA256=ed19f65253c8ce9151c3ccd0b88b3957f19168cfd022d5cc329fa02a11d534bd
GROWL_URL=https://codeload.github.com/growl/growl/tar.gz/refs/tags/$GROWL_VERSION

# Growl 1.1.6 (2009-07), the last Growl for Tiger, built for the G3/G4 on 10.4 with our
# changes (patches/growl116). Its source survives only in Growl's Mercurial history
# (Google Code Archive); export-growl116.sh (needs Mercurial) turns the pinned archive
# into the pinned tarball, which fetch-growl116.sh checks and unpacks on the quad.
GROWL116_VERSION=1.1.6
GROWL116_ARCHIVE_URL=https://storage.googleapis.com/google-code-archive-source/v2/code.google.com/growl/source-archive.zip
GROWL116_ARCHIVE_SHA256=d2e50fff0e5f93619a730de2d9d54f82970fc2fc2c07f97abe1e5df2af78f13b
GROWL116_HG_TAG=growl-1.1.6
GROWL116_HG_NODE=ffb09e510cbfdb0b986817483bbaeed030b566c2
GROWL116_TARBALL=growl-1.1.6-hg.tar.bz2
GROWL116_TARBALL_SHA256=bb5938c072ca14c5eb21cf9c00fd1b3a0b3e3dc9abf597dbe6e1c2277cc61c60
