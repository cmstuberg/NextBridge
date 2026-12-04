/* libppcdav: sessions and HTTP requests over the bundled curl + OpenSSL 3 (ppctls). */
#include "dav_internal.h"
#include "ppctls.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/time.h>
#include <sys/utsname.h>
#include <unistd.h>

static double now_ms(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec * 1000.0 + t.tv_usec / 1000.0; }

void dav_default_ua(char *ua, size_t cap) {
  struct utsname n; int min = 4;
  if (!uname(&n)) { int d = atoi(n.release); min = d >= 9 ? 5 : 4; }   /* Darwin 8 = 10.4, 9 = 10.5 */
  snprintf(ua, cap, "libppcdav/%s (Mac OS X 10.%d; PowerPC)", PPCDAV_VERSION, min);
}

dav_session *dav_session_new(const char *url, dav_auth *auth, dav_err *err) {
  dav_session *s; dbuf u = {0, 0, 0, 0}; CURLcode cc;
  if (!url || !*url || !auth) { dav_seterr(err, DAV_EARG, 0, "need a server URL and a sign-in"); return NULL; }
  if (!strncasecmp(url, "http://", 7)) { dav_seterr(err, DAV_EARG, 0, "https only"); return NULL; }
  if (!(s = calloc(1, sizeof *s))) { dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); return NULL; }
  if (strncasecmp(url, "https://", 8)) db_puts(&u, "https://");
  db_puts(&u, url);
  if (!strchr(u.p + 8, '/')) db_puts(&u, "/");
  s->url = db_take(&u);
  s->timeout = 60;
  dav_default_ua(s->ua, sizeof s->ua);
  if ((cc = ppctls_global_init()) != CURLE_OK || !(s->curl = curl_easy_init())) {
    dav_seterr(err, DAV_ENET, 0, "curl init failed"); free(s->url); free(s); return NULL;
  }
  s->auth = auth;
  return s;
}

void dav_session_free(dav_session *s) {
  int i;
  if (!s) return;
  if (s->curl) curl_easy_cleanup((CURL *)s->curl);
  for (i = 0; i < 3; i++) { free(s->principal[i]); free(s->home[i]); free(s->caps[i]); }
  free(s->files_root); free(s->uploads_root); free(s->nc_base);
  dav_auth_free(s->auth); free(s->url); free(s->route); free(s->route_cookies); free(s);
}
void dav_session_set_log(dav_session *s, void (*fn)(void *, const char *), void *ctx) { s->log = fn; s->logctx = ctx; }
void dav_session_set_timeout(dav_session *s, int seconds) { s->timeout = seconds > 0 ? seconds : 60; }
void dav_session_set_cookies(dav_session *s, int on) { s->cookies = on != 0; }
void dav_session_set_user_agent(dav_session *s, const char *ua) { snprintf(s->ua, sizeof s->ua, "%s", ua ? ua : ""); }

/* ---- the home route ---- */
static int private_hostport(const char *hp) {
  unsigned a, b, c, d; int n = 0; const char *t;
  if (!hp || sscanf(hp, "%u.%u.%u.%u%n", &a, &b, &c, &d, &n) < 4 || a > 255 || b > 255 || c > 255 || d > 255) return 0;
  for (t = hp; t < hp + n; t++) if (!isdigit((unsigned char)*t) && *t != '.') return 0;
  t = hp + n;
  if (*t == ':') { if (!t[1] || strlen(t + 1) > 5) return 0; for (t++; *t; t++) if (!isdigit((unsigned char)*t)) return 0; }
  else if (*t) return 0;
  return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
}
/* "https://host[:port]" of the session's server: its length (the URL always has a path) */
static size_t server_prefix(const dav_session *s) { const char *e = strchr(s->url + 8, '/'); return e ? (size_t)(e - s->url) : strlen(s->url); }
int dav_session_set_route(dav_session *s, const char *hostport, dav_err *err) {
  if (hostport && !private_hostport(hostport))
    return dav_seterr(err, DAV_EARG, 0, "a home route must be a private address (10.x, 172.16-31.x, 192.168.x), with an optional :port");
  free(s->route); s->route = hostport ? dav_strdup(hostport) : NULL;
  return 0;
}
const char *dav_session_route(const dav_session *s) { return s->route; }
/* the URL over the route, or NULL when url isn't on the session's server (or there's no route) */
static char *routed_url(const dav_session *s, const char *route, const char *url) {
  size_t hl = server_prefix(s); dbuf u = {0, 0, 0, 0};
  if (!route || strncasecmp(url, s->url, hl) || (url[hl] && url[hl] != '/')) return NULL;
  db_puts(&u, "http://"); db_puts(&u, route); db_puts(&u, url[hl] ? url + hl : "/");
  return db_take(&u);
}
static int routed_url_match(const dav_session *s, const char *url) {
  size_t hl = server_prefix(s);
  return !strncasecmp(url, s->url, hl) && (!url[hl] || url[hl] == '/');
}
static void host_header(const dav_session *s, char *h, size_t cap) {
  size_t hl = server_prefix(s);
  snprintf(h, cap, "Host: %.*s", (int)(hl - 8), s->url + 8);
}
/* r->url back to the server's own https URL, so callers never see the route */
static void unroute(const dav_session *s, dav_resp *r) {
  size_t hl = server_prefix(s), rl;
  if (!r->url || strncasecmp(r->url, "http://", 7)) return;
  rl = 7 + strlen(s->route);
  if (!strncmp(r->url + 7, s->route, strlen(s->route)) && (!r->url[rl] || r->url[rl] == '/')) {
    dbuf u = {0, 0, 0, 0};
    db_put(&u, s->url, hl); db_puts(&u, r->url[rl] ? r->url + rl : "/");
    free(r->url); r->url = db_take(&u);
  }
}
/* the route's cookie jar: name=value pairs from Set-Cookie, sent back as one Cookie header */
static void jar_set(dav_session *s, const char *name, size_t nl, const char *val, size_t vl) {
  dbuf out = {0, 0, 0, 0}; const char *p = s->route_cookies;
  while (p && *p) {
    const char *e = strstr(p, "; "); size_t len = e ? (size_t)(e - p) : strlen(p); const char *eq = memchr(p, '=', len);
    if (!(eq && (size_t)(eq - p) == nl && !strncmp(p, name, nl))) { if (out.n) db_puts(&out, "; "); db_put(&out, p, len); }
    p = e ? e + 2 : NULL;
  }
  if (vl && !(vl == 7 && !strncmp(val, "deleted", 7))) { if (out.n) db_puts(&out, "; "); db_put(&out, name, nl); db_puts(&out, "="); db_put(&out, val, vl); }
  free(s->route_cookies);
  s->route_cookies = out.n ? db_take(&out) : NULL;
  db_free(&out);
}
static void jar_take(dav_session *s, const dav_resp *r) {
  const char *p = r->headers.p, *end;
  if (!p) return;
  for (; *p; p = end + 1) {
    end = strchr(p, '\n'); if (!end) end = p + strlen(p);
    if (!strncasecmp(p, "Set-Cookie:", 11)) {
      const char *a = p + 11, *semi, *eq;
      while (*a == ' ') a++;
      for (semi = a; semi < end && *semi != ';' && *semi != '\r'; semi++) ;
      eq = memchr(a, '=', (size_t)(semi - a));
      if (eq && eq > a) jar_set(s, a, (size_t)(eq - a), eq + 1, (size_t)(semi - eq - 1));
    }
    if (!*end) break;
  }
}

char *dav_session_cookies(const dav_session *s) { return s->route_cookies ? dav_strdup(s->route_cookies) : NULL; }
void dav_session_set_session_cookies(dav_session *s, const char *jar) {
  free(s->route_cookies); s->route_cookies = jar && *jar ? dav_strdup(jar) : NULL;
}

int dav_route_probe(dav_session *s, const char *hostport, int timeout, dav_err *err) {
  char *base, *url, host[300]; const char *ex[2]; dav_resp r; int rc; dbuf u = {0, 0, 0, 0};
  if (!private_hostport(hostport)) return dav_seterr(err, DAV_EARG, 0, "not a private address");
  base = routed_url(s, hostport, s->url);
  if (!base) return dav_seterr(err, DAV_EARG, 0, "bad server URL");
  db_puts(&u, base); if (u.n && u.p[u.n - 1] != '/') db_puts(&u, "/"); db_puts(&u, "status.php");
  url = db_take(&u); free(base);
  host_header(s, host, sizeof host); ex[0] = host; ex[1] = NULL;
  rc = dav_http_x(s->curl, s->ua, timeout > 0 ? timeout : 2, s->log, s->logctx, "GET", url, NULL, NULL, NULL, 0, NULL, ex,
                  DAV_REQ_PLAIN, NULL, &r, err);
  free(url);
  if (rc) return rc;
  if (r.status != 200 || !r.body.p || !strstr(r.body.p, "\"installed\":true") || strstr(r.body.p, "\"maintenance\":true"))
    rc = dav_seterr(err, DAV_EHTTP, (int)r.status, "no Nextcloud answered there");
  dav_resp_free(&r);
  return rc;
}

void dav_resp_free(dav_resp *r) {
  db_free(&r->body); db_free(&r->headers);
  free(r->etag); free(r->location); free(r->dav); free(r->url);
  memset(r, 0, sizeof *r);
}

static size_t on_body(char *d, size_t sz, size_t nm, void *u) {
  dbuf *b = u; size_t n = sz * nm;
  if (b->n + n > (size_t)64 << 20) return 0;           /* 64 MB cap on any one reply */
  db_put(b, d, n); return b->oom ? 0 : n;
}
static size_t on_header(char *d, size_t sz, size_t nm, void *u) {
  dbuf *b = u; size_t n = sz * nm;
  if (n >= 5 && !strncmp(d, "HTTP/", 5)) b->n = 0;       /* a new response (after 100 or a redirect) */
  if (b->n + n > 256 * 1024) return 0;
  db_put(b, d, n); return n;
}
/* value of header `name` in raw headers, malloc'd, or NULL */
static char *hdr_value(const dbuf *h, const char *name) {
  const char *p = h->p; size_t nl = strlen(name);
  while (p && *p) {
    const char *e = strstr(p, "\r\n"); size_t ll = e ? (size_t)(e - p) : strlen(p);
    if (ll > nl && p[nl] == ':' && !strncasecmp(p, name, nl)) {
      const char *v = p + nl + 1; size_t vl;
      while (*v == ' ' || *v == '\t') v++;
      vl = (size_t)(p + ll - v); while (vl && (v[vl-1] == ' ' || v[vl-1] == '\t')) vl--;
      return dav_strndup(v, vl);
    }
    p = e ? e + 2 : NULL;
  }
  return NULL;
}

char *dav_resp_header(const dav_resp *r, const char *name) { return hdr_value(&r->headers, name); }

/* ---- streaming ---- */
typedef struct { dav_xfer *x; CURL *h; dbuf *errbody, *headers; int started, to_file; long long sent; } xstate;
static size_t on_file_body(char *d, size_t sz, size_t nm, void *u) {
  xstate *st = u; size_t n = sz * nm;
  if (!st->started) {
    long code = 0; st->started = 1;
    curl_easy_getinfo(st->h, CURLINFO_RESPONSE_CODE, &code);
    st->to_file = code >= 200 && code < 300;
    if (st->to_file && st->x->out_fn) {
      st->x->headed = 1;
      if (st->x->head_fn && st->x->head_fn(st->x->cb_ctx, code, st->headers->p ? st->headers->p : "")) { st->x->ioerr = 1; return 0; }
    } else if (st->to_file) {
      off_t at = code == 206 ? (off_t)st->x->out_off : 0;
      if (code != 206 && ftruncate(fileno(st->x->out), 0)) { st->x->ioerr = 1; return 0; }
      if (fseeko(st->x->out, at, SEEK_SET)) { st->x->ioerr = 1; return 0; }
    }
  }
  if (!st->to_file) return on_body(d, sz, nm, st->errbody);
  if (st->x->out_fn) { if (st->x->out_fn(st->x->cb_ctx, d, n)) { st->x->ioerr = 1; return 0; } }
  else if (fwrite(d, 1, n, st->x->out) != n) { st->x->ioerr = 1; return 0; }
  st->x->written += n;
  return n;
}
static size_t on_file_read(char *d, size_t sz, size_t nm, void *u) {
  xstate *st = u; dav_xfer *x = st->x; size_t n = sz * nm, got;
  long long left = x->in_len - st->sent;
  if (x->in_fn) {                                       /* streamed: as much as the caller has */
    if (x->in_len >= 0) { if (left <= 0) return 0; if ((long long)n > left) n = (size_t)left; }
    got = x->in_fn(x->cb_ctx, d, n);
    if (got == (size_t)-1) { x->ioerr = 1; return CURL_READFUNC_ABORT; }
    st->sent += (long long)got;
    return got;
  }
  if (left <= 0) return 0;
  if ((long long)n > left) n = (size_t)left;
  got = fread(d, 1, n, x->in);
  if (got < n && ferror(x->in)) { x->ioerr = 1; return CURL_READFUNC_ABORT; }
  st->sent += (long long)got;
  return got;
}
static int on_file_seek(void *u, curl_off_t off, int origin) {
  xstate *st = u;
  if (st->x->in_fn || origin != SEEK_SET || off < 0 || off > st->x->in_len) return CURL_SEEKFUNC_CANTSEEK;
  if (fseeko(st->x->in, (off_t)(st->x->in_off + off), SEEK_SET)) return CURL_SEEKFUNC_FAIL;
  st->sent = (long long)off;
  return CURL_SEEKFUNC_OK;
}
static int on_progress(void *u, curl_off_t dt, curl_off_t dn, curl_off_t ut, curl_off_t un) {
  dav_xfer *x = u;
  if (!x->progress) return 0;
  if (x->in || x->in_fn) return x->progress(x->pctx, (long long)un, x->in_len);
  return x->progress(x->pctx, x->out_off + (long long)dn, dt > 0 ? x->out_off + (long long)dt : -1);
}

int dav_status_err(long st, const char *what, dav_err *err) {
  if (st >= 200 && st < 300) return 0;
  if (st == 401 || st == 403) return dav_seterr(err, DAV_EAUTH, st, "%s: sign-in rejected (%ld)", what, st);
  if (st == 404 || st == 410) return dav_seterr(err, DAV_ENOTFOUND, st, "%s: not found (%ld)", what, st);
  if (st == 412) return dav_seterr(err, DAV_ECONFLICT, st, "%s: changed elsewhere first (412)", what);
  if (st == 429) return dav_seterr(err, DAV_EBUSY, st, "%s: too many requests for now (429)", what);
  return dav_seterr(err, DAV_EHTTP, st, "%s: HTTP %ld", what, st);
}

int dav_http(void *curl, const char *ua, int timeout, void (*log)(void *, const char *), void *logctx,
             const char *method, const char *url, const char *depth, const char *ctype,
             const char *body, size_t blen, const char *authz, const char *const *extra,
             int flags, dav_resp *r, dav_err *err) {
  return dav_http_x(curl, ua, timeout, log, logctx, method, url, depth, ctype, body, blen, authz, extra, flags, NULL, r, err);
}

int dav_http_x(void *curl, const char *ua, int timeout, void (*log)(void *, const char *), void *logctx,
               const char *method, const char *url, const char *depth, const char *ctype,
               const char *body, size_t blen, const char *authz, const char *const *extra,
               int flags, dav_xfer *x, dav_resp *r, dav_err *err) {
  CURL *h = (CURL *)curl; struct curl_slist *sl = NULL; dbuf line = {0, 0, 0, 0};
  CURLcode cc; double t0 = now_ms(); char *eff = NULL; xstate xs;
  memset(r, 0, sizeof *r);
  memset(&xs, 0, sizeof xs);
  if (x) { x->written = 0; x->ioerr = 0; x->headed = 0; xs.x = x; xs.h = h; xs.errbody = &r->body; xs.headers = &r->headers; }
  if (x && x->in && fseeko(x->in, (off_t)x->in_off, SEEK_SET)) return dav_seterr(err, DAV_EIO, 0, "can't read the local file");
  if (!url || (strncasecmp(url, "https://", 8) && !((flags & DAV_REQ_PLAIN) && !strncasecmp(url, "http://", 7))))
    return dav_seterr(err, DAV_EARG, 0, "not an https URL");

  if (authz) {
    db_puts(&line, "Authorization: "); db_puts(&line, authz);
    if (line.oom) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
    sl = curl_slist_append(sl, line.p);
    memset(line.p, 0, line.n); db_free(&line);
  }
  if (depth) { char d[32]; snprintf(d, sizeof d, "Depth: %s", depth); sl = curl_slist_append(sl, d); }
  if (ctype) { db_puts(&line, "Content-Type: "); db_puts(&line, ctype); sl = curl_slist_append(sl, line.p); db_free(&line); }
  sl = curl_slist_append(sl, "Expect:");
  for (; extra && *extra; extra++) sl = curl_slist_append(sl, *extra);

  curl_easy_reset(h);
  ppctls_curl_setup(h);
  curl_easy_setopt(h, CURLOPT_URL, url);
  /* Session cookies, when the session asked for them (dav_session_set_cookies): kept in memory
   * per handle (curl_easy_reset keeps them but switches the engine off, hence every time). */
  if (flags & DAV_REQ_COOKIES) curl_easy_setopt(h, CURLOPT_COOKIEFILE, "");
  curl_easy_setopt(h, CURLOPT_USERAGENT, ua);
  curl_easy_setopt(h, CURLOPT_HTTPHEADER, sl);
  if (x) {     /* big transfers: no overall limit, but give up on a stall */
    curl_easy_setopt(h, CURLOPT_TIMEOUT, 0L);
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_TIME, (long)timeout);
  } else
    curl_easy_setopt(h, CURLOPT_TIMEOUT, (long)timeout);
  curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, 20L);
  curl_easy_setopt(h, CURLOPT_ACCEPT_ENCODING, "");
  curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
  /* Redirects only when asked (discovery), https only. curl drops a custom Authorization
   * header when a redirect goes to another host. */
  curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, (flags & DAV_REQ_FOLLOW) && !(flags & DAV_REQ_PLAIN) ? 1L : 0L);
  curl_easy_setopt(h, CURLOPT_MAXREDIRS, 5L);
  curl_easy_setopt(h, CURLOPT_REDIR_PROTOCOLS_STR, "https");
  curl_easy_setopt(h, CURLOPT_POSTREDIR, (long)CURL_REDIR_POST_ALL);
  if (!strcmp(method, "HEAD")) curl_easy_setopt(h, CURLOPT_NOBODY, 1L);
  else if (strcmp(method, "GET")) curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
  if (body) {
    curl_easy_setopt(h, CURLOPT_POSTFIELDS, body);
    curl_easy_setopt(h, CURLOPT_POSTFIELDSIZE, (long)blen);
    curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
  }
  if (x && (x->in || x->in_fn)) {
    curl_easy_setopt(h, CURLOPT_UPLOAD, 1L);
    curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
    curl_easy_setopt(h, CURLOPT_INFILESIZE_LARGE, (curl_off_t)x->in_len);
    curl_easy_setopt(h, CURLOPT_READFUNCTION, on_file_read); curl_easy_setopt(h, CURLOPT_READDATA, &xs);
    curl_easy_setopt(h, CURLOPT_SEEKFUNCTION, on_file_seek); curl_easy_setopt(h, CURLOPT_SEEKDATA, &xs);
  }
  if (x) {      /* big pieces: on a one-CPU Mac, each callback and syscall costs */
    curl_easy_setopt(h, CURLOPT_BUFFERSIZE, 256L * 1024);
    curl_easy_setopt(h, CURLOPT_UPLOAD_BUFFERSIZE, 256L * 1024);
    curl_easy_setopt(h, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(h, CURLOPT_XFERINFOFUNCTION, on_progress); curl_easy_setopt(h, CURLOPT_XFERINFODATA, x);
  }
  if (x && (x->out || x->out_fn)) {
    curl_easy_setopt(h, CURLOPT_ACCEPT_ENCODING, NULL);     /* bytes as stored (Range offsets) */
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, on_file_body); curl_easy_setopt(h, CURLOPT_WRITEDATA, &xs);
  } else {
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, on_body); curl_easy_setopt(h, CURLOPT_WRITEDATA, &r->body);
  }
  curl_easy_setopt(h, CURLOPT_HEADERFUNCTION, on_header); curl_easy_setopt(h, CURLOPT_HEADERDATA, &r->headers);
  cc = curl_easy_perform(h);
  curl_slist_free_all(sl);                     /* (the Authorization line was copied by curl) */
  curl_easy_setopt(h, CURLOPT_POSTFIELDS, NULL);
  curl_easy_getinfo(h, CURLINFO_EFFECTIVE_URL, &eff);
  r->url = dav_strdup(eff ? eff : url);
  if (cc != CURLE_OK && x && x->ioerr) {
    if (log) { char l[600]; snprintf(l, sizeof l, "%-9s %s -> local file error", method, url); log(logctx, l); }
    return dav_seterr(err, DAV_EIO, 0, "local file error");
  }
  if (cc == CURLE_ABORTED_BY_CALLBACK) {
    if (log) { char l[600]; snprintf(l, sizeof l, "%-9s %s -> cancelled", method, url); log(logctx, l); }
    return dav_seterr(err, DAV_ECANCELED, 0, "cancelled");
  }
  if (cc != CURLE_OK) {
    if (log) { char l[600]; snprintf(l, sizeof l, "%-9s %s -> %s", method, url, curl_easy_strerror(cc)); log(logctx, l); }
    return dav_seterr(err, DAV_ENET, 0, "%s", curl_easy_strerror(cc));
  }
  curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &r->status);
  r->etag = hdr_value(&r->headers, "ETag");
  r->location = hdr_value(&r->headers, "Location");
  r->dav = hdr_value(&r->headers, "DAV");
  if (log) {
    char l[700];
    double sent = 0;
    if (x) curl_easy_getinfo(h, CURLINFO_SIZE_UPLOAD, &sent);
    snprintf(l, sizeof l, "%-9s %s -> %ld  %.0f B  %.0f ms", method, r->url, r->status,
             x ? ((x->out || x->out_fn) ? (double)x->written + r->body.n : sent + r->body.n) : (double)r->body.n, now_ms() - t0);
    log(logctx, l);
  }
  if (r->body.oom || r->headers.oom) return dav_seterr(err, DAV_ENOMEM, 0, "reply too large");
  return 0;
}

int dav_raw(dav_session *s, const char *method, const char *url, const char *const *headers,
            FILE *in, long long in_len, const char *body, size_t blen, FILE *out,
            dav_raw_resp *resp, dav_err *err) {
  dav_xfer x; dav_resp r; int rc;
  memset(resp, 0, sizeof *resp); memset(&x, 0, sizeof x);
  if (in) { x.in = in; x.in_len = in_len; }
  if (out) x.out = out;
  rc = dav_request_x(s, method, url, NULL, NULL, in ? NULL : body, in ? 0 : blen, headers, 0,
                     (in || out) ? &x : NULL, &r, err);
  if (rc) return rc;
  resp->status = r.status;
  resp->headers = r.headers.p ? r.headers.p : dav_strdup(""); r.headers.p = NULL;
  resp->blen = r.body.n; resp->body = r.body.p ? r.body.p : dav_strdup(""); r.body.p = NULL;
  resp->written = x.written;
  dav_resp_free(&r);
  return 0;
}
int dav_raw_streamed(dav_session *s, const char *method, const char *url, const char *const *headers,
                     const char *body, size_t blen, dav_raw_stream *st, dav_raw_resp *resp, dav_err *err) {
  dav_xfer x; dav_resp r; int rc;
  memset(resp, 0, sizeof *resp); memset(&x, 0, sizeof x);
  x.in_fn = st->in_fn; x.in_len = st->in_fn ? st->in_len : 0;
  x.head_fn = st->head_fn; x.out_fn = st->out_fn; x.cb_ctx = st->ctx;
  rc = dav_request_x(s, method, url, NULL, NULL, st->in_fn ? NULL : body, st->in_fn ? 0 : blen, headers, 0, &x, &r, err);
  st->headed = x.headed; st->stopped = x.ioerr;
  if (rc && !(rc == DAV_EIO && x.ioerr)) return rc;
  if (rc) { dav_resp_free(&r); return rc; }
  resp->status = r.status;
  resp->headers = r.headers.p ? r.headers.p : dav_strdup(""); r.headers.p = NULL;
  resp->blen = r.body.n; resp->body = r.body.p ? r.body.p : dav_strdup(""); r.body.p = NULL;
  resp->written = x.written;
  dav_resp_free(&r);
  return 0;
}
void dav_raw_free(dav_raw_resp *r) { free(r->headers); free(r->body); memset(r, 0, sizeof *r); }

/* A session request, signed. If the server says 401 and the sign-in can renew its
 * credentials (OAuth), renew once and send it again. */
int dav_request(dav_session *s, const char *method, const char *url, const char *depth,
                const char *ctype, const char *body, size_t blen, const char *const *extra,
                int flags, dav_resp *r, dav_err *err) {
  return dav_request_x(s, method, url, depth, ctype, body, blen, extra, flags, NULL, r, err);
}
int dav_request_x(dav_session *s, const char *method, const char *url, const char *depth,
                  const char *ctype, const char *body, size_t blen, const char *const *extra,
                  int flags, dav_xfer *x, dav_resp *r, dav_err *err) {
  int rc, attempt, cookies = s->cookies, own; char *ru = url ? routed_url(s, s->route, url) : NULL, host[300], *ck = NULL; const char *ex[35];
  /* our own cookie jar for the session's server (routed or not); curl's only for other hosts */
  own = cookies && url && (ru || routed_url_match(s, url));
  if (ru || own) {
    int n = 0;
    if (ru) { host_header(s, host, sizeof host); ex[n++] = host; }   /* the home route: plain HTTP, the server's own name as Host */
    if (own && s->route_cookies) {
      size_t cl = strlen(s->route_cookies) + 9;
      if ((ck = malloc(cl))) { snprintf(ck, cl, "Cookie: %s", s->route_cookies); ex[n++] = ck; }
    }
    for (; extra && *extra && n < 34; extra++) ex[n++] = *extra;
    ex[n] = NULL;
    if (ru) flags = (flags | DAV_REQ_PLAIN) & ~DAV_REQ_FOLLOW;
  }
  for (attempt = 0; ; attempt++) {
    dbuf av = {0, 0, 0, 0};
    if ((rc = dav_auth_sign(s->auth, &av, err))) { if (av.p) memset(av.p, 0, av.n); db_free(&av); memset(r, 0, sizeof *r); free(ru); free(ck); return rc; }
    rc = dav_http_x(s->curl, s->ua, s->timeout, s->log, s->logctx, method, ru ? ru : url, depth, ctype, body, blen,
                    av.p, (ru || own) ? ex : extra, flags | (cookies && !own ? DAV_REQ_COOKIES : 0), x, r, err);
    if (av.p) memset(av.p, 0, av.n);
    db_free(&av);
    if (ru) unroute(s, r);
    if (!rc && own) jar_take(s, r);
    if (rc || r->status != 401 || attempt || !dav_auth_can_refresh(s->auth)) { free(ru); free(ck); return rc; }
    if (dav_auth_refresh(s->auth, NULL)) { free(ru); free(ck); return rc; }      /* keep the 401; the caller reports it */
    dav_resp_free(r);
  }
}
