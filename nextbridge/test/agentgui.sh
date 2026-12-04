#!/bin/sh
# agentgui: the agent as users get it, in the GUI session (run by ../tools/gui-run, 10.5):
# installed as a LaunchAgent, a 10-minute interval, so only FSEvents (local changes) and the
# "sync" command (Sync Now) can make it sync within seconds. Test account "claude" only.
#   sh test/agentgui.sh <nextbridge> <account.conf> <ncfiles> <cacert.pem>
NB=$1; CONF=$2; NCF=$3; CA=$4
fails=0; checks=0
ok()  { checks=$((checks+1)); echo "  ok   $1"; }
bad() { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
waitfor() { n=0; while [ $n -lt $1 ]; do if eval "$2" > /dev/null 2>&1; then return 0; fi; sleep 1; n=$((n+1)); done; return 1; }
user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "agentgui runs only on the test account \"claude\""; exit 2; }
T=ppc-nb-agentgui-$$; W=/tmp/nbagentgui-$$
mkdir -p $W/support $W/secrets && chmod 700 $W/secrets
export NEXTBRIDGE_SUPPORT_DIR=$W/support NEXTBRIDGE_TEST_SECRETS_DIR=$W/secrets NEXTBRIDGE_INTERVAL=600
export NEXTBRIDGE_AGENT_LABEL=local.ppc.nextbridge-agentgui PPC_TLS_CAFILE=$CA
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > /dev/null
$NCF -c "$CONF" mkdir $T > /dev/null
mkdir -p $W/Mac; $NB -p add-folder $W/Mac $T > /dev/null
$NB install > /dev/null
waitfor 30 "grep -q '<string>idle</string>' $W/support/status.plist"; check $? "launchd started the agent; its first pass is done"
grep -q "FSEvents (changes" ~/Library/Logs/NextBridge.log; check $? "it uses FSEvents (10.5)"
echo "made here" > "$W/Mac/here.txt"
waitfor 20 "$NCF -c '$CONF' ls $T | grep -q 'here.txt'"; check $? "a local change syncs within seconds (FSEvents, not the 10-minute pass)"
echo "made there" > $W/there.txt; $NCF -c "$CONF" put $W/there.txt "$T/there.txt" > /dev/null
$NB sync-now
waitfor 20 "[ -f '$W/Mac/there.txt' ]"; check $? "Sync Now (a distributed notification) brings a server change at once"
$NB pause
waitfor 10 "grep -q '<string>paused</string>' $W/support/status.plist"; check $? "pause reaches the agent at once"
$NB resume
$NB uninstall > /dev/null
sleep 2; ! launchctl list | grep -q local.ppc.nextbridge-agentgui; check $? "uninstall stops it"
$NB remove > /dev/null
$NCF -c "$CONF" rm $T > /dev/null
case "$W" in /tmp/nbagentgui-*) rm -rf "$W" ;; esac
echo "agentgui: $checks checks, $fails failed"
[ $fails = 0 ]
