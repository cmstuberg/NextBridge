/* libppcdav: plain WebDAV files with Nextcloud extras (board e56, NextBridge slice 0).
 * Tree listings (PROPFIND), streaming GET / PUT, chunked upload v2, MKCOL / MOVE / COPY /
 * DELETE, quota, and public links through the OCS share API. */
#include "dav_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

#define NS_OC "http://owncloud.org/ns"
#define CT_XML "application/xml; charset=utf-8"
#define MB (1024LL * 1024LL)

static const char PROPS[] =
  "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
  "<d:propfind xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\"><d:prop>"
  "<d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/><d:getcontenttype/>"
  "<oc:fileid/><oc:permissions/><oc:size/></d:prop></d:propfind>";

/* ---- paths and dates ---- */

static int unreserved(int c) {
  return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
         c == '-' || c == '.' || c == '_' || c == '~';
}

char *dav_path_encode(const char *path) {
  static const char hex[] = "0123456789ABCDEF";
  dbuf b = {0, 0, 0, 0}; const unsigned char *p;
  for (p = (const unsigned char *)(path ? path : ""); *p; p++) {
    if (*p == '/' || unreserved(*p)) db_put(&b, p, 1);
    else { char e[3]; e[0] = '%'; e[1] = hex[*p >> 4]; e[2] = hex[*p & 15]; db_put(&b, e, 3); }
  }
  db_put(&b, "", 0);
  return db_take(&b);
}

static int hexval(int c) { return isdigit(c) ? c - '0' : tolower(c) - 'a' + 10; }
char *dav_pct_decode(const char *s, size_t n) {
  dbuf b = {0, 0, 0, 0}; size_t i;
  for (i = 0; i < n; i++) {
    if (s[i] == '%' && i + 2 < n &&
        isxdigit((unsigned char)s[i+1]) && isxdigit((unsigned char)s[i+2])) {
      char c = (char)(hexval((unsigned char)s[i+1]) * 16 + hexval((unsigned char)s[i+2]));
      db_put(&b, &c, 1); i += 2;
    } else db_put(&b, s + i, 1);
  }
  db_put(&b, "", 0);
  return db_take(&b);
}

/* "Tue, 01 Dec 2026 10:00:00 GMT" (RFC 1123; the only form WebDAV servers send) */
long dav_http_date(const char *s) {
  static const char mon[] = "JanFebMarAprMayJunJulAugSepOctNovDec";
  char m[4]; int d, y, H, M, S; const char *p; struct tm t;
  if (!s || !(p = strchr(s, ','))) return 0;
  if (sscanf(p + 1, " %d %3s %d %d:%d:%d", &d, m, &y, &H, &M, &S) != 6) return 0;
  if (!(p = strstr(mon, m)) || (p - mon) % 3) return 0;
  memset(&t, 0, sizeof t);
  t.tm_mday = d; t.tm_mon = (int)(p - mon) / 3; t.tm_year = y - 1900;
  t.tm_hour = H; t.tm_min = M; t.tm_sec = S;
  return (long)timegm(&t);
}

const char *dav_files_root(const dav_session *s) { return s->files_root; }

char *dav_files_url(const dav_session *s, const char *path) {
  dbuf b = {0, 0, 0, 0}; char *e;
  if (!s->files_root) return NULL;
  while (path && *path == '/') path++;
  e = dav_path_encode(path);
  db_puts(&b, s->files_root); db_puts(&b, e); free(e);
  return db_take(&b);
}

static int need_root(dav_session *s, dav_err *err) {
  return s->files_root ? 0 : dav_seterr(err, DAV_EARG, 0, "no files folder yet (dav_files_discover)");
}

int dav_files_set_root(dav_session *s, const char *root, dav_err *err) {
  dbuf b = {0, 0, 0, 0};
  if (!root || strncasecmp(root, "https://", 8)) return dav_seterr(err, DAV_EARG, 0, "need an https URL");
  db_puts(&b, root);
  if (b.n && b.p[b.n - 1] != '/') db_puts(&b, "/");
  free(s->files_root); free(s->uploads_root); free(s->nc_base);
  s->files_root = db_take(&b); s->uploads_root = s->nc_base = NULL;
  s->cookies = 1;
  { /* a Nextcloud files folder (as dav_files_discover found it): chunked uploads and links too */
    const char *at = strstr(s->files_root, "/remote.php/dav/files/");
    if (at) {
      db_put(&b, s->files_root, (size_t)(at - s->files_root)); db_puts(&b, "/remote.php/dav/uploads/"); db_puts(&b, at + 22);
      s->uploads_root = db_take(&b);
      db_put(&b, s->files_root, (size_t)(at - s->files_root) + 1); s->nc_base = db_take(&b);
    }
  }
  return 0;
}

/* Nextcloud: the principal .../remote.php/dav/principals/users/<id>/ gives
 * .../remote.php/dav/files/<id>/ and .../remote.php/dav/uploads/<id>/. */
int dav_files_discover(dav_session *s, dav_err *err) {
  const char *pr = NULL, *at, *rp; dbuf b = {0, 0, 0, 0}; dav_entry *v = NULL; int n = 0, rc;
  s->cookies = 1;                              /* a files session: see dav_session_set_cookies */
  if (!(pr = dav_principal(s, DAV_CARDDAV)) && !(pr = dav_principal(s, DAV_CALDAV))) {
    /* the principal comes with either discovery (Contacts or Calendar may be switched off) */
    rc = dav_discover(s, DAV_CARDDAV, err);
    if (!(pr = dav_principal(s, DAV_CARDDAV))) {
      rc = dav_discover(s, DAV_CALDAV, err);
      if (!(pr = dav_principal(s, DAV_CALDAV))) return rc ? rc : dav_seterr(err, DAV_EDISCOVER, 0, "no principal found");
    }
    if (err) memset(err, 0, sizeof *err);
  }
  if (!pr || !(at = strstr(pr, "/principals/users/")))
    return dav_seterr(err, DAV_EDISCOVER, 0, "not a Nextcloud server (no files folder found)");
  free(s->files_root); free(s->uploads_root); free(s->nc_base);
  s->files_root = s->uploads_root = s->nc_base = NULL;
  db_put(&b, pr, (size_t)(at - pr)); db_puts(&b, "/files/"); db_puts(&b, at + 18);
  if (b.p[b.n - 1] != '/') db_puts(&b, "/");
  s->files_root = db_take(&b);
  db_put(&b, pr, (size_t)(at - pr)); db_puts(&b, "/uploads/"); db_puts(&b, at + 18);
  if (b.p[b.n - 1] != '/') db_puts(&b, "/");
  s->uploads_root = db_take(&b);
  if ((rp = strstr(pr, "/remote.php/"))) { db_put(&b, pr, (size_t)(rp - pr) + 1); s->nc_base = db_take(&b); }
  s->cookies = 1;                              /* see dav_session_set_cookies */
  /* check: the root answers */
  if ((rc = dav_files_list(s, "", 0, &v, &n, err))) return rc;
  dav_entries_free(v, n);
  return 0;
}

/* ---- listings ---- */

void dav_entries_free(dav_entry *v, int n) {
  int i;
  for (i = 0; i < n; i++) { free(v[i].path); free(v[i].href); free(v[i].etag); free(v[i].fileid); free(v[i].perms); free(v[i].ctype); }
  free(v);
}

static char *ptext(const dav_xnode *prop, const char *ns, const char *name) {
  const dav_xnode *x = prop ? dav_x_child(prop, ns, name) : NULL;
  return x ? dav_x_text(x) : dav_strdup("");
}

/* decoded path of an absolute URL, without a trailing '/' */
static char *dpath(const char *url) {
  const char *p = dav_url_path(url); size_t n = strlen(p);
  while (n > 1 && p[n - 1] == '/') n--;
  return dav_pct_decode(p, n);
}

int dav_files_parse(const char *body, size_t len, const char *base, const char *root,
                    dav_entry **out, int *nout, dav_err *err) {
  dav_xnode *doc; dav_msresp *v; int nv, i, n = 0, rc; char *rootp; size_t rl;
  *out = NULL; *nout = 0;
  if ((rc = dav_multistatus(body, len, base, &doc, &v, &nv, err))) return rc;
  rootp = dpath(root); rl = strlen(rootp);
  if (rl == 1) rl = 0;                       /* root "/" */
  if (!(*out = calloc((size_t)(nv ? nv : 1), sizeof **out))) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto done; }
  for (i = 0; i < nv; i++) {
    dav_entry *e = &(*out)[n]; const dav_xnode *ok = v[i].ok, *rt; char *hp, *t; const char *rel;
    if (!ok || !v[i].href) continue;
    hp = dpath(v[i].href);
    if (strncmp(hp, rootp, rl) || (hp[rl] && hp[rl] != '/')) { free(hp); continue; }   /* not below root */
    rel = hp + rl; while (*rel == '/') rel++;
    e->path = dav_strdup(rel); free(hp);
    e->href = dav_strdup(v[i].href);
    rt = dav_x_child(ok, NS_DAV, "resourcetype");
    e->dir = rt && dav_x_child(rt, NS_DAV, "collection");
    t = ptext(ok, NS_DAV, "getcontentlength"); e->size = *t ? strtoll(t, NULL, 10) : -1; free(t);
    if (e->dir) { t = ptext(ok, NS_OC, "size"); e->size = *t ? strtoll(t, NULL, 10) : -1; free(t); }
    else if (e->size < 0) e->size = 0;
    t = ptext(ok, NS_DAV, "getlastmodified"); e->mtime = dav_http_date(t); free(t);
    e->etag = ptext(ok, NS_DAV, "getetag");
    e->fileid = ptext(ok, NS_OC, "fileid");
    e->perms = ptext(ok, NS_OC, "permissions");
    e->ctype = ptext(ok, NS_DAV, "getcontenttype");
    n++;
  }
  *nout = n;
done:
  free(rootp); dav_msresp_free(v, nv); dav_xml_free(doc);
  return rc;
}

static int status_or(long st, const char *what, dav_err *err) {
  if (st == 409) return dav_seterr(err, DAV_ENOTFOUND, st, "%s: the folder it goes in is missing (409)", what);
  if (st == 405) return dav_seterr(err, DAV_ECONFLICT, st, "%s: already there (405)", what);
  if (st == 423) return dav_seterr(err, DAV_ECONFLICT, st, "%s: locked on the server (423)", what);
  if (st == 507) return dav_seterr(err, DAV_EHTTP, st, "%s: no space left on the server (507)", what);
  return dav_status_err(st, what, err);
}

int dav_files_list(dav_session *s, const char *path, int depth, dav_entry **out, int *n, dav_err *err) {
  dav_resp r; char *url; int rc, i;
  *out = NULL; *n = 0;
  if ((rc = need_root(s, err))) return rc;
  url = dav_files_url(s, path);
  rc = dav_request(s, "PROPFIND", url, depth ? "1" : "0", CT_XML, PROPS, sizeof PROPS - 1, NULL, 0, &r, err);
  free(url);
  if (rc) return rc;
  if (r.status != 207) { rc = status_or(r.status, "PROPFIND", err); if (!rc) rc = dav_seterr(err, DAV_EPARSE, r.status, "PROPFIND: no multistatus"); dav_resp_free(&r); return rc; }
  rc = dav_files_parse(r.body.p, r.body.n, r.url, s->files_root, out, n, err);
  dav_resp_free(&r);
  if (rc) return rc;
  /* the item itself first */
  { const char *want = path ? path : ""; while (*want == '/') want++;
    for (i = 1; i < *n; i++) {
      size_t wl = strlen(want); while (wl && want[wl - 1] == '/') wl--;
      if (strlen((*out)[i].path) == wl && !strncmp((*out)[i].path, want, wl)) {
        dav_entry t = (*out)[0]; (*out)[0] = (*out)[i]; (*out)[i] = t; break;
      }
    }
  }
  return 0;
}

int dav_files_walk(dav_session *s, const char *path, dav_walk_fn fn, void *ctx, dav_err *err) {
  char **q = NULL; size_t nq = 0, cap = 0, head = 0; int rc = 0;
  if ((rc = need_root(s, err))) return rc;
  if (!(q = malloc(16 * sizeof *q))) return dav_seterr(err, DAV_ENOMEM, 0, "out of memory");
  cap = 16; q[nq++] = dav_strdup(path ? path : "");
  while (head < nq && !rc) {
    dav_entry *v; int n, i; char *dir = q[head++];
    rc = dav_files_list(s, dir, 1, &v, &n, err);
    if (rc) { free(dir); break; }
    for (i = 1; i < n && !rc; i++) {
      int want = fn(ctx, &v[i]);
      if (want < 0) { rc = dav_seterr(err, DAV_ECANCELED, 0, "walk stopped"); break; }
      if (v[i].dir && want == 1) {
        if (nq == cap) { char **nqv = realloc(q, cap * 2 * sizeof *q); if (!nqv) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); break; } q = nqv; cap *= 2; }
        q[nq++] = dav_strdup(v[i].path);
      }
    }
    dav_entries_free(v, n); free(dir);
  }
  while (head < nq) free(q[head++]);
  free(q);
  return rc;
}

/* ---- download ---- */

int dav_files_get(dav_session *s, const char *path, const char *local, const char *resume_etag,
                  dav_progress_fn progress, void *pctx, char **etag, dav_err *err) {
  dav_xfer x; dav_resp r; struct stat st; FILE *f; char *url; long long have = 0; int rc, ranged;
  char rng[64]; dbuf ifr = {0, 0, 0, 0}; const char *extra[3];
  if (etag) *etag = NULL;
  if ((rc = need_root(s, err))) return rc;
  if (resume_etag && *resume_etag && !stat(local, &st) && S_ISREG(st.st_mode)) have = (long long)st.st_size;
  if (!(f = fopen(local, have ? "r+b" : "wb"))) return dav_seterr(err, DAV_EIO, 0, "can't write %s", local);
  url = dav_files_url(s, path);
  for (ranged = have > 0; ; ranged = 0) {
    memset(&x, 0, sizeof x);
    x.out = f; x.out_off = ranged ? have : 0; x.progress = progress; x.pctx = pctx;
    extra[0] = extra[1] = extra[2] = NULL;
    if (ranged) {
      snprintf(rng, sizeof rng, "Range: bytes=%lld-", have); extra[0] = rng;
      db_puts(&ifr, "If-Range: "); db_puts(&ifr, resume_etag); extra[1] = ifr.p;
    }
    rc = dav_request_x(s, "GET", url, NULL, NULL, NULL, 0, extra, 0, &x, &r, err);
    db_free(&ifr);
    if (!rc && r.status == 416 && ranged) { dav_resp_free(&r); continue; }   /* ask for all of it */
    break;
  }
  free(url);
  if (!rc && r.status != 200 && r.status != 206) rc = status_or(r.status, "GET", err);
  if (!rc && (r.status == 200 && x.written == 0) && ftruncate(fileno(f), 0)) rc = dav_seterr(err, DAV_EIO, 0, "can't write %s", local);
  if (!rc && r.status == 206 && ftruncate(fileno(f), (off_t)(have + x.written))) rc = dav_seterr(err, DAV_EIO, 0, "can't write %s", local);
  if (fclose(f) && !rc) rc = dav_seterr(err, DAV_EIO, 0, "can't write %s", local);
  if (!rc && etag) { char *oe = dav_resp_header(&r, "OC-ETag"); *etag = r.etag ? dav_strdup(r.etag) : oe; if (r.etag) free(oe); }
  dav_resp_free(&r);
  return rc;
}

/* ---- upload ---- */

static void put_conditions(const char *if_match, long mtime, char *mt, size_t mtcap, dbuf *im, const char **extra, int *ne) {
  if (mtime > 0) { snprintf(mt, mtcap, "X-OC-Mtime: %ld", mtime); extra[(*ne)++] = mt; }
  if (if_match && !*if_match) extra[(*ne)++] = "If-None-Match: *";
  else if (if_match) { db_puts(im, "If-Match: "); db_puts(im, if_match); extra[(*ne)++] = im->p; }
}

/* the new version from a PUT or MOVE reply. OC-FileId is the padded id + instance id
 * ("00000123oc5xyz"); oc:fileid is the number, so hand back the number. */
static void put_results(const dav_resp *r, char **etag, char **fileid) {
  if (etag) { char *oe = dav_resp_header(r, "OC-ETag"); *etag = r->etag ? dav_strdup(r->etag) : oe; if (r->etag) free(oe); }
  if (fileid) {
    char *h = dav_resp_header(r, "OC-FileId"), *p = h; size_t n = 0;
    if (p) { while (*p == '0' && isdigit((unsigned char)p[1])) p++; while (isdigit((unsigned char)p[n])) n++; }
    *fileid = p ? dav_strndup(p, n) : NULL;
    free(h);
  }
}

typedef struct { dav_progress_fn fn; void *ctx; long long base, total; } chunkprog;
static int chunk_progress(void *u, long long done, long long total) {
  chunkprog *c = u; (void)total;
  return c->fn ? c->fn(c->ctx, c->base + done, c->total) : 0;
}

static int valid_id(const char *id) {
  const char *p;
  if (!id || !*id || strlen(id) > 100) return 0;
  for (p = id; *p; p++) if (!isalnum((unsigned char)*p) && *p != '-' && *p != '_') return 0;
  return 1;
}

static int put_chunked(dav_session *s, const char *path, FILE *f, long long size, const dav_put_opts *o,
                       long long chunk, char **etag, char **fileid, dav_err *err) {
  char idbuf[80], *dest = dav_files_url(s, path), *have = NULL; const char *id;
  dbuf dir = {0, 0, 0, 0}, dh = {0, 0, 0, 0}, u = {0, 0, 0, 0}, im = {0, 0, 0, 0};
  char tl[64], mt[64]; const char *extra[6]; int ne, rc = 0; long long nchunks, i, done = 0;
  long long *sizes = NULL; dav_resp r;
  if (o && o->upload_id) {
    if (!valid_id(o->upload_id)) { free(dest); return dav_seterr(err, DAV_EARG, 0, "upload id: letters, digits, - and _ only"); }
    id = o->upload_id;
  } else {
    snprintf(idbuf, sizeof idbuf, "ppcdav-%lx-%d-%lx", (unsigned long)time(NULL), (int)getpid(), (unsigned long)random());
    id = idbuf;
  }
  nchunks = (size + chunk - 1) / chunk;
  if (nchunks > 10000) { chunk = (size + 9999) / 10000; nchunks = (size + chunk - 1) / chunk; }
  db_puts(&dir, s->uploads_root); db_puts(&dir, id); db_puts(&dir, "/");
  db_puts(&dh, "Destination: "); db_puts(&dh, dest);
  snprintf(tl, sizeof tl, "OC-Total-Length: %lld", size);
  if (!(sizes = calloc((size_t)nchunks + 1, sizeof *sizes))) { rc = dav_seterr(err, DAV_ENOMEM, 0, "out of memory"); goto out; }

  /* 1. the upload folder (or what an earlier try left in it) */
  extra[0] = dh.p; extra[1] = NULL;
  if ((rc = dav_request(s, "MKCOL", dir.p, NULL, NULL, NULL, 0, extra, 0, &r, err))) goto out;
  if (r.status == 405 && o && o->upload_id) {          /* resuming: which chunks are there? */
    dav_entry *v; int n, k;
    dav_resp_free(&r);
    if ((rc = dav_request(s, "PROPFIND", dir.p, "1", CT_XML, PROPS, sizeof PROPS - 1, NULL, 0, &r, err))) goto out;
    if (r.status == 207 && !dav_files_parse(r.body.p, r.body.n, r.url, dir.p, &v, &n, NULL)) {
      for (k = 0; k < n; k++) {
        long long c = strtoll(v[k].path, &have, 10);
        if (!v[k].dir && *v[k].path && have && !*have && c >= 1 && c <= nchunks) sizes[c] = v[k].size;
      }
      dav_entries_free(v, n);
    }
    have = NULL;
  } else if (r.status != 201) { rc = status_or(r.status, "MKCOL upload", err); dav_resp_free(&r); goto out; }
  dav_resp_free(&r);

  /* 2. the chunks */
  for (i = 1; i <= nchunks; i++) {
    long long off = (i - 1) * chunk, len = size - off < chunk ? size - off : chunk;
    dav_xfer x; chunkprog cp; char num[24];
    if (sizes[i] == len) { done += len; continue; }      /* uploaded by an earlier try */
    memset(&x, 0, sizeof x);
    cp.fn = o ? o->progress : NULL; cp.ctx = o ? o->pctx : NULL; cp.base = done; cp.total = size;
    x.in = f; x.in_off = off; x.in_len = len; x.progress = chunk_progress; x.pctx = &cp;
    snprintf(num, sizeof num, "%lld", i);
    db_puts(&u, dir.p); db_puts(&u, num);
    extra[0] = dh.p; extra[1] = tl; extra[2] = NULL;
    rc = dav_request_x(s, "PUT", u.p, NULL, "application/octet-stream", NULL, 0, extra, 0, &x, &r, err);
    db_free(&u);
    if (!rc && r.status != 201 && r.status != 204) rc = status_or(r.status, "PUT chunk", err);
    dav_resp_free(&r);
    if (rc) goto out;                                     /* the folder stays: resume later */
    done += len;
  }

  /* 3. put them together. Conditions on a MOVE apply to its source (the upload), so the
   * destination's are spelled the WebDAV way: Overwrite: F for "only if new", and a tagged
   * If header naming the destination for "only this version". */
  ne = 0;
  db_puts(&u, dir.p); db_puts(&u, ".file");
  extra[ne++] = dh.p; extra[ne++] = tl;
  if (o && o->mtime > 0) { snprintf(mt, sizeof mt, "X-OC-Mtime: %ld", o->mtime); extra[ne++] = mt; }
  if (o && o->if_match && !*o->if_match) extra[ne++] = "Overwrite: F";
  else if (o && o->if_match) { db_puts(&im, "If: <"); db_puts(&im, dest); db_puts(&im, "> (["); db_puts(&im, o->if_match); db_puts(&im, "])"); extra[ne++] = im.p; }
  extra[ne] = NULL;
  { int keep = s->timeout; if (s->timeout < 600) s->timeout = 600;    /* big files take a while */
    rc = dav_request(s, "MOVE", u.p, NULL, NULL, NULL, 0, extra, 0, &r, err);
    s->timeout = keep; }
  db_free(&u);
  if (!rc && r.status != 201 && r.status != 204) {
    rc = status_or(r.status, "MOVE upload", err);
    if (rc == DAV_ECONFLICT || rc == DAV_ENOTFOUND) dav_files_put_abort(s, id, NULL);   /* final: clean up */
  }
  if (!rc) put_results(&r, etag, fileid);
  dav_resp_free(&r);
out:
  free(dest); free(sizes); db_free(&dir); db_free(&dh); db_free(&u); db_free(&im);
  return rc;
}

int dav_files_put_abort(dav_session *s, const char *upload_id, dav_err *err) {
  dbuf u = {0, 0, 0, 0}; dav_resp r; int rc;
  if (!s->uploads_root) return dav_seterr(err, DAV_EUNSUPPORTED, 0, "no chunked uploads on this server");
  if (!valid_id(upload_id)) return dav_seterr(err, DAV_EARG, 0, "bad upload id");
  db_puts(&u, s->uploads_root); db_puts(&u, upload_id); db_puts(&u, "/");
  rc = dav_request(s, "DELETE", u.p, NULL, NULL, NULL, 0, NULL, 0, &r, err);
  db_free(&u);
  if (!rc && r.status != 404 && r.status != 410) rc = status_or(r.status, "DELETE upload", err);
  dav_resp_free(&r);
  return rc;
}

int dav_files_put(dav_session *s, const char *path, const char *local, const dav_put_opts *o,
                  char **etag, char **fileid, dav_err *err) {
  struct stat st; FILE *f; long long size, chunk; int rc;
  if (etag) *etag = NULL;
  if (fileid) *fileid = NULL;
  if ((rc = need_root(s, err))) return rc;
  if (stat(local, &st) || !S_ISREG(st.st_mode)) return dav_seterr(err, DAV_EIO, 0, "can't read %s", local);
  if (!(f = fopen(local, "rb"))) return dav_seterr(err, DAV_EIO, 0, "can't read %s", local);
  size = (long long)st.st_size;
  chunk = o ? o->chunk_size : 0;
  if (chunk == 0) chunk = 10 * MB;
  if (chunk > 0 && chunk < 5 * MB) chunk = 5 * MB;
  if (chunk > 0 && size > chunk && s->uploads_root)
    rc = put_chunked(s, path, f, size, o, chunk, etag, fileid, err);
  else {
    dav_xfer x; dav_resp r; char *url = dav_files_url(s, path), mt[64]; dbuf im = {0, 0, 0, 0};
    const char *extra[4]; int ne = 0;
    put_conditions(o ? o->if_match : NULL, o ? o->mtime : 0, mt, sizeof mt, &im, extra, &ne);
    extra[ne] = NULL;
    memset(&x, 0, sizeof x);
    x.in = f; x.in_off = 0; x.in_len = size;
    if (o) { x.progress = o->progress; x.pctx = o->pctx; }
    rc = dav_request_x(s, "PUT", url, NULL, "application/octet-stream", NULL, 0, extra, 0, &x, &r, err);
    free(url); db_free(&im);
    if (!rc && r.status != 201 && r.status != 204) rc = status_or(r.status, "PUT", err);
    if (!rc) put_results(&r, etag, fileid);
    dav_resp_free(&r);
  }
  fclose(f);
  return rc;
}

/* ---- folders, moves, deletes ---- */

int dav_files_mkdir(dav_session *s, const char *path, dav_err *err) {
  dav_resp r; char *url; int rc;
  if ((rc = need_root(s, err))) return rc;
  url = dav_files_url(s, path);
  rc = dav_request(s, "MKCOL", url, NULL, NULL, NULL, 0, NULL, 0, &r, err);
  free(url);
  if (!rc && r.status != 201) rc = status_or(r.status, "MKCOL", err);
  dav_resp_free(&r);
  return rc;
}

int dav_files_mkdirs(dav_session *s, const char *path, dav_err *err) {
  int rc = dav_files_mkdir(s, path, err);
  if (rc == DAV_ECONFLICT) return 0;
  if (rc == DAV_ENOTFOUND) {
    char *parent = dav_strdup(path), *sl = strrchr(parent, '/');
    if (!sl) { free(parent); return rc; }
    *sl = 0;
    rc = dav_files_mkdirs(s, parent, err);
    free(parent);
    if (!rc) { rc = dav_files_mkdir(s, path, err); if (rc == DAV_ECONFLICT) rc = 0; }
  }
  return rc;
}

static int move_copy(dav_session *s, const char *method, const char *from, const char *to, int overwrite,
                     const char *if_match, dav_err *err) {
  dav_resp r; char *src, *dst; dbuf dh = {0, 0, 0, 0}, im = {0, 0, 0, 0}; const char *extra[4]; int rc, ne = 0;
  if ((rc = need_root(s, err))) return rc;
  src = dav_files_url(s, from); dst = dav_files_url(s, to);
  db_puts(&dh, "Destination: "); db_puts(&dh, dst);
  extra[ne++] = dh.p;
  extra[ne++] = overwrite ? "Overwrite: T" : "Overwrite: F";
  if (if_match && *if_match) { db_puts(&im, "If-Match: "); db_puts(&im, if_match); extra[ne++] = im.p; }
  extra[ne] = NULL;
  rc = dav_request(s, method, src, NULL, NULL, NULL, 0, extra, 0, &r, err);
  if (!rc && r.status != 201 && r.status != 204) rc = status_or(r.status, method, err);
  dav_resp_free(&r); free(src); free(dst); db_free(&dh); db_free(&im);
  return rc;
}
int dav_files_move(dav_session *s, const char *from, const char *to, int overwrite, const char *if_match, dav_err *err) {
  return move_copy(s, "MOVE", from, to, overwrite, if_match, err);
}
int dav_files_copy(dav_session *s, const char *from, const char *to, int overwrite, dav_err *err) {
  return move_copy(s, "COPY", from, to, overwrite, NULL, err);
}

int dav_files_delete(dav_session *s, const char *path, const char *if_match, dav_err *err) {
  dav_resp r; char *url; dbuf im = {0, 0, 0, 0}; const char *extra[2] = { NULL, NULL }; int rc;
  if ((rc = need_root(s, err))) return rc;
  if (!path || !*path) return dav_seterr(err, DAV_EARG, 0, "won't delete the whole files folder");
  url = dav_files_url(s, path);
  if (if_match && *if_match) { db_puts(&im, "If-Match: "); db_puts(&im, if_match); extra[0] = im.p; }
  rc = dav_request(s, "DELETE", url, NULL, NULL, NULL, 0, extra, 0, &r, err);
  free(url); db_free(&im);
  if (!rc && r.status != 204 && r.status != 200 && r.status != 404 && r.status != 410) rc = status_or(r.status, "DELETE", err);
  dav_resp_free(&r);
  return rc;
}

int dav_files_quota(dav_session *s, long long *used, long long *avail, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\"><d:prop><d:quota-used-bytes/><d:quota-available-bytes/></d:prop></d:propfind>";
  dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, rc;
  *used = 0; *avail = -1;
  if ((rc = need_root(s, err))) return rc;
  if ((rc = dav_request(s, "PROPFIND", s->files_root, "0", CT_XML, body, sizeof body - 1, NULL, 0, &r, err))) return rc;
  if (r.status != 207) { rc = status_or(r.status, "PROPFIND quota", err); dav_resp_free(&r); return rc; }
  if (!(rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) {
    if (nv && v[0].ok) {
      char *a = ptext(v[0].ok, NS_DAV, "quota-used-bytes"), *b = ptext(v[0].ok, NS_DAV, "quota-available-bytes");
      if (*a) *used = strtoll(a, NULL, 10);
      if (*b) *avail = strtoll(b, NULL, 10);
      free(a); free(b);
    }
    dav_msresp_free(v, nv); dav_xml_free(doc);
  }
  dav_resp_free(&r);
  return rc;
}

/* ---- the trash (Nextcloud's "Deleted files") ---- */
#define NS_NC "http://nextcloud.org/ns"

/* .../remote.php/dav/files/<id>/ -> .../remote.php/dav/trashbin/<id>/<leaf> */
static char *trash_url(dav_session *s, const char *leaf) {
  const char *at = s->files_root ? strstr(s->files_root, "/remote.php/dav/files/") : NULL; dbuf b = {0, 0, 0, 0};
  if (!at) return NULL;
  db_put(&b, s->files_root, (size_t)(at - s->files_root)); db_puts(&b, "/remote.php/dav/trashbin/"); db_puts(&b, at + 22);
  db_puts(&b, leaf);
  return db_take(&b);
}
void dav_trash_free(dav_trash_item *v, int n) {
  int i;
  for (i = 0; i < n; i++) { free(v[i].name); free(v[i].original); free(v[i].href); }
  free(v);
}
int dav_trash_list(dav_session *s, dav_trash_item **out, int *nout, dav_err *err) {
  static const char body[] = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    "<d:propfind xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\"><d:prop>"
    "<d:resourcetype/><d:getcontentlength/><oc:size/><nc:trashbin-filename/><nc:trashbin-original-location/>"
    "<nc:trashbin-deletion-time/></d:prop></d:propfind>";
  char *url = trash_url(s, "trash/"); dav_resp r; dav_xnode *doc; dav_msresp *v; int nv, i, n = 0, rc;
  *out = NULL; *nout = 0;
  if (!url) return dav_seterr(err, DAV_EUNSUPPORTED, 0, "the trash needs Nextcloud");
  rc = dav_request(s, "PROPFIND", url, "1", CT_XML, body, sizeof body - 1, NULL, 0, &r, err);
  if (rc) { free(url); return rc; }
  if (r.status != 207) { rc = status_or(r.status, "PROPFIND trash", err); dav_resp_free(&r); free(url); return rc; }
  if ((rc = dav_multistatus(r.body.p, r.body.n, r.url, &doc, &v, &nv, err))) { dav_resp_free(&r); free(url); return rc; }
  *out = calloc((size_t)(nv ? nv : 1), sizeof **out);
  for (i = 0; i < nv; i++) {
    const dav_xnode *ok = v[i].ok, *rt; char *t; dav_trash_item *e = &(*out)[n];
    if (!ok || dav_url_same(v[i].href, url)) continue;         /* (the trash itself) */
    e->href = dav_strdup(v[i].href);
    e->name = ptext(ok, NS_NC, "trashbin-filename");
    e->original = ptext(ok, NS_NC, "trashbin-original-location");
    t = ptext(ok, NS_NC, "trashbin-deletion-time"); e->deleted = strtol(t, NULL, 10); free(t);
    rt = dav_x_child(ok, NS_DAV, "resourcetype");
    e->dir = rt && dav_x_child(rt, NS_DAV, "collection");
    t = ptext(ok, e->dir ? NS_OC : NS_DAV, e->dir ? "size" : "getcontentlength"); e->size = *t ? strtoll(t, NULL, 10) : -1; free(t);
    if (!*e->name) { char *d = dpath(e->href); free(e->name); e->name = dav_strdup(strrchr(d, '/') ? strrchr(d, '/') + 1 : d); free(d); }
    n++;
  }
  *nout = n;
  dav_msresp_free(v, nv); dav_xml_free(doc); dav_resp_free(&r); free(url);
  return 0;
}
int dav_trash_restore(dav_session *s, const char *href, dav_err *err) {
  char *leaf = dpath(href), *base, *dest; dbuf dh = {0, 0, 0, 0}; const char *extra[2]; dav_resp r; int rc;
  const char *name = strrchr(leaf, '/') ? strrchr(leaf, '/') + 1 : leaf; char *enc = dav_path_encode(name);
  base = trash_url(s, "restore/");
  if (!base) { free(leaf); free(enc); return dav_seterr(err, DAV_EUNSUPPORTED, 0, "the trash needs Nextcloud"); }
  db_puts(&dh, base); db_puts(&dh, enc); dest = db_take(&dh);
  db_puts(&dh, "Destination: "); db_puts(&dh, dest);
  extra[0] = dh.p; extra[1] = NULL;
  rc = dav_request(s, "MOVE", href, NULL, NULL, NULL, 0, extra, 0, &r, err);
  if (!rc && r.status != 201 && r.status != 204) rc = status_or(r.status, "restore", err);
  dav_resp_free(&r); db_free(&dh); free(dest); free(base); free(leaf); free(enc);
  return rc;
}
int dav_trash_delete(dav_session *s, const char *href, dav_err *err) {
  dav_resp r; int rc = dav_request(s, "DELETE", href, NULL, NULL, NULL, 0, NULL, 0, &r, err);
  if (!rc && r.status != 204 && r.status != 200 && r.status != 404) rc = status_or(r.status, "delete for good", err);
  dav_resp_free(&r);
  return rc;
}

/* ---- public links (OCS) ---- */

void dav_share_free(dav_share *sh) {
  if (!sh) return;
  free(sh->id); free(sh->url); free(sh->path); free(sh->expires);
  memset(sh, 0, sizeof *sh);
}

static char *jstr(const dav_json *o, const char *key) {
  const dav_json *v = dav_json_get(o, key);
  if (v && (v->type == DAV_JSON_STRING || v->type == DAV_JSON_NUMBER) && v->str) return dav_strdup(v->str);
  return dav_strdup("");
}

/* One OCS request; *data = ocs.data on success (inside *root, which the caller frees). */
static int ocs(dav_session *s, const char *method, const char *tail, const char *form,
               dav_json **root, const dav_json **data, dav_err *err) {
  static const char *const extra[] = { "OCS-APIRequest: true", "Accept: application/json", NULL };
  dbuf u = {0, 0, 0, 0}; dav_resp r; int rc; const dav_json *ocsj, *meta; double code = 0;
  *root = NULL; *data = NULL;
  if (!s->nc_base) return dav_seterr(err, DAV_EUNSUPPORTED, 0, "share links need Nextcloud");
  db_puts(&u, s->nc_base); db_puts(&u, "ocs/v2.php/apps/files_sharing/api/v1/shares"); db_puts(&u, tail);
  rc = dav_request(s, method, u.p, NULL, form ? "application/x-www-form-urlencoded" : NULL,
                   form, form ? strlen(form) : 0, extra, 0, &r, err);
  db_free(&u);
  if (rc) return rc;
  *root = dav_json_parse(r.body.p ? r.body.p : "", r.body.n);
  ocsj = *root ? dav_json_get(*root, "ocs") : NULL;
  meta = ocsj ? dav_json_get(ocsj, "meta") : NULL;
  if (meta) dav_json_num(meta, "statuscode", &code);
  if (r.status >= 200 && r.status < 300 && ocsj && (code == 100 || code == 200)) *data = dav_json_get(ocsj, "data");
  else {
    const char *m = meta ? dav_json_str(meta, "message") : NULL;
    long st = r.status >= 300 ? r.status : (long)code;
    if (st == 404) rc = dav_seterr(err, DAV_ENOTFOUND, st, "share: %s", m && *m ? m : "not found");
    else if (st == 429) rc = dav_seterr(err, DAV_EBUSY, st, "share: Nextcloud is limiting new links for now (429)");
    else if (st == 401 || st == 403) rc = dav_seterr(err, DAV_EAUTH, st, "share: %s", m && *m ? m : "not allowed");
    else rc = dav_seterr(err, *root ? DAV_EHTTP : DAV_EPARSE, st, "share: %s", m && *m ? m : "unexpected reply");
    dav_json_free(*root); *root = NULL;
  }
  dav_resp_free(&r);
  return rc;
}

static void share_from(const dav_json *d, dav_share *out) {
  out->id = jstr(d, "id"); out->url = jstr(d, "url"); out->path = jstr(d, "path"); out->expires = jstr(d, "expiration");
}

int dav_share_link(dav_session *s, const char *path, const char *password, const char *expire,
                   int reuse, dav_share *out, dav_err *err) {
  dbuf q = {0, 0, 0, 0}, sp = {0, 0, 0, 0}; dav_json *root; const dav_json *d; int rc;
  memset(out, 0, sizeof *out);
  while (path && *path == '/') path++;
  db_puts(&sp, "/"); db_puts(&sp, path ? path : "");
  if (reuse) {
    db_puts(&q, "?format=json"); dav_form_add(&q, "path", sp.p); db_puts(&q, "&reshares=false");
    rc = ocs(s, "GET", q.p, NULL, &root, &d, err);
    db_free(&q);
    if (rc && rc != DAV_ENOTFOUND) { db_free(&sp); return rc; }
    if (!rc) {
      const dav_json *it;
      for (it = d && d->type == DAV_JSON_ARRAY ? d->kids : NULL; it; it = it->next) {
        double t = -1; dav_json_num(it, "share_type", &t);
        if (t == 3 && !password && !expire) { share_from(it, out); break; }
      }
      dav_json_free(root);
      if (out->url && *out->url) { db_free(&sp); return 0; }
      dav_share_free(out);
    }
  }
  dav_form_add(&q, "path", sp.p);
  dav_form_add(&q, "shareType", "3");
  dav_form_add(&q, "permissions", "1");
  if (password && *password) dav_form_add(&q, "password", password);
  if (expire && *expire) dav_form_add(&q, "expireDate", expire);
  rc = ocs(s, "POST", "?format=json", q.p, &root, &d, err);
  if (q.p) memset(q.p, 0, q.n);                        /* may hold the link's password */
  db_free(&q); db_free(&sp);
  if (rc) return rc;
  if (d && d->type == DAV_JSON_OBJECT) share_from(d, out);
  dav_json_free(root);
  if (!out->url || !*out->url) { dav_share_free(out); return dav_seterr(err, DAV_EPARSE, 0, "share: no link in the reply"); }
  return 0;
}

int dav_share_delete(dav_session *s, const char *id, dav_err *err) {
  dbuf t = {0, 0, 0, 0}; dav_json *root; const dav_json *d; int rc; const char *p;
  if (!id || !*id) return dav_seterr(err, DAV_EARG, 0, "no share id");
  for (p = id; *p; p++) if (!isalnum((unsigned char)*p)) return dav_seterr(err, DAV_EARG, 0, "bad share id");
  db_puts(&t, "/"); db_puts(&t, id); db_puts(&t, "?format=json");
  rc = ocs(s, "DELETE", t.p, NULL, &root, &d, err);
  db_free(&t);
  dav_json_free(root);
  return rc;
}
