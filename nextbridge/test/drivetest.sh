#!/bin/sh
# drivetest: the Nextcloud disk (engine "drive serve"), live, test account "claude" only.
#   sh test/drivetest.sh <nextbridge> <account.conf> <ncfiles>
# Requests with curl (password, paths both ways, the cache, the Mac's own files kept here), then a
# real mount with the Mac's WebDAV client (mount_webdav, read-write) and a file written through it.
NB=$1; CONF=$2; NCF=$3
fails=0; checks=0
ok()  { checks=$((checks+1)); echo "  ok   $1"; }
bad() { checks=$((checks+1)); fails=$((fails+1)); echo "  FAIL $1"; }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
LOG=$HOME/Library/Logs/NextBridge.log
mark() { L0=$(wc -l < $LOG 2>/dev/null || echo 0); }
newlog() { tail -n +$((L0+1)) $LOG; }

user=$(sed -n 's/^user=//p' "$CONF"); url=$(sed -n 's/^url=//p' "$CONF")
[ "$user" = claude ] || { echo "drivetest runs only on the test account \"claude\""; exit 2; }
T=ppc-nb-drive-$$
W=/tmp/nbdrive-$$
mkdir -p $W/support $W/secrets $W/mnt && chmod 700 $W/secrets
export NEXTBRIDGE_SUPPORT_DIR=$W/support NEXTBRIDGE_TEST_SECRETS_DIR=$W/secrets
sed -n 's/^password=//p' "$CONF" | $NB -p add-password "$url" "$user" > /dev/null
$NCF -c "$CONF" mkdir $T > /dev/null; echo hello > $W/h.txt; $NCF -c "$CONF" put $W/h.txt $T/h.txt > /dev/null
stop() { [ -n "$SP" ] && kill $SP 2>/dev/null; SP=; }
serve() {           # serve [env...]: starts it, sets PORT and PW
  rm -f $W/serve.out
  env "$@" $NB -p drive serve 0 > $W/serve.out 2>&1 &
  SP=$!; i=0; while [ $i -lt 40 ] && ! grep -q "^READY" $W/serve.out 2>/dev/null; do sleep 0.25; i=$((i+1)); done
  PORT=$(sed -n 's/^READY \([0-9]*\) .*/\1/p' $W/serve.out); PW=$(sed -n 's/^READY [0-9]* \(.*\)/\1/p' $W/serve.out)
  B=http://127.0.0.1:$PORT/Nextcloud
}
C() { curl -s -u "nb:$PW" "$@"; }

serve X=1
[ -n "$PORT" ] && [ ${#PW} -ge 32 ]; check $? "drive serve: a port and a one-time password"
[ "$(curl -s -o /dev/null -w '%{http_code}' -X PROPFIND $B/)" = 401 ]; check $? "without the password: 401"
[ "$(curl -s -o /dev/null -w '%{http_code}' -u nb:wrong -X PROPFIND $B/)" = 401 ]; check $? "a wrong password: 401"
C -o $W/pf.xml -X PROPFIND -H 'Depth: 1' $B/$T/ && grep -q "<d:href>/Nextcloud/$T/h.txt</d:href>" $W/pf.xml && ! grep -q "remote.php" $W/pf.xml
check $? "PROPFIND: Nextcloud's hrefs come back as /Nextcloud/... paths"
[ "$(C $B/$T/h.txt)" = hello ]; check $? "GET"
mark; [ "$(C $B/$T/h.txt)" = hello ] && newlog | grep -q "GET /Nextcloud/$T/h.txt -> 200 (cached)"; check $? "GET again: from the cache (Nextcloud said it's unchanged)"
echo "changed there" > $W/c.txt; $NCF -c "$CONF" put $W/c.txt $T/h.txt > /dev/null
[ "$(C $B/$T/h.txt)" = "changed there" ]; check $? "changed in Nextcloud: the new version, not the cached one"
[ "$(C -o /dev/null -w '%{http_code}' -T $W/h.txt $B/$T/up.txt)" = 201 ]; check $? "PUT"
[ "$(C -o /dev/null -w '%{http_code}' -X MOVE -H "Destination: http://127.0.0.1:$PORT/Nextcloud/$T/moved.txt" $B/$T/up.txt)" = 201 ] &&
  $NCF -c "$CONF" ls $T | grep -q "moved.txt"; check $? "MOVE (Destination mapped to Nextcloud)"
[ "$(C -o /dev/null -w '%{http_code}' -X LOCK -A 'WebDAVFS/1.8 (01808000) Darwin/9.8.0 (Power Macintosh)' -H 'Content-Type: text/xml' \
     --data '<?xml version="1.0" encoding="utf-8"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype><D:owner>t</D:owner></D:lockinfo>' \
     $B/$T/moved.txt)" = 200 ]; check $? "LOCK as the Mac's WebDAV client (Nextcloud's fake lock: read-write mounts)"
[ "$(C -o /dev/null -w '%{http_code}' -X DELETE $B/$T/moved.txt)" = 204 ]; check $? "DELETE"
# the Mac's own files
[ "$(C -o /dev/null -w '%{http_code}' -T $W/h.txt $B/$T/._h.txt)" = 201 ] && [ "$(C $B/$T/._h.txt)" = hello ]; check $? "a ._ file is stored and read back"
! $NCF -c "$CONF" ls $T | grep -q "\._h.txt" && [ -f $W/support/DriveLocal/$T/._h.txt ]; check $? "on this Mac only, never in Nextcloud"
[ "$(C -o /dev/null -w '%{http_code}' -X PROPFIND $B/.DS_Store)" = 404 ] && [ "$(C -o /dev/null -w '%{http_code}' -X PROPFIND $B/mach_kernel)" = 404 ]
check $? "the Mac's lookups (.DS_Store, mach_kernel) answered here"
C -o /dev/null -X MKCOL $B/$T/d1/; C -o /dev/null -T $W/h.txt $B/$T/d1/a.txt; C -o /dev/null -T $W/h.txt $B/$T/d1/._a.txt
C -o /dev/null -X MOVE -H "Destination: http://127.0.0.1:$PORT/Nextcloud/$T/d2/" $B/$T/d1/
[ "$(C $B/$T/d2/._a.txt)" = hello ] && [ "$(C -o /dev/null -w '%{http_code}' $B/$T/d1/._a.txt)" = 404 ]; check $? "a folder moved: its ._ files go along"
C -o /dev/null -X DELETE $B/$T/d2/
[ ! -e $W/support/DriveLocal/$T/d2 ]; check $? "a folder deleted: its ._ files go too"
stop

# a real mount (the Mac's WebDAV client; the password check is off for mount_webdav here)
serve NEXTBRIDGE_DRIVE_NOAUTH=1
mount_webdav -S -v Nextcloud http://127.0.0.1:$PORT/Nextcloud/ $W/mnt; check $? "mount_webdav mounts it"
mount | grep -q "127.0.0.1:$PORT/Nextcloud/ on .* (webdav" && ! mount | grep "127.0.0.1:$PORT/Nextcloud/" | grep -q read-only; check $? "read-write"
[ "$(cat $W/mnt/$T/h.txt)" = "changed there" ]; check $? "files read through it"
echo "through the mount" > $W/mnt/$T/m.txt && xattr -w com.example.nb v $W/mnt/$T/m.txt && mv $W/mnt/$T/m.txt $W/mnt/$T/m2.txt
check $? "write, an extended attribute, rename"
[ "$(xattr -p com.example.nb $W/mnt/$T/m2.txt)" = v ]; check $? "the attribute follows the rename"
dd if=/dev/urandom of=$W/big bs=1048576 count=12 2>/dev/null; cp $W/big $W/mnt/$T/big.bin
umount $W/mnt && mount_webdav -S -v Nextcloud http://127.0.0.1:$PORT/Nextcloud/ $W/mnt && cmp -s $W/big $W/mnt/$T/big.bin; check $? "12 MB written, read back the same after remounting"
umount $W/mnt; check $? "unmounts"
$NCF -c "$CONF" get $T/m2.txt $W/back.txt > /dev/null && [ "$(cat $W/back.txt)" = "through the mount" ] &&
  ! $NCF -c "$CONF" ls $T | grep -q "\._"; check $? "Nextcloud has the files (and no ._ files)"
# the app goes away: the engine takes its disk off and stops
mount_webdav -S -v Nextcloud http://127.0.0.1:$PORT/Nextcloud/ $W/mnt
sh -c "env NEXTBRIDGE_DRIVE_NOAUTH=1 $NB -p drive serve 0 > $W/orphan.out 2>&1 & echo \$! > $W/orphan.pid; sleep 6" &   # (its "app": gone after 6 s)
i=0; while [ $i -lt 40 ] && ! grep -q "^READY" $W/orphan.out 2>/dev/null; do sleep 0.25; i=$((i+1)); done
OP=$(sed -n 's/^READY \([0-9]*\) .*/\1/p' $W/orphan.out); mkdir -p $W/mnt2
mount_webdav -S -v Nextcloud http://127.0.0.1:$OP/Nextcloud/ $W/mnt2 && mount | grep -q "127.0.0.1:$OP/"; was=$?
i=0; while [ $i -lt 30 ] && mount | grep -q "127.0.0.1:$OP/"; do sleep 0.5; i=$((i+1)); done
[ $was = 0 ] && ! mount | grep -q "127.0.0.1:$OP/" && ! kill -0 $(cat $W/orphan.pid) 2>/dev/null; check $? "an engine whose app is gone unmounts its disk and stops"
umount $W/mnt 2>/dev/null
stop

$NB remove > /dev/null
$NCF -c "$CONF" rm $T > /dev/null
case "$W" in /tmp/nbdrive-*) rm -rf "$W" ;; esac
echo "drivetest: $checks checks, $fails failed"
[ $fails = 0 ]
