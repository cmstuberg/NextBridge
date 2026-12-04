/* The home route: at home, NextBridge talks to Nextcloud straight over the home network (e.g. a
 * Nextcloud AIO's Apache on port 11000, which a Cloudflare Tunnel reaches otherwise), and through
 * the server's normal address everywhere else.
 *
 * account.plist keeps "home" (host:port, a private address) and "homeMAC" (the hardware address of
 * that host, learned when the route was set). The route is used only when an unsigned status.php
 * probe answers there AND the host at that address has that hardware address, so another network
 * that happens to use the same address never sees the sign-in (the route is plain HTTP).
 * routeCheck() decides again every two minutes (and for every new session). */
#import "engine.h"
#include <time.h>

static NSString *hostOnly(NSString *hp) {
  NSRange r = [hp rangeOfString:@":"];
  return r.location == NSNotFound ? hp : [hp substringToIndex:r.location];
}

/* the hardware address of a host on this network (from the ARP table), lower case, or nil */
static NSString *macOf(NSString *ip) {
  FILE *p; char line[256]; NSString *m = nil;
  if (![ip length] || [ip rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].location != NSNotFound) return nil;
  if (!(p = popen([[NSString stringWithFormat:@"/usr/sbin/arp -n %@ 2>/dev/null", ip] UTF8String], "r"))) return nil;
  while (fgets(line, sizeof line, p)) {
    char *a = strstr(line, " at "), mac[40];
    if (a && sscanf(a + 4, "%39s", mac) == 1 && strchr(mac, ':')) m = [[NSString stringWithUTF8String:mac] lowercaseString];
  }
  pclose(p);
  return m;
}

static time_t routeAt;
static int routeShown = -1;               /* what the log last said: 0 internet, 1 home */
static int routeUse;                      /* the last decision */
static NSString *routeFor;                /* for this home setting */

void routeCheck(dav_session *s, NSDictionary *acc, BOOL force) {
  NSString *home = [acc objectForKey:@"home"], *mac = [acc objectForKey:@"homeMAC"]; dav_err e; BOOL use = NO;
  if (!s) return;
  memset(&e, 0, sizeof e);
  if (time(NULL) - routeAt < (force ? 10 : 120) && (home == routeFor || [home isEqual:routeFor])) {   /* decided just now */
    if (!force) return;
    dav_session_set_route(s, routeUse ? [home UTF8String] : NULL, &e);
    return;
  }
  routeAt = time(NULL);
  [routeFor release]; routeFor = [home copy];
  if ([home length] && [mac length] && !getenv("NEXTBRIDGE_NO_HOME") &&
      !dav_route_probe(s, [home UTF8String], 2, &e) && [mac isEqual:macOf(hostOnly(home))])
    use = !dav_session_set_route(s, [home UTF8String], &e);   /* (the same route again keeps its cookies) */
  if (!use) dav_session_set_route(s, NULL, &e);
  routeUse = use;
  if ([home length] && routeShown != use) {
    logline(use ? [NSString stringWithFormat:@"connection: home network (%@)", home] : @"connection: through the server's address (not at home)");
    routeShown = use;
  }
}

static int saveAccount(NSDictionary *acc) {
  NSString *p = [supportDir() stringByAppendingPathComponent:@"account.plist"];
  if (![acc writeToFile:p atomically:YES]) { fail("ERROR", @"Couldn't save the account."); return 1; }
  return 0;
}

/* the root folder's fileid, over whatever route s has */
static NSString *rootId(dav_session *s, dav_err *e) {
  dav_entry *v = NULL; int n = 0; NSString *id = nil;
  if (!dav_files_list(s, "", 0, &v, &n, e) && n > 0 && v[0].fileid && *v[0].fileid) id = [NSString stringWithUTF8String:v[0].fileid];
  dav_entries_free(v, n);
  return id;
}

/*   home                status: "off", or "on <host:port> here|away"
 *   home set <host:port> checks it's this Nextcloud, learns the host's hardware address, saves it
 *   home off            forgets it */
int cmdHome(const char *sub, const char *arg) {
  NSDictionary *acc = loadAccount(); NSMutableDictionary *m; dav_session *s; dav_err e; NSString *hp, *mac, *viaNet, *viaHome;
  memset(&e, 0, sizeof e);
  if (!acc) { fail("ERROR", @"NextBridge isn't signed in."); return 1; }
  m = [[acc mutableCopy] autorelease];
  if (!sub) {
    BOOL here;
    hp = [acc objectForKey:@"home"];
    if (![hp length]) { say("off\n"); machine("HOME", @"off"); return 0; }
    if (!(s = sessionFor(acc, &e))) { fail("ERROR", friendly(&e)); return 1; }
    here = dav_session_route(s) != NULL;
    dav_session_free(s);
    say("on %s %s\n", [hp UTF8String], here ? "here" : "away");
    machine("HOME", [NSString stringWithFormat:@"on %@ %@", hp, here ? @"here" : @"away"]);
    return 0;
  }
  if (!strcmp(sub, "off")) {
    [m removeObjectForKey:@"home"]; [m removeObjectForKey:@"homeMAC"];
    if (saveAccount(m)) return 1;
    logline(@"home route: off");
    say("Off: NextBridge always uses the server's address.\n"); machine("HOME", @"off");
    return 0;
  }
  if (strcmp(sub, "set") || !arg) { fail("ERROR", @"usage: home [set <address:port> | off]"); return 1; }
  hp = [NSString stringWithUTF8String:arg];
  [m removeObjectForKey:@"home"]; [m removeObjectForKey:@"homeMAC"];
  if (!(s = sessionFor(m, &e)) || filesReady(s, m, &e)) { fail("ERROR", friendly(&e)); if (s) dav_session_free(s); return 1; }
  if (dav_session_set_route(s, arg, &e)) { fail("ERROR", @"That isn't an address on a home network: use the server's local IP address and port, e.g. 192.168.7.10:11000."); dav_session_free(s); return 1; }
  dav_session_set_route(s, NULL, &e);
  if (dav_route_probe(s, arg, 3, &e)) {
    fail("ERROR", [NSString stringWithFormat:@"Nextcloud didn't answer at %@ (%s). Check the address and port, and that this Mac is on the home network.", hp, e.msg]);
    dav_session_free(s); return 1;
  }
  if (!(mac = macOf(hostOnly(hp)))) {
    fail("ERROR", [NSString stringWithFormat:@"Couldn't identify the computer at %@: it has to be on the same network as this Mac (not behind another router).", hostOnly(hp)]);
    dav_session_free(s); return 1;
  }
  viaNet = rootId(s, &e);
  dav_session_set_route(s, arg, &e);
  viaHome = rootId(s, &e);
  dav_session_free(s);
  if (!viaNet || !viaHome || ![viaNet isEqual:viaHome]) {
    fail("ERROR", [NSString stringWithFormat:@"The Nextcloud at %@ isn't the same as your Nextcloud (it showed different files).", hp]);
    return 1;
  }
  [m setObject:hp forKey:@"home"]; [m setObject:mac forKey:@"homeMAC"];
  if (saveAccount(m)) return 1;
  logline([NSString stringWithFormat:@"home route: %@", hp]);
  say("On: at home NextBridge uses %s.\n", arg); machine("HOME", [NSString stringWithFormat:@"on %@ here", hp]);
  return 0;
}
