#!/bin/sh
# mirrortest: Nextcloud in the Finder (the mirror), live, test account "claude" only.
#   sh test/mirrortest.sh <nextbridge> <account.conf> <ncfiles>
# The engine's commands, no agent: mirror on/off, mirror-sync (one pass), download/free by path, the
# synced folders as links inside it. The whole (test) account appears as placeholders; nothing in
# Nextcloud is changed except the test folder.
NB=$1; CONF=$2; NCF=$3
fails=0; checks=0
ok()  { checks=$((checks+1)); echo "  ok   $1"; }
bad() { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
ftype() { /Developer/Tools/GetFileInfo -t "$1" 2>/dev/null | tr -d '"'; }
size() { stat -f %z "$1"; }

user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "mirrortest runs only on the test account \"claude\""; exit 2; }
T=ppc-nb-mirror-$$
W=/tmp/nbmirror-$$
mkdir -p $W/support $W/secrets && chmod 700 $W/secrets
export NEXTBRIDGE_SUPPORT_DIR=$W/support NEXTBRIDGE_TEST_SECRETS_DIR=$W/secrets
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > /dev/null
$NCF -c "$CONF" mkdir $T > /dev/null && $NCF -c "$CONF" mkdir $T/sub > /dev/null
echo "hello mirror" > $W/f.txt; $NCF -c "$CONF" put $W/f.txt $T/f.txt > /dev/null
echo "deep" > $W/g.txt; $NCF -c "$CONF" put $W/g.txt $T/sub/g.txt > /dev/null

D=$W/Docs; mkdir -p $D; echo "paired" > $D/p.txt
$NB -p add-folder $D $T/paired > /dev/null; check $? "a synced folder inside the test folder (for the link)"
M=$W/Nextcloud
$NB -p mirror on $W > $W/out 2>&1; [ $? != 0 ] && grep -q "synced folder" $W/out; check $? "mirror on: a place holding a synced folder is refused"
$NB -p mirror on $M > /dev/null && $NB mirror | grep -q "^on $M"; check $? "mirror on <place>"
$NB folders | grep -A3 "<key>mirror</key>" | grep -q "<true/>"; check $? "folders: the mirror's settings"
$NB -p mirror-sync > $W/out 2>&1; check $? "a mirror pass"
[ -f $M/$T/f.txt ] && [ $(size $M/$T/f.txt) = 0 ] && [ "$(ftype $M/$T/f.txt)" = NBph ]; check $? "Nextcloud's files are placeholders (0 bytes, type NBph)"
[ "$(/Developer/Tools/GetFileInfo -c $M/$T/f.txt | tr -d '"')" = NBrg ]; check $? "with NextBridge's creator (the Finder opens them with it)"
[ -f $M/$T/sub/g.txt ] && [ "$(ftype $M/$T/sub/g.txt)" = NBph ]; check $? "folders and their files too"
[ -d "$M/Documents" ]; check $? "the whole account (Documents, at the top)"
[ -L $M/$T/paired ] && [ "$(readlink $M/$T/paired)" = "$D" ]; check $? "a synced folder is a link to its Mac folder"
! $NCF -c "$CONF" ls $T/paired | grep -q "p.txt"; check $? "(the mirror doesn't sync it: its pair does)"
echo "kept in Nextcloud" > $W/k.txt; $NCF -c "$CONF" put $W/k.txt "$T/paired/kept.txt" > /dev/null
$NB -p mirror-sync > /dev/null                               # (seen while linked: the switch below is with nothing new there)
$NB -p set-mode $D send > /dev/null && $NB -p mirror-sync > /dev/null
[ -d $M/$T/paired ] && [ ! -L $M/$T/paired ] && [ "$(ftype $M/$T/paired/kept.txt)" = NBph ]; check $? "a send-only folder: the mirror shows Nextcloud's side (placeholders), not a link"
[ ! -f $D/kept.txt ]; check $? "(and its Mac folder is left alone)"
before=$(ls ~/.Trash 2>/dev/null | grep -c "^paired ")
$NB -p set-mode $D two-way > /dev/null && $NB -p mirror-sync > /dev/null
[ -L $M/$T/paired ] && [ "$(readlink $M/$T/paired)" = "$D" ]; check $? "back to two-way: a link again"
[ "$(ls ~/.Trash 2>/dev/null | grep -c "^paired ")" = "$before" ]; check $? "(its placeholders just went; nothing to the Trash)"
$NCF -c "$CONF" ls $T/paired | grep -q "kept.txt"; check $? "(nothing in Nextcloud changed)"
$NB -p remove-folder $D > /dev/null && [ ! -L $M/$T/paired ]; check $? "stop syncing: the link goes"
$NB -p mirror-sync > /dev/null; [ "$(ftype $M/$T/paired/kept.txt)" = NBph ]; check $? "and the mirror shows the Nextcloud folder there"
$NB -p add-folder $D $T/paired > /dev/null; $NB -p mirror-sync > /dev/null
[ -L $M/$T/paired ]; check $? "syncing it again: a link again"

$NB -p download $M/$T/f.txt > $W/out 2>&1 && grep -q "^DONE 1 " $W/out; check $? "download <path>: one file"
[ "$(cat $M/$T/f.txt)" = "hello mirror" ] && [ "$(ftype $M/$T/f.txt)" != NBph ]; check $? "the real file, its type codes cleared"
echo "edited in Nextcloud" > $W/f2.txt; $NCF -c "$CONF" put $W/f2.txt $T/f.txt > /dev/null
$NB -p mirror-sync > /dev/null; [ "$(cat $M/$T/f.txt)" = "edited in Nextcloud" ]; check $? "a downloaded file stays in sync"
$NB -p free $M/$T/f.txt > $W/out 2>&1 && grep -q "^DONE 0 1 0" $W/out && [ $(size $M/$T/f.txt) = 0 ]; check $? "free <path>: a placeholder again"
$NCF -c "$CONF" get $T/f.txt $W/back.txt > /dev/null && [ "$(cat $W/back.txt)" = "edited in Nextcloud" ]; check $? "and Nextcloud still has it"
$NB -p download $M/$T/sub > $W/out 2>&1 && [ "$(cat $M/$T/sub/g.txt)" = "deep" ]; check $? "download <folder>: everything in it"
$NB -p download $W/Docs/p.txt > $W/out 2>&1; [ $? != 0 ] && grep -q "isn't in the Nextcloud folder" $W/out; check $? "a path outside the mirror is refused"
echo "from the Finder" > $M/$T/new.txt
$NB -p mirror-sync > /dev/null; $NCF -c "$CONF" ls $T | grep -q "new.txt"; check $? "a file made in the mirror goes up"
echo "later" > $W/l.txt; $NCF -c "$CONF" put $W/l.txt $T/later.txt > /dev/null
$NB -p mirror-sync > /dev/null; [ "$(ftype $M/$T/later.txt)" = NBph ]; check $? "a new file in Nextcloud: a placeholder"
# folders gone from Nextcloud: placeholders just go (no Trash, no delete question), downloaded files to the Trash
$NCF -c "$CONF" mkdir $T/gone > /dev/null; $NCF -c "$CONF" mkdir $T/gone-ph > /dev/null
i=0; while [ $i -lt 22 ]; do i=$((i+1)); echo "n$i" > $W/n.txt
  $NCF -c "$CONF" put $W/n.txt $T/gone/n$i.txt > /dev/null; $NCF -c "$CONF" put $W/n.txt $T/gone-ph/n$i.txt > /dev/null; done
$NB -p mirror-sync > /dev/null && $NB -p download $M/$T/gone/n1.txt > /dev/null
[ "$(ls $M/$T/gone-ph | wc -l | tr -d ' ')" = 22 ] && [ "$(cat $M/$T/gone/n1.txt)" = n1 ]; check $? "(two folders of 22 placeholders, one file downloaded)"
tb=$(ls ~/.Trash 2>/dev/null | grep -c "^gone")
$NCF -c "$CONF" rm $T/gone > /dev/null && $NCF -c "$CONF" rm $T/gone-ph > /dev/null
$NB -p mirror-sync > $W/out 2>&1; check $? "folders deleted in Nextcloud: the pass doesn't wait to ask (placeholders aren't deletes)"
[ ! -e $M/$T/gone ] && [ ! -e $M/$T/gone-ph ]; check $? "both folders are gone from the mirror"
nt=$(ls -td ~/.Trash/gone* 2>/dev/null | head -1)
[ "$(ls ~/.Trash 2>/dev/null | grep -c "^gone")" = $((tb+1)) ] && [ "$(ls "$nt")" = n1.txt ]; check $? "only the downloaded file goes to the Trash (no placeholders with it)"
case "$nt" in "$HOME"/.Trash/gone*) rm -rf "$nt" ;; esac

$NB -p mirror on $W/Moved > /dev/null && [ -f $W/Moved/$T/new.txt ] && [ ! -d $M ]; check $? "mirror on <new place>: moves it, downloads and all"
$NB -p mirror off > /dev/null && $NB mirror | grep -q "^off"; check $? "mirror off"
[ ! -f $W/Moved/$T/later.txt ] && [ ! -L $W/Moved/$T/paired ]; check $? "its placeholders and links go"
[ -f $W/Moved/$T/new.txt ] && [ -f $W/Moved/$T/sub/g.txt ]; check $? "downloaded files stay"
$NCF -c "$CONF" ls $T | grep -q "later.txt" && $NCF -c "$CONF" ls $T | grep -q "f.txt"; check $? "nothing in Nextcloud is touched"
[ -f $D/p.txt ]; check $? "the synced folder's own files are untouched"

$NB -p remove-folder $D > /dev/null
$NB remove > /dev/null
$NCF -c "$CONF" rm $T > /dev/null
case "$W" in /tmp/nbmirror-*) rm -rf "$W" ;; esac
echo "mirrortest: $checks checks, $fails failed"
[ $fails = 0 ]
