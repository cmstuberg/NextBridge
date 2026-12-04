#!/bin/sh
# agenttest: the synced folders and the background agent, live (test account "claude" only).
#   sh test/agenttest.sh <nextbridge> <account.conf> <ncfiles>
# The agent runs as `nextbridge run` in the background with a 4-second interval (over ssh there's
# no login session for launchd or distributed notifications, so this is the 10.4 way: it notices
# changes by its passes). A temporary server folder and /tmp only.
NB=$1; CONF=$2; NCF=$3
fails=0; checks=0
ok()  { checks=$((checks+1)); echo "  ok   $1"; }
bad() { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
# wait up to $1 seconds for the command in $2 to succeed
waitfor() { n=0; while [ $n -lt $1 ]; do if eval "$2" > /dev/null 2>&1; then return 0; fi; sleep 1; n=$((n+1)); done; return 1; }

user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "agenttest runs only on the test account \"claude\""; exit 2; }
T=ppc-nb-agent-$$
W=/tmp/nbagent-$$
mkdir -p $W/support $W/secrets && chmod 700 $W/secrets
export NEXTBRIDGE_SUPPORT_DIR=$W/support NEXTBRIDGE_TEST_SECRETS_DIR=$W/secrets NEXTBRIDGE_INTERVAL=4
export NEXTBRIDGE_AGENT_LABEL=local.ppc.nextbridge-agenttest
ST=$W/support/status.plist
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > /dev/null
$NCF -c "$CONF" mkdir $T > /dev/null && $NCF -c "$CONF" mkdir $T/sub > /dev/null
echo "seed" > $W/seed.txt; $NCF -c "$CONF" put $W/seed.txt $T/seed.txt > /dev/null

L=$W/Docs                                   # the folder on "this Mac", with a file of its own
mkdir -p $L; echo "from the Mac" > $L/mac.txt
$NB list-remote "" > $W/lr; grep -q "<string>$T</string>" $W/lr; check $? "list-remote: the server's folders, the test folder among them"
$NB list-remote $T | grep -A1 "<key>size</key>" > /dev/null; check $? "list-remote <folder>: with sizes"
$NB -p add-folder $L $T > $W/out 2>&1 && $NB folders | grep -q "<string>$L</string>"; check $? "add-folder <Mac folder> <Nextcloud folder>"
mkdir -p $L/inner $W/Other
$NB -p add-folder $L/inner x-$$ > $W/out 2>&1; [ $? != 0 ] && grep -q "already synced" $W/out; check $? "a Mac folder inside a synced one is refused"
$NB -p add-folder $W/Other $T/sub > $W/out 2>&1; [ $? != 0 ] && grep -q "already synced" $W/out; check $? "a Nextcloud folder inside a synced one is refused"
$NB -p add-folder $HOME > $W/out 2>&1; [ $? != 0 ] && grep -q "too much" $W/out; check $? "the whole home folder is refused"
$NB -p add-folder $W/no-such > $W/out 2>&1; [ $? != 0 ] && grep -q "no folder" $W/out; check $? "a Mac folder that isn't there is refused"
A=$W/ppc-nb-auto-$$; mkdir -p $A
$NB -p add-folder $A > /dev/null && $NCF -c "$CONF" ls ppc-nb-auto-$$ > /dev/null 2>&1; check $? "without a Nextcloud name: the same name, made at the top"
$NB -p remove-folder $A > /dev/null && $NCF -c "$CONF" rm ppc-nb-auto-$$ > /dev/null

$NB run > $W/agent.out 2>&1 &
AP=$!
waitfor 20 "[ -f $L/seed.txt ]"; check $? "the agent's first pass brings the server's file into the Mac folder"
waitfor 20 "$NCF -c '$CONF' ls $T | grep -q 'mac.txt'"; check $? "and the Mac folder's own file goes up (the two merge)"
$NB run 2>&1 | grep -q "already running"; check $? "a second agent doesn't start"
waitfor 10 "grep -q '<string>idle</string>' $ST"; check $? "status: idle"
grep -q "<key>lastSync</key>" $ST; check $? "status: the folder's last sync"
grep -q "<string>Sync finished</string>" $ST; check $? "status: a \"Sync finished\" event"

echo "made here" > "$L/here.txt"
waitfor 20 "$NCF -c '$CONF' ls $T | grep -q 'here.txt'"; check $? "a file made here goes up by itself"
echo "made there" > $W/there.txt; $NCF -c "$CONF" put $W/there.txt "$T/sub/there.txt" > /dev/null
waitfor 20 "[ -f '$L/sub/there.txt' ]"; check $? "a file made there comes down by itself"
grep -q "sub/there.txt" $ST; check $? "status: in the recent changes"

$NB -p set-mode $L send > /dev/null && $NB folders | grep -q "<string>send</string>"; check $? "set-mode send"
rm "$L/here.txt"; sleep 12
$NCF -c "$CONF" ls $T | grep -q 'here.txt'; check $? "send only: deleted on the Mac, Nextcloud keeps it"
[ ! -f "$L/here.txt" ]; check $? "and it doesn't come back down"
$NB -p set-mode $L two-way > /dev/null; check $? "set-mode two-way"
$NB pause
waitfor 10 "grep -q '<string>paused</string>' $ST"; check $? "pause: status paused"
echo "while paused" > "$L/paused.txt"; sleep 10
! $NCF -c "$CONF" ls $T | grep -q 'paused.txt'; check $? "nothing syncs while paused"
$NB resume
waitfor 20 "$NCF -c '$CONF' ls $T | grep -q 'paused.txt'"; check $? "resume: it goes up"

mkdir "$L/many"; i=0; while [ $i -lt 30 ]; do echo $i > "$L/many/$i.txt"; i=$((i+1)); done
waitfor 40 "[ \$($NCF -c '$CONF' ls $T/many | grep -c '\.txt') = 30 ]"; check $? "30 files up"
rm -r "$L/many"
waitfor 20 "grep -A1 pendingDeletes $ST | grep -q '<integer>30</integer>'"; check $? "deleting them all here: 30 deletes waiting"
grep -q "<string>Deletes waiting</string>" $ST; check $? "status: a \"Deletes waiting\" event"
[ $($NCF -c "$CONF" ls $T/many | grep -c '\.txt') = 30 ]; check $? "nothing deleted on the server"
$NB restore-deletes $T
waitfor 30 "[ -f '$L/many/29.txt' ]"; check $? "\"put them back\": they come back here"
waitfor 20 "! grep -q pendingDeletes $ST"; check $? "and nothing waits any more"
rm -r "$L/many"
waitfor 20 "grep -q pendingDeletes $ST"
$NB allow-deletes $T
waitfor 30 "! $NCF -c '$CONF' ls $T | grep -q 'many'"; check $? "\"delete them\": gone on the server too"

$NB -p remove-folder $L > /dev/null; check $? "remove-folder (by its Mac folder)"
waitfor 10 "! grep -q '<key>$T</key>' $ST"; check $? "status: the folder is gone from it"
[ -f "$L/here.txt" ]; check $? "the files here stay"
echo "after" > "$L/after.txt"; sleep 8
! $NCF -c "$CONF" ls $T | grep -q 'after.txt'; check $? "and don't sync any more"

$NB -p add-folder $L $T > /dev/null
rm -r $L
waitfor 20 "grep -q \"isn't on this Mac any more\" $ST"; check $? "a synced Mac folder that's gone: reported, not recreated"
[ ! -d $L ]; check $? "(and not made again)"

kill $AP; wait $AP 2> /dev/null
$NB install > /dev/null 2>&1
P=$HOME/Library/LaunchAgents/local.ppc.nextbridge-agenttest.plist
[ -f $P ] && grep -q "<string>run</string>" $P && grep -q NEXTBRIDGE_SUPPORT_DIR $P; check $? "install: a LaunchAgent plist (run, with the test's settings)"
$NB uninstall > /dev/null 2>&1; [ ! -f $P ]; check $? "uninstall: gone"

$NB remove > /dev/null
$NCF -c "$CONF" rm $T > /dev/null
case "$W" in /tmp/nbagent-*) rm -rf "$W" ;; esac
echo "agenttest: $checks checks, $fails failed"
[ $fails = 0 ]
