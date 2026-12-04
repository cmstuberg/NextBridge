/* libppcdav: CalDAV / CardDAV client library for PowerPC Mac OS X 10.4+ (board e55).
 *
 * Plain C on the bundled TLS stack (OpenSSL 3 + curl, mk/tls.mk) and expat (mk/expat.mk).
 * Only this library talks to servers; the bridge (proxy and sync modes) and any future app
 * share it.
 *
 *   dav_auth *a = dav_auth_password_new("user", "app-password");
 *   dav_session *s = dav_session_new("https://cloud.example.org", a, &err);
 *   dav_discover(s, DAV_CALDAV, &err);
 *   dav_list_collections(s, DAV_CALDAV, &cols, &n, &err);
 *
 * Every URL the library hands back is absolute (https://host/path), because servers may keep
 * a user's data on other hosts than the one signed in to (iCloud: pNN-caldav.icloud.com).
 * Functions return 0 on success or a DAV_E* code, with details in *err (which may be NULL).
 * Nothing here is thread-safe per session; use one session per thread. */
#ifndef PPCDAV_H
#define PPCDAV_H

#include <stddef.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PPCDAV_VERSION "0.4"

enum {
  DAV_OK = 0,
  DAV_ENOMEM,        /* out of memory */
  DAV_EARG,          /* bad argument */
  DAV_ENET,          /* could not reach the server (DNS, TCP, TLS, timeout) */
  DAV_EAUTH,         /* 401/403: sign-in rejected; the app should ask the user to sign in again */
  DAV_ENOTFOUND,     /* 404 / 410 */
  DAV_ECONFLICT,     /* 412: someone else changed it first (etag mismatch), or it already exists */
  DAV_EHTTP,         /* other unexpected HTTP status (err->http has it) */
  DAV_EPARSE,        /* the server sent something we could not parse */
  DAV_EDISCOVER,     /* could not find the principal or home collection */
  DAV_EUNSUPPORTED,  /* the server lacks something required */
  DAV_EIO,           /* local file error */
  DAV_ECANCELED,     /* stopped by a progress callback */
  DAV_EBUSY          /* 429: the server asks to slow down (Nextcloud limits e.g. new share links) */
};

typedef struct dav_err {
  int code;          /* DAV_E* */
  long http;         /* HTTP status when there was one, else 0 */
  char msg[256];
} dav_err;

const char *dav_strerror(int code);

/* ---- Sign-in modules ------------------------------------------------------------------
 * Every method has the same five steps, so a new method is a new module, not a change to
 * sync code:
 *   start    what to show the user (a URL to open on another device, a short code), if anything
 *   wait     poll once for the result of start; sets *done when signed in
 *   sign     the Authorization header for one request
 *   refresh  renew short-lived credentials (no-op for app passwords)
 *   signout  revoke on the server where the method allows it, and forget locally
 * Secrets never leave the module except through dav_auth_secret(), for the app to store in
 * the Keychain. The library never writes them to files or logs. */
typedef struct dav_auth dav_auth;

typedef struct dav_prompt {
  char url[1024];    /* open this in a browser (any device); empty if nothing to open */
  char code[64];     /* a short code to type there; empty if none */
  char url_complete[1024]; /* the same page with the code filled in (for a QR code); may be empty */
  int poll_seconds;  /* how often to call wait() */
  int expires_in;    /* seconds until start() must be redone; 0 = no limit */
} dav_prompt;

/* A typical sign-in, on a background thread or a timer:
 *   dav_auth_start(a, &p, &err);                 show p.url (and p.code) to the user
 *   do { sleep(dav_auth_poll_seconds(a)); rc = dav_auth_wait(a, &done, &err); }
 *   while (!rc && !done);                        rc != 0: show err.msg, offer to start again
 *   keychain_store(dav_auth_user(a), dav_auth_secret(a));
 * wait() never blocks longer than one HTTP request, and polls the server at most once per
 * dav_auth_poll_seconds() however often it is called. */
int  dav_auth_start(dav_auth *a, dav_prompt *out, dav_err *err);
int  dav_auth_wait(dav_auth *a, int *done, dav_err *err);
int  dav_auth_refresh(dav_auth *a, dav_err *err);
int  dav_auth_signout(dav_auth *a, dav_err *err);
int  dav_auth_poll_seconds(const dav_auth *a);        /* current poll interval (servers may slow it) */
const char *dav_auth_method(const dav_auth *a);       /* "password", "nextcloud", "oauth" */
const char *dav_auth_user(const dav_auth *a);         /* login name, if known */
/* The server to sync with, when the sign-in tells us (Nextcloud Login Flow); else "". */
const char *dav_auth_server(const dav_auth *a);
/* The secret to keep in the Keychain (app password or refresh token); NULL until signed in,
 * and NULL for an OAuth provider that gives no refresh token (sign in again each launch). */
const char *dav_auth_secret(const dav_auth *a);
/* Sign-in requests (start, wait, refresh, signout) go out with this User-Agent and log
 * one line each through fn, like dav_session_set_log; never secrets. */
void dav_auth_set_log(dav_auth *a, void (*fn)(void *ctx, const char *line), void *ctx);
void dav_auth_set_user_agent(dav_auth *a, const char *ua);
/* Called whenever dav_auth_secret() changes: signed in, refresh token rotated, or cleared
 * (revoked or expired: NULL). Store it in the Keychain from here; on NULL, ask the user to
 * sign in again. Called on the thread that made the request. */
void dav_auth_set_on_change(dav_auth *a, void (*fn)(void *ctx, dav_auth *a), void *ctx);
void dav_auth_free(dav_auth *a);

/* App password (iCloud app-specific password, Nextcloud app password, any Basic-auth server).
 * start/wait report done at once; signout only forgets it locally (revoke it on the website). */
dav_auth *dav_auth_password_new(const char *user, const char *password);

/* Nextcloud Login Flow v2. server: the Nextcloud address as the user typed it
 * ("cloud.example.org", "https://host/nextcloud"). start() gives a link to open in any
 * browser (a phone is fine); the user signs in there (2FA and SSO happen in that browser) and
 * grants access; wait() then receives an app password made for this Mac. Links last 20 min.
 * dav_auth_server() then gives the server URL to pass to dav_session_new().
 * signout revokes the app password on the server. */
dav_auth *dav_auth_nextcloud_new(const char *server);
/* The same, already signed in (user and app password from the Keychain), so that signout
 * can still revoke it. */
dav_auth *dav_auth_nextcloud_restore(const char *server, const char *user, const char *app_password);

/* OAuth 2.0 device authorization grant (RFC 8628), with Bearer tokens (RFC 6750).
 * Give either issuer (endpoints are read from its OpenID Connect / RFC 8414 metadata) or the
 * endpoints. All must be https. start() gives a web address and a short code to type there;
 * wait() receives the tokens. Access tokens are refreshed before they expire, and once more
 * when a server answers 401. signout revokes the refresh token where the provider offers
 * RFC 7009 revocation. */
typedef struct dav_oauth_config {
  const char *issuer;            /* e.g. "https://login.example.org/realms/home"; or NULL */
  const char *device_endpoint;   /* used when issuer is NULL */
  const char *token_endpoint;    /* used when issuer is NULL */
  const char *revoke_endpoint;   /* optional */
  const char *client_id;         /* required */
  const char *client_secret;     /* NULL for a public client (the usual case) */
  const char *scope;             /* e.g. "openid offline_access"; may be NULL */
} dav_oauth_config;
/* refresh_token: from the Keychain to resume a sign-in, or NULL to sign in. */
dav_auth *dav_auth_oauth_new(const dav_oauth_config *cfg, const char *refresh_token);

/* ---- Sessions ------------------------------------------------------------------------ */
typedef struct dav_session dav_session;

/* url: the server as the user typed it ("cloud.example.org", "https://host/remote.php/dav",
 * "https://caldav.icloud.com"). https only. The session takes ownership of auth (it frees it);
 * the app may keep using that pointer (e.g. dav_auth_signout, dav_auth_secret after a token
 * rotated) until dav_session_free. */
dav_session *dav_session_new(const char *url, dav_auth *auth, dav_err *err);
void dav_session_free(dav_session *s);
/* One line per request (method, URL, status, bytes, ms); never credentials or bodies. */
void dav_session_set_log(dav_session *s, void (*fn)(void *ctx, const char *line), void *ctx);
void dav_session_set_timeout(dav_session *s, int seconds);   /* default 60 */
/* Keep the server's session cookies between requests (in memory only; off by default).
 * Nextcloud then skips re-checking the app password: ~4x faster per request on the test server
 * (0.77 s -> 0.18 s). But it also treats such requests like a browser session, with web limits
 * (MKCALENDAR got "Calendar limit reached"), so CalDAV/CardDAV sync leaves it off; the files
 * layer turns it on (dav_files_discover, dav_files_set_root). */
void dav_session_set_cookies(dav_session *s, int on);
/* The User-Agent the server sees (default "libppcdav/<ver> (Mac OS X <ver>; PowerPC)"). */
void dav_session_set_user_agent(dav_session *s, const char *ua);
/* Home route: signed requests to the session's server go to http://<hostport> instead (e.g. a
 * Nextcloud AIO's Apache on port 11000, which a Cloudflare Tunnel otherwise reaches), carrying the
 * server's own name as Host, so the server treats them as usual. Plain HTTP: only private IPv4
 * addresses are accepted (10/8, 172.16/12, 192.168/16), with an optional :port. Redirects are never
 * followed over it. NULL turns it off. Requests to any other host are untouched. */
int  dav_session_set_route(dav_session *s, const char *hostport, dav_err *err);
const char *dav_session_route(const dav_session *s);   /* NULL when off */
/* Is <hostport> this session's server? One unsigned GET of status.php over the route (no
 * credentials sent), giving up after timeout seconds: 0 when a Nextcloud answers, installed and
 * not in maintenance mode. */
int  dav_route_probe(dav_session *s, const char *hostport, int timeout, dav_err *err);
/* The server's session cookies (with dav_session_set_cookies on), kept by the library itself for
 * requests to the session's server: read them (malloc'd "a=1; b=2", or NULL) and give them to
 * another session of the same account, so its first request skips the password check too. */
char *dav_session_cookies(const dav_session *s);
void dav_session_set_session_cookies(dav_session *s, const char *jar);

/* ---- Pass-through (a local WebDAV server in front of a session, e.g. NextBridge's drive) ---- */
typedef struct dav_raw_resp {
  long status;
  char *headers;          /* the reply's header lines ("Name: value\r\n" ..., status lines included) */
  char *body;             /* the reply body when it didn't go to `out` (errors, PROPFIND, ...) */
  size_t blen;
  long long written;      /* bytes written to `out` */
} dav_raw_resp;
/* One signed request to the session's server (over the home route when set). url: absolute, on
 * the server. headers: extra "Name: value" lines, NULL-terminated (never Host or Authorization; a
 * "User-Agent:" line replaces the session's). The body comes from `in` (in_len bytes from its
 * start) or from body/blen (NULL: none). A 2xx reply body goes to `out` when given (bytes as
 * stored, no content decoding), otherwise into resp->body. Returns 0 when a reply came (any
 * status), DAV_ENET etc. when none did. */
int  dav_raw(dav_session *s, const char *method, const char *url, const char *const *headers,
             FILE *in, long long in_len, const char *body, size_t blen, FILE *out,
             dav_raw_resp *resp, dav_err *err);
void dav_raw_free(dav_raw_resp *r);
/* The same, streamed: the request body comes from in_fn as the server takes it (in_len bytes, or
 * -1 when unknown: chunked), and a 2xx reply arrives through head_fn (status and headers, once,
 * before the first byte) and out_fn (the body as it comes). A callback returning (size_t)-1 /
 * nonzero stops the transfer (DAV_EIO, st->stopped set). Other replies land in resp->body. */
typedef struct dav_raw_stream {
  long long in_len;
  size_t (*in_fn)(void *ctx, char *buf, size_t n);          /* NULL: body/blen (or none) */
  int (*head_fn)(void *ctx, long status, const char *headers);
  int (*out_fn)(void *ctx, const char *p, size_t n);        /* NULL: the reply body into resp->body */
  void *ctx;
  int headed, stopped;                                        /* filled in */
} dav_raw_stream;
int  dav_raw_streamed(dav_session *s, const char *method, const char *url, const char *const *headers,
                      const char *body, size_t blen, dav_raw_stream *st, dav_raw_resp *resp, dav_err *err);

/* ---- Discovery ----------------------------------------------------------------------- */
typedef enum { DAV_CALDAV = 1, DAV_CARDDAV = 2 } dav_kind;

/* Finds the principal and the calendar or address-book home: RFC 6764 (.well-known), then
 * the URL itself, then "/". Call once per kind. Also records the server's DAV capabilities. */
int dav_discover(dav_session *s, dav_kind kind, dav_err *err);
const char *dav_principal(const dav_session *s, dav_kind kind);
const char *dav_home(const dav_session *s, dav_kind kind);
/* Use a home found by an earlier dav_discover (saved by the app), skipping discovery. */
int dav_set_home(dav_session *s, dav_kind kind, const char *home);
/* The server's DAV: header (from OPTIONS on the home), e.g. "1, 3, access-control, calendar-access". */
const char *dav_capabilities(const dav_session *s, dav_kind kind);

enum { DAV_COMP_VEVENT = 1, DAV_COMP_VTODO = 2, DAV_COMP_VJOURNAL = 4 };

typedef struct dav_collection {
  char *href;        /* absolute URL, ends with "/" */
  char *name;        /* display name (may be empty) */
  char *color;       /* "#rrggbb[aa]" or empty */
  char *ctag;        /* changes whenever anything inside changes (may be empty) */
  char *sync_token;  /* RFC 6578 token if the server supports sync-collection, else empty */
  dav_kind kind;
  unsigned comps;    /* DAV_COMP_* for calendars (0 = not stated, treat as events) */
  int read_only;
} dav_collection;

/* The calendars or address books in the home (after dav_discover). */
int  dav_list_collections(dav_session *s, dav_kind kind, dav_collection **out, int *n, dav_err *err);
void dav_collections_free(dav_collection *v, int n);

/* Create or remove a calendar (MKCALENDAR) or address book (extended MKCOL). href: absolute,
 * normally dav_home() + a name + "/". Removing deletes everything in it. */
int dav_make_collection(dav_session *s, dav_kind kind, const char *href, const char *name, dav_err *err);
int dav_remove_collection(dav_session *s, const char *href, dav_err *err);

/* ---- What changed ---------------------------------------------------------------------
 * dav_changes_since asks for everything that changed in a collection since `token` (from a
 * previous call; NULL or "" for the first sync). It uses RFC 6578 sync-collection and
 * follows truncated replies. If the server has forgotten the token, or has no
 * sync-collection, it lists every member instead and sets `full`: then anything you hold
 * that isn't listed is gone. Store `token` only once you have applied all the changes. */
typedef struct dav_change {
  char *href;        /* absolute URL of the member */
  char *etag;        /* its etag now ("" when deleted) */
  int deleted;
} dav_change;

typedef struct dav_changes {
  dav_change *v;
  int n;
  char *token;       /* pass to the next call ("" if the server has no sync tokens) */
  int full;          /* 1 = a complete listing, not a delta */
} dav_changes;

int  dav_changes_since(dav_session *s, const char *collection, const char *token, dav_changes *out, dav_err *err);
void dav_changes_free(dav_changes *c);

/* ---- Reading and writing members ------------------------------------------------------ */
typedef struct dav_object {
  char *href;        /* absolute */
  char *etag;
  char *data;        /* iCalendar or vCard text, NUL-terminated */
  size_t len;
} dav_object;

/* Fetch many members at once (calendar-multiget / addressbook-multiget, in batches).
 * Members that are gone by now are left out of *out; *nout says how many came back. */
int  dav_fetch(dav_session *s, dav_kind kind, const char *collection, const char *const *hrefs, int n,
               dav_object **out, int *nout, dav_err *err);
void dav_objects_free(dav_object *v, int n);

/* Create or replace one member. if_match: the etag you last saw (replace only if unchanged),
 * or NULL to create (fails if it already exists). Either way DAV_ECONFLICT means someone
 * else got there first: fetch it again and decide. *etag_out (may be NULL): the new etag. */
int dav_put(dav_session *s, dav_kind kind, const char *href, const char *data, size_t len,
            const char *if_match, char **etag_out, dav_err *err);
/* Delete one member; if_match as for dav_put (NULL = whatever it is now). Already gone counts
 * as success. */
int dav_delete(dav_session *s, const char *href, const char *if_match, dav_err *err);

/* A member URL for a new item: collection + a file name made from uid (unsafe characters
 * %-encoded) + ".ics" or ".vcf". malloc'd. */
char *dav_member_href(const char *collection, const char *uid, dav_kind kind);

/* Same resource? Compares host and path the way servers mean them: default port, a trailing
 * "/", and %-encoding ("%40" vs "@") don't matter. Use it instead of strcmp on hrefs. */
int dav_url_equal(const char *a, const char *b);

/* ---- iCalendar (RFC 5545) and vCard (RFC 6350 / 2426) ------------------------------------
 * Both are "content lines" in BEGIN/END components, so one model covers them. The parser
 * keeps everything: unknown and X- properties, parameters, groups (item1.EMAIL), order,
 * and lines it can't make sense of. dav_card_write gives the same content back (CRLF line
 * ends, long lines folded at 75 octets without splitting UTF-8). Values stay in their escaped
 * text form; dav_text_unescape/escape convert TEXT values. Accepts LF or CRLF line ends,
 * a UTF-8 BOM, tab or space folding, and vCard 2.1 quoted-printable soft line breaks. */
typedef struct dav_param {
  char *name;        /* as written (compare with strcasecmp) */
  char *value;       /* raw: several values stay comma-separated, quotes kept as written */
} dav_param;

typedef struct dav_prop {
  char *group;       /* "item1" in item1.EMAIL, or NULL */
  char *name;        /* as written; NULL for a line that had no "name:value" form (kept raw in value) */
  dav_param *params;
  int nparams;
  char *value;       /* everything after the first unquoted ':' */
} dav_prop;

typedef struct dav_comp {
  char *name;        /* VCALENDAR, VEVENT, VTIMEZONE, VALARM, VCARD, ... */
  dav_prop *props;
  int nprops;
  struct dav_comp **kids;
  int nkids;
} dav_comp;

/* Parses one object (a VCALENDAR or a VCARD) and anything nested in it. */
dav_comp *dav_card_parse(const char *data, size_t len, dav_err *err);
char *dav_card_write(const dav_comp *c, size_t *len);          /* malloc'd */
void dav_comp_free(dav_comp *c);

const dav_prop *dav_comp_prop(const dav_comp *c, const char *name);   /* first, case-insensitive */
const char *dav_prop_param(const dav_prop *p, const char *name);      /* raw value, or NULL */
dav_comp *dav_comp_kid(const dav_comp *c, const char *name, int nth); /* nth child named name */
/* UID of the object: the VCARD's, or the first VEVENT/VTODO/VJOURNAL's. NULL if none. */
const char *dav_object_uid(const dav_comp *root);

char *dav_text_unescape(const char *v);   /* \n \N \, \; \\ -> characters; malloc'd */
char *dav_text_escape(const char *v);     /* the reverse, for TEXT values; malloc'd */

/* Content-equal? Parses both and compares what they say, ignoring line endings, folding,
 * letter case of names, and the volatile stamps servers rewrite (DTSTAMP, PRODID, and
 * vCard REV). 1 = same, 0 = different, -1 = one doesn't parse. */
int dav_card_same(const char *a, size_t alen, const char *b, size_t blen);

/* ---- Two-way sync -------------------------------------------------------------------------
 * A mirror keeps one collection in step with a local store (Sync Services, Address Book, an
 * app's own database), identifying items by UID. Its state (sync token; UID -> href, etag)
 * lives in one file, rewritten atomically after each successful sync.
 *
 * Each sync: pass the local changes since the last successful sync; get back the changes to
 * apply locally. If dav_mirror_sync fails, nothing is consumed: apply nothing, and pass the
 * same local changes (plus any newer ones) next time. Repeating is always safe: items pushed
 * by a sync that failed part-way are recognised, never duplicated.
 *
 * Conflicts (counted in `conflicts`):
 *   edited on both sides         the server's version wins and is returned to apply locally
 *   edited here, deleted there   the edit wins: the item is put back on the server
 *   deleted here, edited there   the edit wins: the server's version is returned to apply
 * An item is never lost to a delete that didn't see the other side's latest edit. */
typedef struct dav_mirror dav_mirror;

typedef struct dav_item {
  char *uid;
  char *data;        /* the whole iCalendar / vCard object (NULL when deleted) */
  size_t len;
  int deleted;
} dav_item;

typedef struct dav_sync_result {
  dav_item *apply;   /* apply these locally, in any order (one per UID) */
  int napply;
  int pushed;        /* local changes written to the server */
  int pulled;        /* server changes returned in apply */
  int conflicts;
  int skipped;       /* server objects without a UID, or a second copy of a UID: left alone */
} dav_sync_result;

/* state_path: the mirror's file (created on the first successful sync). collection: absolute. */
dav_mirror *dav_mirror_open(const char *state_path, const char *collection, dav_kind kind, dav_err *err);
int  dav_mirror_sync(dav_mirror *m, dav_session *s, const dav_item *local, int nlocal,
                     dav_sync_result *out, dav_err *err);
void dav_sync_result_free(dav_sync_result *r);
int  dav_mirror_count(const dav_mirror *m);          /* items known on the server */
/* The sync token of the last successful sync ("" if none): equal to the collection's current
 * sync-token (dav_list_collections) = nothing changed on the server since. */
const char *dav_mirror_token(const dav_mirror *m);
void dav_mirror_close(dav_mirror *m);

/* ---- Files (plain WebDAV, with Nextcloud extras) ------------------------------------------
 * Paths are relative to the files root: '/'-separated UTF-8 with no leading or trailing '/',
 * "" being the root itself ("Photos/2026/a b.jpg"). The library %-encodes them on the wire and
 * decodes what the server sends back. It never changes Unicode normalisation: Nextcloud keeps
 * names as sent and Mac OS X stores them decomposed (NFD), so the caller decides.
 *
 *   dav_files_discover(s, &err);                 Nextcloud: remote.php/dav/files/<user id>/
 *   dav_files_walk(s, "", on_entry, ctx, &err);  the tree, skipping folders whose etag is known
 *   dav_files_get(s, "a/b.txt", "/tmp/b.part", NULL, NULL, NULL, &etag, &err);
 */
int  dav_files_discover(dav_session *s, dav_err *err);
/* Any WebDAV folder as the root (absolute URL). A Nextcloud files folder (.../remote.php/dav/files/
 * <id>/, e.g. dav_files_root() saved from an earlier discovery) also gets chunked uploads and share
 * links, without the four requests discovery costs. */
int  dav_files_set_root(dav_session *s, const char *root_url, dav_err *err);
const char *dav_files_root(const dav_session *s);             /* NULL until discovered or set */
char *dav_files_url(const dav_session *s, const char *path);  /* absolute URL, malloc'd */

typedef struct dav_entry {
  char *path;        /* relative to the root ("" = the root itself) */
  char *href;        /* absolute URL */
  int dir;           /* a folder */
  long long size;    /* file: bytes; folder: bytes inside (oc:size) or -1 */
  long mtime;        /* last modified, Unix time; 0 if not given */
  char *etag;        /* as sent, quotes included ("" if none). Nextcloud changes a folder's etag
                        whenever anything below it changes. */
  char *fileid;      /* oc:fileid, kept across renames and moves ("" if none) */
  char *perms;       /* oc:permissions letters, e.g. "RGDNVW" ("" if none): S shared, M mounted,
                        G read, D delete, N rename, V move, W write, C/K create file/folder */
  char *ctype;       /* getcontenttype ("" if none) */
} dav_entry;

/* PROPFIND: depth 0 = the item only; depth 1 = the item first, then its children. */
int  dav_files_list(dav_session *s, const char *path, int depth, dav_entry **out, int *n, dav_err *err);
void dav_entries_free(dav_entry *v, int n);

/* Walks the tree below path, one Depth-1 PROPFIND per folder, breadth first. fn sees every
 * entry below path (not path itself). For a folder it returns 1 to walk into it, 0 to skip it
 * (e.g. its etag hasn't changed), or -1 to stop (the walk then returns DAV_ECANCELED). */
typedef int (*dav_walk_fn)(void *ctx, const dav_entry *e);
int  dav_files_walk(dav_session *s, const char *path, dav_walk_fn fn, void *ctx, dav_err *err);

/* Progress of one transfer: bytes done of total (-1 if unknown). Return nonzero to cancel. */
typedef int (*dav_progress_fn)(void *ctx, long long done, long long total);

/* Downloads path into local_file (created, or replaced). resume_etag: the etag of an earlier,
 * interrupted download into the same local_file; only the rest is fetched (Range + If-Range),
 * and if the file changed on the server since, all of it comes again. *etag (may be NULL):
 * the version downloaded. */
int  dav_files_get(dav_session *s, const char *path, const char *local_file, const char *resume_etag,
                   dav_progress_fn progress, void *pctx, char **etag, dav_err *err);

typedef struct dav_put_opts {
  const char *if_match;   /* replace only this version (etag); "" = only if nothing is there; NULL = either */
  long mtime;             /* modification time to keep (X-OC-Mtime, Nextcloud); 0 = the server's clock */
  long long chunk_size;   /* chunked upload (Nextcloud) above this size, in chunks of this size;
                             0 = 10 MB; -1 = never. At least 5 MB. */
  const char *upload_id;  /* resume key: the same id with the same file continues an interrupted
                             chunked upload; NULL = a fresh one. Letters, digits, - and _ only. */
  dav_progress_fn progress;
  void *pctx;
} dav_put_opts;
/* Uploads local_file to path (o may be NULL). *etag, *fileid (each may be NULL): the new version. */
int  dav_files_put(dav_session *s, const char *path, const char *local_file, const dav_put_opts *o,
                   char **etag, char **fileid, dav_err *err);
/* Forgets an interrupted chunked upload on the server. */
int  dav_files_put_abort(dav_session *s, const char *upload_id, dav_err *err);

int  dav_files_mkdir(dav_session *s, const char *path, dav_err *err);   /* there already: DAV_ECONFLICT;
                                                                           no parent: DAV_ENOTFOUND */
int  dav_files_mkdirs(dav_session *s, const char *path, dav_err *err);  /* with parents; there already is fine */
/* MOVE / COPY. overwrite 0: DAV_ECONFLICT if `to` exists. if_match: as for dav_put_opts. */
int  dav_files_move(dav_session *s, const char *from, const char *to, int overwrite, const char *if_match, dav_err *err);
int  dav_files_copy(dav_session *s, const char *from, const char *to, int overwrite, dav_err *err);
/* DELETE (Nextcloud keeps it in its trash). Already gone counts as success. */
int  dav_files_delete(dav_session *s, const char *path, const char *if_match, dav_err *err);
/* Bytes used and available (avail < 0: unlimited or unknown). */
int  dav_files_quota(dav_session *s, long long *used, long long *avail, dav_err *err);

/* Nextcloud's trash ("Deleted files"): what was deleted, from anywhere, for a while. */
typedef struct dav_trash_item {
  char *name;        /* as it was named */
  char *original;    /* where it was, relative to the files root ("Photos/2026/a.jpg") */
  char *href;        /* the item in the trash (absolute URL), for restore / delete */
  long deleted;      /* when, Unix time */
  long long size;
  int dir;
} dav_trash_item;
int  dav_trash_list(dav_session *s, dav_trash_item **out, int *n, dav_err *err);
int  dav_trash_restore(dav_session *s, const char *href, dav_err *err);   /* back where it was */
int  dav_trash_delete(dav_session *s, const char *href, dav_err *err);    /* gone for good */
void dav_trash_free(dav_trash_item *v, int n);

/* Nextcloud public links (OCS share API). password, expire ("YYYY-MM-DD"): NULL for none.
 * reuse: hand back an existing public link to path instead of making another. */
typedef struct dav_share {
  char *id;          /* for dav_share_delete */
  char *url;         /* the link to hand out */
  char *path;        /* as the server names it */
  char *expires;     /* "YYYY-MM-DD ..." or "" */
} dav_share;
int  dav_share_link(dav_session *s, const char *path, const char *password, const char *expire,
                    int reuse, dav_share *out, dav_err *err);
int  dav_share_delete(dav_session *s, const char *id, dav_err *err);
void dav_share_free(dav_share *sh);

#ifdef __cplusplus
}
#endif
#endif
