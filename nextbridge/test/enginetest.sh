#!/bin/sh
# enginetest: the nextbridge engine against the Nextcloud test account (claude only).
#   sh test/enginetest.sh <nextbridge binary> <account.conf> <ncfiles binary> [full|light]
# Nextcloud allows a user only so many new links in a while (429 after ~20 in 10 minutes on the
# test server), so the full run makes 6 links and the light run (the other slices) 1.
# Signs in with the conf's app password (a test support folder and test secrets, never the
# Keychain), shares files and folders into a temporary links folder, fetches each link back
# (MacPorts curl) and compares, then signs out and deletes the folder. "remove" of a password
# sign-in never revokes anything on the server.
NB=$1; CONF=$2; NCF=$3; MODE=${4:-full}
CURL=/opt/local/bin/curl
fails=0; checks=0
ok()   { checks=$((checks+1)); echo "  ok   $1"; }
bad()  { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"
         [ -f $T/out ] && grep -v '^PROGRESS' $T/out | sed -E 's#https://[^/ ]+#https://SERVER#g; s/^/         | /' | tail -4; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }

user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "enginetest runs only on the test account \"claude\""; exit 2; }
T=/tmp/nbtest-$$
mkdir -p $T/support $T/secrets $T/files/Folder/Sub && chmod 700 $T/secrets
export NEXTBRIDGE_SUPPORT_DIR=$T/support NEXTBRIDGE_TEST_SECRETS_DIR=$T/secrets
LINKS="ppc-nb-test-$$"

# local test files
printf 'hello from nextbridge\n' > $T/files/note.txt
printf 'nested\n' > $T/files/Folder/Sub/deep.txt
printf 'top\n' > $T/files/Folder/top.txt
printf 'junk' > $T/files/Folder/.DS_Store
nfd=$(/usr/bin/printf 'Cafe\xcc\x81.txt')          # "Café" decomposed, as HFS+ stores it
printf 'accent\n' > "$T/files/$nfd"
dd if=/dev/urandom of=$T/files/big.bin bs=1048576 count=12 2>/dev/null

$NB status | grep -A1 signedIn | grep -q false; check $? "status before sign-in: not signed in"
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > $T/out 2>&1
grep -q '^ADDED$' $T/out; check $? "add-password: ADDED"
$NB status | grep -A1 signedIn | grep -q true; check $? "status: signed in"
[ -f $T/secrets/account ] && [ "$(stat -f %Lp $T/secrets/account)" = 600 ]; check $? "secret saved at mode 600 (test secrets, not the Keychain)"
echo x | $NB -p add-password "$url" "$user" > $T/out 2>&1; r=$?
[ $r != 0 ] && grep -q '^ERROR .*already signed in' $T/out; check $? "a second sign-in is refused"

fetch() { $CURL -s -L -o "$2" "$1/download"; }

# one file
$NB -p share -f "$LINKS" $T/files/note.txt > $T/out 2>&1; r=$?
link=$(sed -n 's/^LINK //p' $T/out)
[ $r = 0 ] && grep -q "^ITEM $T/files/note.txt" $T/out && grep -q '^DONE$' $T/out && [ -n "$link" ]; check $? "share a file: ITEM, LINK, DONE"
[ "$(grep -c '^PROGRESS 0 ' $T/out)" -le 1 ]; check $? "a new links folder: the file goes up once (progress never restarts)"
fetch "$link" $T/got1 && cmp -s $T/got1 $T/files/note.txt; check $? "its link downloads the same bytes"
up=$(sed -n 's/^UPLOADED //p' $T/out)
[ "$up" = "$LINKS/note.txt" ]; check $? "UPLOADED names the file on the server"

if [ "$MODE" = full ]; then
# link again for the uploaded file: the same link (no new one)
$NB -p link "$up" > $T/out 2>&1
[ "$(sed -n 's/^LINK //p' $T/out)" = "$link" ]; check $? "link <uploaded path>: hands back the same link"

# the same name again -> "note 2.txt"
$NB -p share -f "$LINKS" $T/files/note.txt > $T/out 2>&1
link2=$(sed -n 's/^LINK //p' $T/out)
[ -n "$link2" ] && [ "$link2" != "$link" ]; check $? "same name again: a second link"
$NCF -c "$CONF" ls "$LINKS" > $T/ls 2>&1
grep -q "$LINKS/note 2.txt\$" $T/ls; check $? "the second copy is \"note 2.txt\""

# decomposed name -> composed on the server
$NB -p share -f "$LINKS" "$T/files/$nfd" > $T/out 2>&1
$NCF -c "$CONF" ls "$LINKS" > $T/ls 2>&1
grep -q "$(/usr/bin/printf 'Caf\xc3\xa9.txt')\$" $T/ls; check $? "a decomposed Mac name arrives composed (NFC)"

# a folder (without .DS_Store), as a zip through its link
$NB -p share -f "$LINKS" $T/files/Folder > $T/out 2>&1; r=$?
flink=$(sed -n 's/^LINK //p' $T/out)
[ $r = 0 ] && [ -n "$flink" ]; check $? "share a folder"
# (Nextcloud's folder zips are zip64: 10.4/10.5's unzip and ditto can't open them; Python can)
fetch "$flink" $T/folder.zip && /opt/local/bin/python2.7 -c "import zipfile,sys; print '\n'.join(zipfile.ZipFile(sys.argv[1]).namelist())" $T/folder.zip > $T/zl 2>&1
grep -q 'Sub/deep.txt' $T/zl && grep -q 'top.txt' $T/zl && ! grep -q 'DS_Store' $T/zl; check $? "its link: a zip with Sub/deep.txt and top.txt, no .DS_Store"

# a big file: chunked, with progress
$NB -p share -e 3 -f "$LINKS" $T/files/big.bin > $T/out 2>&1; r=$?
blink=$(sed -n 's/^LINK //p' $T/out)
np=$(grep -c '^PROGRESS ' $T/out)
[ $r = 0 ] && [ "$np" -ge 2 ] && grep -q "^PROGRESS 12582912 12582912\$" $T/out; check $? "12 MB file with an expiry: $np progress lines, ends at 12582912"
fetch "$blink" $T/gotbig && cmp -s $T/gotbig $T/files/big.bin; check $? "its link downloads the same 12 MB"

# two at once, one missing
$NB -p share -f "$LINKS" $T/files/note.txt $T/files/missing.txt > $T/out 2>&1; r=$?
[ $r != 0 ] && [ "$(grep -c '^LINK ' $T/out)" = 1 ] && grep -q '^FAILED .*missing.txt' $T/out && grep -q '^DONE$' $T/out; check $? "two items, one missing: one LINK, one FAILED, DONE, exit 1"

fi   # full

# the window's engine (serve): photo previews from Nextcloud
TAB=$(printf '\t')
PIC="/Library/Desktop Pictures/Nature/Clown Fish.jpg"; [ -f "$PIC" ] || PIC=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns
sips -s format jpeg -Z 800 "$PIC" --out $T/photo.jpg > /dev/null 2>&1
$NCF -c "$CONF" mkdir "$LINKS" > /dev/null 2>&1
$NCF -c "$CONF" put $T/photo.jpg "$LINKS/photo.jpg" > /dev/null && dd if=/dev/urandom of=$T/data.bin bs=1024 count=4 2>/dev/null && $NCF -c "$CONF" put $T/data.bin "$LINKS/data.bin" > /dev/null
printf '1\tLS\t%s\n' "$LINKS" | $NB -p serve > $T/out 2>&1
pl=$(grep "^1${TAB}ITEM${TAB}.*${TAB}photo.jpg${TAB}" $T/out); pid=$(echo "$pl" | cut -f 6); nid=$(grep "${TAB}data.bin${TAB}" $T/out | cut -f 6)
[ -n "$pid" ] && [ "$(echo "$pl" | cut -f 9)" = image/jpeg ] && echo "$pl" | cut -f 8 | grep -q '^".*"$'; check $? "serve LS: a photo's fileid, etag and type (image/jpeg)"
printf '2\tTHUMB\t%s\t64\t%s\n3\tTHUMB\t%s\t64\t%s\n4\tTHUMB\t12x\t64\t%s\n' "$pid" $T/th.img "$nid" $T/none.img $T/bad.img | $NB -p serve > $T/out 2>&1
grep -q "^2${TAB}OK${TAB}$T/th.img\$" $T/out && [ -s $T/th.img ] && [ ! -f $T/th.img.part ] &&
  sips -g pixelWidth -g pixelHeight $T/th.img | awk '/pixel(Width|Height)/ { if ($2 > 64 || $2 < 8) bad=1 } END { exit bad }'; check $? "THUMB: Nextcloud's preview of the photo, at most 64 pixels"
grep -q "^3${TAB}ERR${TAB}no preview\$" $T/out && [ ! -f $T/none.img ] && [ ! -f $T/none.img.part ]; check $? "THUMB of a file with no preview (random bytes): no preview, nothing saved"
grep -q "^4${TAB}ERR${TAB}no preview\$" $T/out && [ ! -f $T/bad.img ]; check $? "THUMB with a bad fileid: refused"

# signed out
$NB -p remove > $T/out 2>&1
$NB status | grep -A1 signedIn | grep -q false && [ ! -f $T/secrets/account ]; check $? "remove: signed out, secret gone"
$NB -p share -f "$LINKS" $T/files/note.txt > $T/out 2>&1; r=$?
[ $r != 0 ] && grep -q "^FAILED .*isn't signed in" $T/out; check $? "share when signed out: FAILED"

$NCF -c "$CONF" rm "$LINKS" > /dev/null 2>&1; check $? "delete the test links folder"
case "$T" in /tmp/nbtest-*) rm -rf "$T" ;; esac
echo "enginetest: $checks checks, $fails failed"
[ $fails = 0 ]
