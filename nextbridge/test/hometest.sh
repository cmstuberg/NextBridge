#!/bin/sh
# hometest: the home route (Nextcloud straight over the home network), live, test account "claude" only.
#   sh test/hometest.sh <nextbridge> <account.conf> <ncfiles> <home.txt>
# home.txt (kept outside the repo, mode 600) holds the home address, e.g. 192.168.7.10:11000. Run
# on a Mac on that network. Without it the test says so and passes nothing.
NB=$1; CONF=$2; NCF=$3; HOMEF=$4
fails=0; checks=0
ok()  { checks=$((checks+1)); echo "  ok   $1"; }
bad() { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
LOG=$HOME/Library/Logs/NextBridge.log
newlog() { tail -n +$((L0+1)) $LOG; }                       # log lines since the mark
mark() { L0=$(wc -l < $LOG 2>/dev/null || echo 0); }

user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "hometest runs only on the test account \"claude\""; exit 2; }
H=$(head -1 "$HOMEF" 2>/dev/null)
[ -n "$H" ] || { echo "hometest: no home address in $HOMEF (skipped)"; exit 0; }
HIP=${H%%:*}
T=ppc-nb-home-$$
W=/tmp/nbhome-$$
mkdir -p $W/support $W/secrets $W/up && chmod 700 $W/secrets
export NEXTBRIDGE_SUPPORT_DIR=$W/support NEXTBRIDGE_TEST_SECRETS_DIR=$W/secrets
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > /dev/null
A=$W/support/account.plist

[ "$($NB home)" = off ]; check $? "home: off to begin with"
$NB -p home set 8.8.8.8:80 > $W/out 2>&1; [ $? != 0 ] && grep -q "home network" $W/out; check $? "a public address is refused"
$NB -p home set 10.255.255.1:11000 > $W/out 2>&1; [ $? != 0 ] && grep -q "didn't answer" $W/out; check $? "an address where no Nextcloud answers is refused"
! grep -q "<key>home</key>" $A; check $? "(and nothing is saved)"
$NB -p home set $H > $W/out 2>&1; check $? "home set <the home address>: it's this Nextcloud"
grep -q "<string>$H</string>" $A && /usr/libexec/PlistBuddy -c "Print :homeMAC" $A | grep -q ":"; check $? "saved with the server's hardware address"
[ "$($NB home)" = "on $H here" ]; check $? "home: on, here"
$NB status | grep -q "<string>$H</string>"; check $? "status shows it"

# a real transfer over it
dd if=/dev/urandom of=$W/up/big.bin bs=1048576 count=20 2>/dev/null; echo "small" > $W/up/s.txt
$NCF -c "$CONF" mkdir $T > /dev/null
mark; s=$(date +%s)
$NB -p sync -s $W/st $W/up $T > /dev/null; check $? "a sync over the home route"
e=$(date +%s); echo "       (20 MB up in $((e-s)) s)"
mine() { newlog | grep -E "$T|/dav/uploads/"; }               # (this test's requests only)
mine | grep -q "PUT .*http://$HIP" && ! mine | grep -E "PUT|PROPFIND|MOVE|MKCOL" | grep -q "https://"; check $? "every request went over the home network (log)"
[ $((e-s)) -lt 30 ]; check $? "fast (under 30 s for 20 MB; through the internet it's minutes)"
$NCF -c "$CONF" get $T/big.bin $W/back.bin > /dev/null && cmp -s $W/up/big.bin $W/back.bin; check $? "Nextcloud has the same bytes (read back through the server's address)"
! newlog | grep -q "$HIP" || ! newlog | grep "$HIP" | grep -qi "authorization\|password"; check $? "(the log never shows credentials)"
echo "changed there" > $W/c.txt; $NCF -c "$CONF" put $W/c.txt $T/s.txt > /dev/null
mark; $NB -p sync -s $W/st $W/up $T > /dev/null && [ "$(cat $W/up/s.txt)" = "changed there" ]; check $? "a change in Nextcloud comes down over it"
ms=$(mine | grep "http://$HIP" | sed -n 's/.* \([0-9]*\) ms$/\1/p' | tr '\n' ' ')
echo "       (its requests: $ms ms)"
last=$(echo $ms | awk '{print $NF}'); first=$(echo $ms | awk '{print $1}')
[ -n "$last" ] && [ "$last" -lt 600 ] && [ "$last" -lt "$first" ]; check $? "after the first request the rest are quick (the server's session cookie is kept)"

# not at home: the wrong hardware at that address, or no answer
/usr/libexec/PlistBuddy -c "Set :homeMAC 0:0:0:0:0:1" $A
[ "$($NB home)" = "on $H away" ]; check $? "a different computer at that address: not used"
mark; $NB -p list-remote $T > /dev/null; check $? "and NextBridge works through the server's address"
newlog | grep "PROPFIND" | grep -q "https://" && ! newlog | grep "PROPFIND" | grep -q "http://$HIP"; check $? "(no signed request went to the home address)"
mac=$(arp -n $HIP | sed -n 's/.* at \([0-9a-f:]*\) .*/\1/p')
/usr/libexec/PlistBuddy -c "Set :homeMAC $mac" $A
[ "$(NEXTBRIDGE_NO_HOME=1 $NB home)" = "on $H away" ]; check $? "(NEXTBRIDGE_NO_HOME: away)"
[ "$($NB home)" = "on $H here" ]; check $? "the right one again: used"

$NB -p home off > /dev/null && [ "$($NB home)" = off ] && ! grep -q "homeMAC" $A; check $? "home off: forgotten"
mark; $NB -p list-remote $T > /dev/null && ! newlog | grep -q "http://$HIP"; check $? "and nothing goes to the home address"

$NB remove > /dev/null
$NCF -c "$CONF" rm $T > /dev/null
case "$W" in /tmp/nbhome-*) rm -rf "$W" ;; esac
echo "hometest: $checks checks, $fails failed"
[ $fails = 0 ]
