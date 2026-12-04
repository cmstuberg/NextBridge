#!/bin/sh
# uitest: run by ../tools/gui-run in the GUI session (it passes no environment, so it's set here).
#   sh test/uitest.sh <NextBridge.app copy> <test dir> <account.conf>
# Signs the app's engine in to the test account (test support folder + test secrets, never the
# Keychain), runs the app with --uitest, then removes the temporary links folder and signs out.
APP=$1; D=$2; CONF=$3
user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "uitest runs only on the test account \"claude\""; exit 2; }
DOM=io.github.cmstuberg.NextBridge.uitest
export NEXTBRIDGE_SUPPORT_DIR=$D/support NEXTBRIDGE_TEST_SECRETS_DIR=$D/secrets NEXTBRIDGE_LOGIN_DOMAIN=local.ppc.nextbridge-uitest-login
LINKS=ppc-nb-uitest-$$
SYNCF=ppc-nb-uitest-sync-$$
defaults delete $DOM > /dev/null 2>&1
defaults write $DOM LinksFolder "$LINKS"
ENG=$APP/Contents/Resources/nextbridge
CA=$APP/Contents/Resources/cacert.pem
sed -n 's/^password=//p' "$CONF" | PPC_TLS_CAFILE=$CA $ENG -p add-password "$url" "$user" > $D/signin.log 2>&1 || { cat $D/signin.log; exit 1; }
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" mkdir "$SYNCF" > /dev/null
export NEXTBRIDGE_UITEST_FOLDER=$SYNCF
TRASHED=trash-uitest-$$.txt                                   # in Deleted Files, for the test to restore
echo "deleted, then restored" > $D/$TRASHED
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" put $D/$TRASHED "$SYNCF/$TRASHED" > /dev/null
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" rm "$SYNCF/$TRASHED" > /dev/null
export NEXTBRIDGE_UITEST_TRASHED=$TRASHED
PHOTOS=ppc-nb-uitest-photos-$$                               # a photo (Nextcloud makes its preview) and a file with none
PIC="/Library/Desktop Pictures/Nature/Clown Fish.jpg"; [ -f "$PIC" ] || PIC=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns
sips -s format jpeg -Z 800 "$PIC" --out $D/photo.jpg > /dev/null 2>&1
dd if=/dev/urandom of=$D/data.bin bs=1024 count=4 2>/dev/null
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" mkdir "$PHOTOS" > /dev/null
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" put $D/photo.jpg "$PHOTOS/photo.jpg" > /dev/null
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" put $D/data.bin "$PHOTOS/data.bin" > /dev/null
export NEXTBRIDGE_UITEST_PHOTOS=$PHOTOS
export NEXTBRIDGE_CLIPBOARD_FOLDER=ppc-nb-uitest-clip-$$          # the shared clipboard's folder
"$APP/Contents/MacOS/NextBridge" --uitest "$D"; rc=$?
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" rm "$LINKS" > /dev/null 2>&1
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" rm "$SYNCF" > /dev/null 2>&1
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" rm "$PHOTOS" > /dev/null 2>&1
PPC_TLS_CAFILE=$CA $HOME/ppc/dav/build/ncfiles -c "$CONF" rm "$NEXTBRIDGE_CLIPBOARD_FOLDER" > /dev/null 2>&1
$ENG remove > /dev/null 2>&1
defaults delete $DOM > /dev/null 2>&1
defaults delete local.ppc.nextbridge-uitest-login > /dev/null 2>&1
exit $rc
