/* What the nextbridge engine's files share (main.m: output, log, account, sessions;
 * agent.m: the synced folders and the background agent). */
#import <Foundation/Foundation.h>
#include "ppcdav.h"
#include "sync.h"

extern int verbose;
extern FILE *porc;                     /* -p: machine lines go here */
void machine(const char *key, NSString *value);
void say(const char *fmt, ...);
void logline(NSString *msg);
void davlog(void *ctx, const char *line);
void fail(const char *key, NSString *msg);
NSString *supportDir(void);
NSDictionary *loadAccount(void);
dav_session *sessionFor(NSDictionary *acc, dav_err *e);
int filesReady(dav_session *s, NSDictionary *acc, dav_err *e);
NSString *friendly(const dav_err *e);

/* agent.m */
int cmdFolders(void);
int cmdAddFolder(const char *local, const char *remote);
int cmdRemoveFolder(const char *key);
int cmdMkdir(const char *path);
int cmdSetMode(const char *key, const char *mode);
int cmdMirror(const char *onoff, const char *where);
int cmdOnDemand(const char *path, int action);
int cmdMirrorSync(void);
int cmdListRemote(const char *path);
int cmdPause(int on);
int cmdSyncNow(void);
int cmdDeletes(const char *remote, int restore);
int cmdInstall(const char *argv0);
int cmdUninstall(void);
int cmdRun(void);

/* home.m */
void routeCheck(dav_session *s, NSDictionary *acc, BOOL force);   /* home network or not: every 2 min (or now) */
int cmdHome(const char *sub, const char *arg);

/* drive.m */
int cmdDrive(const char *sub, const char *port, const char *cacheMB);

/* serve.m */
int cmdServe(void);
NSString *agentStatusPath(void);
