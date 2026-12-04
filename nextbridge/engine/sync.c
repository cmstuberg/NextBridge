/* NextBridge two-way folder sync. See sync.h. */
#include "sync.h"
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/file.h>
#include <sys/attr.h>
#include <sys/param.h>
#include <sys/mount.h>

#define TMPNAME ".nextbridge-tmp"
#define SAME_BYTES_MAX (4LL * 1024 * 1024)   /* compare bytes up to this size, else size + time */

/* ---------------------------------------------------------------------------------------- */
/* names */

char *nb_nfc(const char *s) {
  CFMutableStringRef m = CFStringCreateMutable(NULL, 0); CFIndex cap; char *o;
  CFStringAppendCString(m, s, kCFStringEncodingUTF8);
  CFStringNormalize(m, kCFStringNormalizationFormC);
  cap = CFStringGetMaximumSizeForEncoding(CFStringGetLength(m), kCFStringEncodingUTF8) + 1;
  o = malloc((size_t)cap);
  if (!CFStringGetCString(m, o, cap, kCFStringEncodingUTF8)) strcpy(o, s);
  CFRelease(m);
  return o;
}

int nb_ignored(const char *n) {
  static const char *exact[] = { ".DS_Store", ".localized", "Icon\r", ".Trashes", ".fseventsd", ".Spotlight-V100",
                                 ".TemporaryItems", ".htaccess", TMPNAME, ".nextbridge-trash", NULL };
  int i;
  for (i = 0; exact[i]; i++) if (!strcmp(n, exact[i])) return 1;
  return !strncmp(n, "._", 2) || !strncmp(n, "~$", 2) || !strncmp(n, ".~lock.", 7) || !*n;
}

static char *dupstr(const char *s) { return strdup(s ? s : ""); }
static char *join(const char *a, const char *b) {
  size_t la = strlen(a), lb = strlen(b); char *o = malloc(la + lb + 2);
  if (!la) { memcpy(o, b, lb + 1); return o; }
  if (!lb) { memcpy(o, a, la + 1); return o; }
  memcpy(o, a, la); o[la] = '/'; memcpy(o + la + 1, b, lb + 1);
  return o;
}
static const char *base_name(const char *p) { const char *s = strrchr(p, '/'); return s ? s + 1 : p; }
static int under(const char *p, const char *dir) {   /* p is strictly below dir */
  size_t n = strlen(dir);
  return n && !strncmp(p, dir, n) && p[n] == '/';
}

/* ---------------------------------------------------------------------------------------- */
/* entries: one per path (NFC, relative), with what each side has and the recorded base */

typedef struct ent {
  char *path, *lname;           /* lname: the local name on disk (relative), when local */
  int l_has, l_dir, l_ph; unsigned long long l_ino; long long l_size; long l_mtime;   /* l_ph: a placeholder */
  int r_has, r_dir; char *r_etag, *r_fileid, *rname; long long r_size; long r_mtime; int r_pruned;   /* rname: as named there */
  int b_has, b_dir, b_ph; unsigned long long b_ino; long long b_lsize; long b_lmtime;
  char *b_etag, *b_fileid; long long b_rsize; long b_rmtime;
  int done, touched, lsub, rsub, act, skip;
  struct ent *hnext;
} ent;

typedef struct { ent **b; size_t nb, n; } emap;
static unsigned long hstr(const char *s) { unsigned long h = 5381; while (*s) h = h * 33 + (unsigned char)*s++; return h; }
static void emap_grow(emap *m) {
  size_t nb = m->nb ? m->nb * 4 : 1024, i; ent **b = calloc(nb, sizeof *b);
  for (i = 0; i < m->nb; i++) { ent *e = m->b[i], *n; for (; e; e = n) { n = e->hnext; e->hnext = b[hstr(e->path) % nb]; b[hstr(e->path) % nb] = e; } }
  free(m->b); m->b = b; m->nb = nb;
}
static ent *find(emap *m, const char *path) {
  ent *e;
  if (!m->nb) return NULL;
  for (e = m->b[hstr(path) % m->nb]; e; e = e->hnext) if (!strcmp(e->path, path)) return e;
  return NULL;
}
static ent *get(emap *m, const char *path) {
  ent *e = find(m, path); unsigned long h;
  if (e) return e;
  if (m->n >= m->nb) emap_grow(m);
  e = calloc(1, sizeof *e);
  e->path = dupstr(path); e->lname = dupstr(""); e->r_etag = dupstr(""); e->r_fileid = dupstr(""); e->rname = dupstr("");
  e->b_etag = dupstr(""); e->b_fileid = dupstr("");
  h = hstr(path) % m->nb; e->hnext = m->b[h]; m->b[h] = e; m->n++;
  return e;
}
static void setstr(char **f, const char *v) { char *n = dupstr(v); free(*f); *f = n; }

/* ---------------------------------------------------------------------------------------- */
/* the run */

typedef struct ctx {
  dav_session *s; const nb_sync_opts *o; nb_sync_result *res; dav_err *err;
  emap m;
  ent **v; size_t nv;           /* sorted by path */
  char lroot[1024], rroot[1024], mac[64], trash[1024], tmpdir[1100];
  FILE *journal;
  int tmpn, stopped, begun, lockfd;
  int fullwalk; char *exsig;   /* the excludes changed since the last sync: walk everything once */
} ctx;

static void logf_(ctx *c, const char *fmt, ...) {
  char l[1400]; va_list ap;
  if (!c->o->log) return;
  va_start(ap, fmt); vsnprintf(l, sizeof l, fmt, ap); va_end(ap);
  c->o->log(c->o->logctx, l);
}
static int fail(ctx *c, int code, const char *fmt, ...) {
  va_list ap;
  if (c->err) { c->err->code = code; c->err->http = 0; va_start(ap, fmt); vsnprintf(c->err->msg, sizeof c->err->msg, fmt, ap); va_end(ap); }
  return code;
}
/* fault injection: a nonzero answer stops the run as a crash would */
static int fault(ctx *c, int after) {
  if (c->o->fault && c->o->fault(c->o->faultctx, after)) { c->stopped = 1; return 1; }
  return 0;
}

/* tell the caller what happened ("begin" first, once, before the first change of a run) */
static void emit(ctx *c, const char *kind, const char *path) {
  if (!c->o->event) return;
  if (!c->begun) { c->begun = 1; c->o->event(c->o->eventctx, "begin", ""); }
  c->o->event(c->o->eventctx, kind, path);
}
/* room for size more bytes on the local disk, keeping the reserve free? */
static int room_for(ctx *c, long long size) {
  struct statfs sf; long long reserve = c->o->reserve ? c->o->reserve : 512LL * 1024 * 1024;
  if (reserve < 0 || statfs(c->lroot, &sf)) return 1;
  return (long long)sf.f_bavail * (long long)sf.f_bsize - size > reserve;
}

static char *lpath(ctx *c, const char *rel) { return join(c->lroot, rel); }
static char *rpath(ctx *c, const char *rel) { return join(c->rroot, rel); }
/* e's remote path: its name there when the server has it (maybe not NFC), else its key */
static char *rp_of(ctx *c, ent *e) { return rpath(c, e->r_has && *e->rname ? e->rname : e->path); }

/* ---- state: snapshot + journal, lines "F|D|X \t path \t ino \t lsize \t lmtime \t fileid \t etag \t rsize \t rmtime" ---- */
static void esc(FILE *f, const char *s) {
  for (; *s; s++) {
    if (*s == '%' || *s == '\t' || *s == '\n' || *s == '\r') fprintf(f, "%%%02X", (unsigned char)*s);
    else fputc(*s, f);
  }
}
static void unesc(char *s) {
  char *o = s;
  for (; *s; s++) {
    if (*s == '%' && isxdigit((unsigned char)s[1]) && isxdigit((unsigned char)s[2])) { char h[3] = { s[1], s[2], 0 }; *o++ = (char)strtol(h, NULL, 16); s += 2; }
    else *o++ = *s;
  }
  *o = 0;
}
static void put_record(FILE *f, ent *e) {
  if (!e->b_has) { fputs("X\t", f); esc(f, e->path); fputs("\n", f); return; }
  fputs(e->b_dir ? "D\t" : "F\t", f); esc(f, e->path);
  fprintf(f, "\t%llu\t%lld\t%ld\t", e->b_ino, e->b_lsize, e->b_lmtime);
  esc(f, e->b_fileid); fputc('\t', f); esc(f, e->b_etag);
  fprintf(f, "\t%lld\t%ld", e->b_rsize, e->b_rmtime);
  if (e->b_ph) fputs("\tP", f);                          /* a placeholder here (on-demand) */
  fputc('\n', f);
}
static void load_file(ctx *c, const char *path) {
  FILE *f = fopen(path, "r"); char line[8192];
  if (!f) return;
  while (fgets(line, sizeof line, f)) {
    char *fld[10]; int n = 0; char *p = line; ent *e;
    size_t l = strlen(line);
    if (!l || line[l - 1] != '\n') break;                 /* a torn last line (crash mid-write) */
    line[l - 1] = 0;
    while (n < 10) { fld[n++] = p; p = strchr(p, '\t'); if (!p) break; *p++ = 0; }
    if (n < 2) continue;
    unesc(fld[1]);
    e = get(&c->m, fld[1]);
    if (line[0] == 'X') { e->b_has = 0; continue; }
    if (n < 9) continue;
    unesc(fld[5]); unesc(fld[6]);
    e->b_has = 1; e->b_dir = line[0] == 'D';
    e->b_ino = strtoull(fld[2], NULL, 10); e->b_lsize = strtoll(fld[3], NULL, 10); e->b_lmtime = strtol(fld[4], NULL, 10);
    setstr(&e->b_fileid, fld[5]); setstr(&e->b_etag, fld[6]);
    e->b_rsize = strtoll(fld[7], NULL, 10); e->b_rmtime = strtol(fld[8], NULL, 10);
    e->b_ph = n >= 10 && fld[9][0] == 'P';
  }
  fclose(f);
}
static char *spath(ctx *c, const char *name) { return join(c->o->state_dir, name); }
static void journal(ctx *c, ent *e) {
  put_record(c->journal, e);
  fflush(c->journal);
}
static int compact(ctx *c) {
  char *snap = spath(c, "state"), *tmp = spath(c, "state.new"), *jp = spath(c, "journal"); FILE *f; size_t i; int ok = 0;
  if ((f = fopen(tmp, "w"))) {
    for (i = 0; i < c->m.nb; i++) { ent *e; for (e = c->m.b[i]; e; e = e->hnext) if (e->b_has) put_record(f, e); }
    ok = !fflush(f) && !fsync(fileno(f));
    if (fclose(f)) ok = 0;
  }
  if (ok && !rename(tmp, snap)) {
    fclose(c->journal); c->journal = fopen(jp, "w");     /* folded in: start a new journal */
  } else ok = 0;
  free(snap); free(tmp); free(jp);
  return ok ? 0 : fail(c, DAV_EIO, "couldn't save the sync state in %s", c->o->state_dir);
}

/* record the base for e from its current local and remote sides */
static void agree(ctx *c, ent *e) {
  e->b_has = 1; e->b_dir = e->l_dir; e->b_ph = e->l_ph;
  e->b_ino = e->l_ino; e->b_lsize = e->l_size; e->b_lmtime = e->l_mtime;
  setstr(&e->b_fileid, e->r_fileid); setstr(&e->b_etag, e->r_dir ? "" : e->r_etag);
  e->b_rsize = e->r_size; e->b_rmtime = e->r_mtime;
  journal(c, e);
}
static void forget(ctx *c, ent *e) { if (e->b_has) { e->b_has = 0; journal(c, e); } }

/* ---- local scan ---- */
typedef struct {
  u_int32_t len;
  attrreference_t name;
  fsobj_type_t type;
  fsobj_id_t id;
  struct timespec mod;
  char finfo[32];                                         /* Finder info: type, creator, ... */
  off_t size;                                             /* (files only) */
} __attribute__((packed)) bulkent;

/* ---- placeholders: 0-byte files typed NBph, creator NBrg (NextBridge opens them: double-click) ---- */
typedef struct { u_int32_t len; char fi[32]; } __attribute__((packed)) finfobuf;
static int finder_info(const char *path, char *fi) {
  struct attrlist al; finfobuf b;
  memset(&al, 0, sizeof al); al.bitmapcount = ATTR_BIT_MAP_COUNT; al.commonattr = ATTR_CMN_FNDRINFO;
  if (getattrlist(path, &al, &b, sizeof b, FSOPT_NOFOLLOW)) return -1;
  memcpy(fi, b.fi, 32);
  return 0;
}
static int ph_info(const char *fi) { return !memcmp(fi, "NBph", 4) && !memcmp(fi + 4, "NBrg", 4); }
int nb_is_placeholder(const char *path) {
  struct stat st; char fi[32];
  return !lstat(path, &st) && S_ISREG(st.st_mode) && st.st_size == 0 && !finder_info(path, fi) && ph_info(fi);
}
int nb_make_placeholder(const char *path, long mtime) {
  struct attrlist al; char fi[32]; int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return -1;
  close(fd);
  if (finder_info(path, fi)) memset(fi, 0, sizeof fi);
  memcpy(fi, "NBph", 4); memcpy(fi + 4, "NBrg", 4);
  memset(&al, 0, sizeof al); al.bitmapcount = ATTR_BIT_MAP_COUNT; al.commonattr = ATTR_CMN_FNDRINFO;
  if (setattrlist(path, &al, fi, 32, 0)) return -1;
  if (mtime > 0) { struct timeval tv[2]; tv[0].tv_sec = tv[1].tv_sec = mtime; tv[0].tv_usec = tv[1].tv_usec = 0; utimes(path, tv); }
  return 0;
}

static void local_add(ctx *c, const char *rel, int dir, unsigned long long ino, long long size, long mtime, int ph) {
  char *key = nb_nfc(rel); ent *e = get(&c->m, key);
  free(key);
  e->l_has = 1; e->l_dir = dir; e->l_ino = ino; e->l_size = dir ? 0 : size; e->l_mtime = mtime; e->l_ph = !dir && !size && ph;
  setstr(&e->lname, rel);
}
static int scan_plain(ctx *c, const char *rel);
/* one folder per call: names, types, inodes, sizes and times in bulk (HFS+) */
static int scan_dir(ctx *c, const char *rel) {
  struct attrlist al; static char buf[32768]; char *dir = lpath(c, rel); int fd, done = 0; unsigned long count, base, state;
  char **sub = NULL; int nsub = 0, i;
  memset(&al, 0, sizeof al);
  al.bitmapcount = ATTR_BIT_MAP_COUNT;
  al.commonattr = ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_OBJID | ATTR_CMN_MODTIME | ATTR_CMN_FNDRINFO;
  al.fileattr = ATTR_FILE_DATALENGTH;
  if ((fd = open(dir, O_RDONLY, 0)) < 0) { free(dir); return fail(c, DAV_EIO, "can't read the folder %s", rel); }
  while (!done) {
    char *p; unsigned long k;
    count = sizeof buf / 64;
    if (getdirentriesattr(fd, &al, buf, sizeof buf, &count, &base, &state, 0) < 0) {
      close(fd); free(dir);
      return scan_plain(c, rel);                          /* not HFS+: one lstat per name */
    }
    done = count == 0;
    for (p = buf, k = 0; k < count; k++) {
      bulkent *b = (bulkent *)p; const char *name = (char *)&b->name + b->name.attr_dataoffset;
      p += b->len;
      if (nb_ignored(name)) continue;
      if (b->type == 2 /* VDIR */) {
        char *r = join(rel, name);
        local_add(c, r, 1, b->id.fid_objno, 0, b->mod.tv_sec, 0);
        sub = realloc(sub, (nsub + 1) * sizeof *sub); sub[nsub++] = r;
      } else if (b->type == 1 /* VREG */) {
        char *r = join(rel, name);
        local_add(c, r, 0, b->id.fid_objno, (long long)b->size, b->mod.tv_sec, ph_info(b->finfo));
        free(r);
      }                                                   /* links, devices: not synced */
    }
  }
  close(fd); free(dir);
  for (i = 0; i < nsub; i++) { int rc = scan_dir(c, sub[i]); if (rc) { while (i < nsub) free(sub[i++]); free(sub); return rc; } free(sub[i]); }
  free(sub);
  return 0;
}
static int scan_plain(ctx *c, const char *rel) {
  char *dir = lpath(c, rel); DIR *d = opendir(dir); struct dirent *de; int rc = 0;
  if (!d) { free(dir); return fail(c, DAV_EIO, "can't read the folder %s", rel); }
  while (!rc && (de = readdir(d))) {
    struct stat st; char *r, *full;
    if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..") || nb_ignored(de->d_name)) continue;
    r = join(rel, de->d_name); full = lpath(c, r);
    if (!lstat(full, &st)) {
      if (S_ISDIR(st.st_mode)) { local_add(c, r, 1, st.st_ino, 0, st.st_mtime, 0); rc = scan_plain(c, r); }
      else if (S_ISREG(st.st_mode)) { char fi[32]; local_add(c, r, 0, st.st_ino, st.st_size, st.st_mtime, !st.st_size && !finder_info(full, fi) && ph_info(fi)); }
    }
    free(r); free(full);
  }
  closedir(d); free(dir);
  return rc;
}

/* ---- remote scan ---- */
static const char *rrel(ctx *c, const char *path) {     /* path in the files -> relative to the root */
  size_t n = strlen(c->rroot);
  if (!n) return path;
  if (!strncmp(path, c->rroot, n) && (path[n] == '/' || !path[n])) return path[n] ? path + n + 1 : "";
  return NULL;
}
static int excluded(ctx *c, const char *rel) {
  const char *const *x;
  for (x = c->o->exclude; x && *x; x++) if (!strcmp(rel, *x) || under(rel, *x)) return 1;
  return 0;
}
static int on_remote(void *x, const dav_entry *d) {
  ctx *c = x; const char *rel = rrel(c, d->path); ent *e; char *key;
  if (!rel || !*rel || nb_ignored(base_name(rel))) return 0;
  { char *k = nb_nfc(rel); int ex = excluded(c, k); free(k); if (ex) return 0; }   /* synced elsewhere */
  key = nb_nfc(rel); e = get(&c->m, key); free(key);
  setstr(&e->rname, rel);
  e->r_has = 1; e->r_dir = d->dir; setstr(&e->r_etag, d->etag); setstr(&e->r_fileid, d->fileid);
  e->r_size = d->dir ? 0 : d->size; e->r_mtime = d->mtime;
  if (!c->fullwalk && d->dir && e->b_has && e->b_dir && *e->b_etag && !strcmp(e->b_etag, d->etag)) { e->r_pruned = 1; return 0; }
  return 1;
}
/* below a folder skipped for its unchanged etag, the remote side is what was recorded */
static int pruned_above(ctx *c, const char *path) {
  char *p = dupstr(path), *s; int hit = 0;
  while (!hit && (s = strrchr(p, '/'))) { ent *a; *s = 0; a = find(&c->m, p); hit = a && a->r_pruned; }
  free(p);
  return hit;
}
static void fill_pruned(ctx *c, int all) {
  size_t i;
  for (i = 0; i < c->m.nb; i++) {
    ent *e;
    for (e = c->m.b[i]; e; e = e->hnext)
      if (e->b_has && !e->r_has && *e->path && (all || pruned_above(c, e->path))) {
        e->r_has = 1; e->r_dir = e->b_dir; setstr(&e->r_etag, e->b_etag); setstr(&e->r_fileid, e->b_fileid);
        e->r_size = e->b_rsize; e->r_mtime = e->b_rmtime;
      }
  }
}

/* ---- sorting ---- */
static int bypath(const void *a, const void *b) { return strcmp((*(ent *const *)a)->path, (*(ent *const *)b)->path); }
static void sort_all(ctx *c) {
  size_t i, k = 0;
  free(c->v); c->v = malloc((c->m.n + 1) * sizeof *c->v);
  for (i = 0; i < c->m.nb; i++) { ent *e; for (e = c->m.b[i]; e; e = e->hnext) c->v[k++] = e; }
  c->nv = k;
  qsort(c->v, c->nv, sizeof *c->v, bypath);
}

/* ---- moves: carry a subtree's fields from old paths to new ones ---- */
#define SIDE_L 1
#define SIDE_R 2
#define SIDE_B 4
static void carry(ctx *c, ent *from, ent *to, int what) {
  if (what & SIDE_L) {
    to->l_has = from->l_has; to->l_dir = from->l_dir; to->l_ph = from->l_ph; to->l_ino = from->l_ino; to->l_size = from->l_size; to->l_mtime = from->l_mtime;
    from->l_has = 0;
  }
  if (what & SIDE_R) {
    to->r_has = from->r_has; to->r_dir = from->r_dir; setstr(&to->r_etag, from->r_etag); setstr(&to->r_fileid, from->r_fileid);
    setstr(&to->rname, to->path);                         /* moved by us: named as its key there */
    to->r_size = from->r_size; to->r_mtime = from->r_mtime; to->r_pruned = from->r_pruned;
    from->r_has = 0; from->r_pruned = 0;
  }
  if (what & SIDE_B) {
    to->b_has = from->b_has; to->b_dir = from->b_dir; to->b_ph = from->b_ph; to->b_ino = from->b_ino; to->b_lsize = from->b_lsize; to->b_lmtime = from->b_lmtime;
    setstr(&to->b_fileid, from->b_fileid); setstr(&to->b_etag, from->b_etag); to->b_rsize = from->b_rsize; to->b_rmtime = from->b_rmtime;
    if (from->b_has) { from->b_has = 0; journal(c, from); }
    if (to->b_has) journal(c, to);
  }
}
/* moves the fields of old and everything below it to new. For a local move (SIDE_L) the on-disk
 * names follow: the moved item is now newl, the names below it keep their tails. */
static void move_tree(ctx *c, const char *old, const char *new, int what, const char *oldl, const char *newl) {
  size_t i, n = 0, ol = strlen(old), oll = oldl ? strlen(oldl) : 0; ent **list = malloc((c->m.n + 1) * sizeof *list);
  for (i = 0; i < c->m.nb; i++) { ent *e; for (e = c->m.b[i]; e; e = e->hnext) if (!strcmp(e->path, old) || under(e->path, old)) list[n++] = e; }
  for (i = 0; i < n; i++) {
    ent *f = list[i], *t; char *np = f->path[ol] ? join(new, f->path + ol + 1) : dupstr(new);
    t = get(&c->m, np);
    if ((what & SIDE_L) && f->l_has && newl) {
      char *ln;
      if (!strcmp(f->lname, oldl)) ln = dupstr(newl);
      else if (!strncmp(f->lname, oldl, oll) && f->lname[oll] == '/') ln = join(newl, f->lname + oll + 1);
      else ln = dupstr(np);
      setstr(&t->lname, ln); free(ln);
    }
    carry(c, f, t, what);
    free(np);
  }
  free(list);
}

/* ---- local file operations ---- */
static int mkdirs(const char *path) {
  char *p = dupstr(path), *s = p + 1; int rc = 0;
  for (; !rc; s++) {
    if (*s == '/' || !*s) {
      char k = *s; *s = 0;
      if (mkdir(p, 0755) && errno != EEXIST) rc = -1;
      *s = k;
      if (!k) break;
    }
  }
  free(p);
  return rc;
}
static int parent_dirs(const char *file) {
  char *p = dupstr(file), *s = strrchr(p, '/'); int rc = 0;
  if (s && s != p) { *s = 0; rc = mkdirs(p); }
  free(p);
  return rc;
}
static int same_stat(const char *full, int dir, unsigned long long ino, long long size, long mtime) {
  struct stat st;
  if (lstat(full, &st)) return 0;
  if (dir) return S_ISDIR(st.st_mode);
  return S_ISREG(st.st_mode) && (unsigned long long)st.st_ino == ino && st.st_size == size && (long)st.st_mtime == mtime;
}
/* "name (conflicted copy, Mac 2026-12-01 183000).ext", free on disk and on the server */
static char *conflict_name(ctx *c, const char *rel, int dir) {
  char stamp[40], *o = NULL; time_t t = time(NULL); int n;
  const char *bn = base_name(rel), *dot = dir ? NULL : strrchr(bn, '.');
  size_t stem = dot && dot != bn ? (size_t)(dot - rel) : strlen(rel);
  strftime(stamp, sizeof stamp, "%Y-%m-%d %H%M%S", localtime(&t));
  for (n = 1; n < 100; n++) {
    char suffix[160], *full; struct stat st; ent *e;
    if (n == 1) snprintf(suffix, sizeof suffix, " (conflicted copy, %s %s)", c->mac, stamp);
    else snprintf(suffix, sizeof suffix, " (conflicted copy %d, %s %s)", n, c->mac, stamp);
    free(o);
    o = malloc(strlen(rel) + strlen(suffix) + 1);
    memcpy(o, rel, stem); strcpy(o + stem, suffix); strcat(o, rel + stem);
    full = lpath(c, o);
    e = find(&c->m, o);
    if (lstat(full, &st) && !(e && (e->r_has || e->l_has))) { free(full); return o; }
    free(full);
  }
  return o;
}
static int to_trash(ctx *c, const char *full) {
  char *dst = join(c->trash, base_name(full)); int n = 1; struct stat st;
  while (!lstat(dst, &st) && n < 1000) {
    char b[1200]; snprintf(b, sizeof b, "%s/%s %d", c->trash, base_name(full), ++n);
    free(dst); dst = dupstr(b);
  }
  mkdirs(c->trash);
  n = rename(full, dst);
  if (n && errno == EXDEV) {                              /* another disk: its own ignored trash folder */
    char *t2 = join(c->lroot, ".nextbridge-trash"), b[1400];
    mkdirs(t2);
    snprintf(b, sizeof b, "%s/%ld %s", t2, (long)time(NULL), base_name(full));
    n = rename(full, b);
    free(t2);
  }
  free(dst);
  return n;
}
static char *tmpfile_path(ctx *c) {
  char b[64];
  mkdirs(c->tmpdir);
  snprintf(b, sizeof b, "dl-%d-%d", (int)getpid(), ++c->tmpn);
  return join(c->tmpdir, b);
}
static int files_equal(const char *a, const char *b) {
  FILE *fa = fopen(a, "rb"), *fb = fopen(b, "rb"); int eq = fa && fb; char x[8192], y[8192];
  while (eq) {
    size_t na = fread(x, 1, sizeof x, fa), nb = fread(y, 1, sizeof y, fb);
    if (na != nb || memcmp(x, y, na)) eq = 0;
    if (!na) break;
  }
  if (fa) fclose(fa);
  if (fb) fclose(fb);
  return eq;
}

/* ---- steps ---- */
static int net_or_auth(int rc) { return rc == DAV_ENET || rc == DAV_EAUTH || rc == DAV_ENOMEM; }
static void touch(ctx *c, const char *path) {       /* this path and its folders changed in this run */
  char *p = dupstr(path), *s; ent *e;
  if ((e = find(&c->m, p))) e->touched = 1;
  while ((s = strrchr(p, '/'))) { *s = 0; if ((e = find(&c->m, p))) e->touched = 1; }
  if ((e = find(&c->m, ""))) e->touched = 1;
  free(p);
}
static int step_error(ctx *c, ent *e, int rc, const char *what, dav_err *de) {
  if (net_or_auth(rc)) return rc;                      /* the run stops */
  c->res->errors++;
  logf_(c, "%s %s: %s", what, e->path, de ? de->msg : strerror(errno));
  return 0;
}

static int do_upload(ctx *c, ent *e, const char *if_match) {
  char *lp = lpath(c, e->lname), *rp = rp_of(c, e), *etag = NULL, *fid = NULL; dav_put_opts po; dav_err de; int rc;
  memset(&po, 0, sizeof po); memset(&de, 0, sizeof de);
  if (c->o->settle > 0 && time(NULL) - e->l_mtime < c->o->settle) { c->res->deferred++; free(lp); free(rp); return 0; }
  if (!same_stat(lp, 0, e->l_ino, e->l_size, e->l_mtime)) { c->res->deferred++; free(lp); free(rp); return 0; }   /* changed again */
  if (nb_is_placeholder(lp)) { free(lp); free(rp); return 0; }   /* never: an empty stand-in over the real file */
  po.if_match = if_match; po.mtime = e->l_mtime;
  if (fault(c, 0)) { free(lp); free(rp); return DAV_ECANCELED; }
  rc = dav_files_put(c->s, rp, lp, &po, &etag, &fid, &de);
  if (rc == DAV_ENOTFOUND) {                           /* its folder isn't on the server (any more) */
    char *par = dupstr(rp), *sl = strrchr(par, '/');
    if (sl) { *sl = 0; if (!dav_files_mkdirs(c->s, par, &de)) rc = dav_files_put(c->s, rp, lp, &po, &etag, &fid, &de); }
    free(par);
  }
  free(lp); free(rp);
  if (rc == DAV_ECONFLICT) { c->res->deferred++; free(etag); free(fid); return 0; }   /* changed on the server: next run */
  if (rc) { free(etag); free(fid); return step_error(c, e, rc, "upload", &de); }
  if (fault(c, 1)) { free(etag); free(fid); return DAV_ECANCELED; }
  e->r_has = 1; e->r_dir = 0; setstr(&e->r_etag, etag); setstr(&e->r_fileid, fid ? fid : e->r_fileid);
  e->r_size = e->l_size; e->r_mtime = e->l_mtime; e->l_ph = 0;
  agree(c, e); touch(c, e->path);
  c->res->uploaded++; c->res->steps++;
  logf_(c, "up %s", e->path); emit(c, "up", e->path);
  free(etag); free(fid);
  return 0;
}

/* the remote file into place; a local file that changed since the scan becomes a conflicted copy */
static int do_download(ctx *c, ent *e) {
  char *tmp = tmpfile_path(c), *rp = rp_of(c, e), *etag = NULL, *target; dav_err de; int rc; struct stat st;
  const char *rel = e->l_has ? e->lname : e->path;
  memset(&de, 0, sizeof de);
  if (!room_for(c, e->r_size)) {
    c->res->no_space++; logf_(c, "wait %s: not enough free space for it here", e->path);
    free(tmp); free(rp); return 0;
  }
  if (fault(c, 0)) { free(tmp); free(rp); return DAV_ECANCELED; }
  rc = dav_files_get(c->s, rp, tmp, NULL, NULL, NULL, &etag, &de);
  free(rp);
  if (rc) { unlink(tmp); free(tmp); free(etag); return rc == DAV_ENOTFOUND ? (c->res->deferred++, 0) : step_error(c, e, rc, "download", &de); }
  target = lpath(c, rel);
  if (!lstat(target, &st)) {
    int expected = e->l_has && same_stat(target, 0, e->l_ino, e->l_size, e->l_mtime);
    if (!expected) {
      /* something else is there: changed since the scan, or (case-insensitive disk) another name */
      size_t i; int clash = 0;
      if (!e->l_has) for (i = 0; i < c->nv && !clash; i++) { ent *o = c->v[i]; if (o != e && o->l_has && !strcasecmp(o->lname, rel)) clash = 1; }
      if (clash) {
        unlink(tmp); free(tmp); free(target); free(etag);
        c->res->skipped++; e->skip = 1;
        logf_(c, "skip %s: differs only in upper/lower case from a local name (this disk can't hold both)", e->path);
        emit(c, "skip", e->path);
        return 0;
      } else {
        char *cn = conflict_name(c, rel, S_ISDIR(st.st_mode)), *cf = lpath(c, cn);
        rename(target, cf);
        logf_(c, "conflict %s: changed here meanwhile, kept as %s", e->path, cn); emit(c, "conflict", e->path);
        c->res->conflicts++;
        free(cn); free(cf);
      }
    }
  }
  if (parent_dirs(target) || rename(tmp, target)) {
    rc = step_error(c, e, DAV_EIO, "download", NULL);
    unlink(tmp); free(tmp); free(target); free(etag);
    return rc;
  }
  free(tmp);
  { struct timeval tv[2]; tv[0].tv_sec = tv[1].tv_sec = e->r_mtime > 0 ? e->r_mtime : time(NULL); tv[0].tv_usec = tv[1].tv_usec = 0; utimes(target, tv); }
  if (fault(c, 1)) { free(target); free(etag); return DAV_ECANCELED; }
  lstat(target, &st);
  e->l_has = 1; e->l_dir = 0; e->l_ph = 0; e->l_ino = st.st_ino; e->l_size = st.st_size; e->l_mtime = st.st_mtime;
  setstr(&e->lname, rel);
  if (etag && *etag) setstr(&e->r_etag, etag);
  e->r_size = st.st_size;
  agree(c, e); touch(c, e->path);
  c->res->downloaded++; c->res->steps++;
  logf_(c, "down %s", e->path); emit(c, "down", e->path);
  free(target); free(etag);
  return 0;
}

/* same bytes on both sides? (small files: compared; big ones: size and time) */
static int same_bytes(ctx *c, ent *e, int *rc) {
  char *tmp, *rp, *lp; dav_err de; int eq;
  *rc = 0;
  if (e->l_size != e->r_size) return 0;
  if (e->l_size > SAME_BYTES_MAX) return e->l_mtime == e->r_mtime;
  tmp = tmpfile_path(c); rp = rp_of(c, e); lp = lpath(c, e->lname);
  memset(&de, 0, sizeof de);
  *rc = dav_files_get(c->s, rp, tmp, NULL, NULL, NULL, NULL, &de);
  eq = !*rc && files_equal(tmp, lp);
  if (*rc) *rc = step_error(c, e, *rc, "compare", &de);
  unlink(tmp); free(tmp); free(rp); free(lp);
  return eq;
}

/* both changed: the server's copy keeps the name, ours becomes a conflicted copy (uploaded too) */
static int do_conflict(ctx *c, ent *e) {
  char *cn = conflict_name(c, e->lname, e->l_dir), *from = lpath(c, e->lname), *to = lpath(c, cn); ent *k; int rc;
  if (fault(c, 0)) { free(cn); free(from); free(to); return DAV_ECANCELED; }
  if (rename(from, to)) { free(cn); free(from); free(to); return step_error(c, e, DAV_EIO, "conflict", NULL); }
  logf_(c, "conflict %s: both changed; ours is now %s", e->path, cn); emit(c, "conflict", e->path);
  c->res->conflicts++;
  {
    char *key = nb_nfc(cn); struct stat st;
    k = get(&c->m, key); free(key);
    lstat(to, &st);
    k->l_has = 1; k->l_dir = S_ISDIR(st.st_mode); k->l_ino = st.st_ino; k->l_size = k->l_dir ? 0 : st.st_size; k->l_mtime = st.st_mtime;
    setstr(&k->lname, cn);
  }
  free(cn); free(from); free(to);
  e->l_has = 0;
  if (e->r_dir) {
    char *lp = lpath(c, e->path); struct stat st;
    if (mkdirs(lp)) { free(lp); return step_error(c, e, DAV_EIO, "mkdir", NULL); }
    lstat(lp, &st); free(lp);
    e->l_has = 1; e->l_dir = 1; e->l_ino = st.st_ino; e->l_size = 0; e->l_mtime = st.st_mtime; setstr(&e->lname, e->path);
    agree(c, e); touch(c, e->path);
    rc = 0;
  } else rc = do_download(c, e);
  if (rc) return rc;
  if (!k->l_dir) return do_upload(c, k, "");
  return 0;                                              /* a conflicted folder goes up next run */
}

static int do_mkdir_remote(ctx *c, ent *e) {
  char *rp = rpath(c, e->path); dav_err de; int rc;
  memset(&de, 0, sizeof de);
  if (fault(c, 0)) { free(rp); return DAV_ECANCELED; }
  rc = dav_files_mkdirs(c->s, rp, &de); free(rp);
  if (rc) return step_error(c, e, rc, "mkdir", &de);
  if (fault(c, 1)) return DAV_ECANCELED;
  e->r_has = 1; e->r_dir = 1; setstr(&e->r_etag, ""); e->r_size = 0;
  agree(c, e); touch(c, e->path); c->res->folders++; c->res->steps++;
  logf_(c, "mkdir there %s", e->path);
  return 0;
}
static int do_mkdir_local(ctx *c, ent *e) {
  char *lp = lpath(c, e->path); struct stat st;
  if (fault(c, 0)) { free(lp); return DAV_ECANCELED; }
  if (mkdirs(lp) || lstat(lp, &st) || !S_ISDIR(st.st_mode)) { free(lp); return step_error(c, e, DAV_EIO, "mkdir", NULL); }
  free(lp);
  if (fault(c, 1)) return DAV_ECANCELED;
  e->l_has = 1; e->l_dir = 1; e->l_ino = st.st_ino; e->l_size = 0; e->l_mtime = st.st_mtime; setstr(&e->lname, e->path);
  agree(c, e); touch(c, e->path); c->res->folders++; c->res->steps++;
  logf_(c, "mkdir here %s", e->path);
  return 0;
}
static void forget_tree(ctx *c, const char *path) {
  size_t i;
  for (i = 0; i < c->nv; i++) if (!strcmp(c->v[i]->path, path) || under(c->v[i]->path, path)) forget(c, c->v[i]);
}
/* on-demand: a folder gone from Nextcloud loses its placeholders (and .DS_Store) and its emptied folders
 * outright; returns 1 when something real is left (a downloaded file, a link): that goes to the Trash */
static int strip_placeholders(const char *dir) {
  DIR *d = opendir(dir); struct dirent *de; int left = 0;
  if (!d) return 1;
  while ((de = readdir(d))) {
    char *p; struct stat st;
    if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
    p = join(dir, de->d_name);
    if (lstat(p, &st)) left = 1;
    else if (S_ISDIR(st.st_mode)) left |= strip_placeholders(p);
    else if (S_ISREG(st.st_mode) && (!strcmp(de->d_name, ".DS_Store") || nb_is_placeholder(p))) { if (unlink(p)) left = 1; }
    else left = 1;
    free(p);
  }
  closedir(d);
  if (!left && rmdir(dir)) left = 1;
  return left;
}
static int do_delete_local(ctx *c, ent *e, int tree) {
  char *lp = lpath(c, e->lname);
  if (!tree && !same_stat(lp, 0, e->l_ino, e->l_size, e->l_mtime)) { free(lp); c->res->deferred++; return 0; }  /* edited meanwhile */
  if (fault(c, 0)) { free(lp); return DAV_ECANCELED; }
  if (tree && c->o->on_demand && !strip_placeholders(lp)) ;   /* only placeholders: gone, nothing to keep */
  else if (to_trash(c, lp)) { free(lp); return step_error(c, e, DAV_EIO, "trash", NULL); }
  free(lp);
  if (fault(c, 1)) return DAV_ECANCELED;
  if (tree) forget_tree(c, e->path); else forget(c, e);
  touch(c, e->path); c->res->deleted_local++; c->res->steps++;
  logf_(c, "trash here %s", e->path); emit(c, "delete-here", e->path);
  return 0;
}
static int do_delete_remote(ctx *c, ent *e, int tree) {
  char *rp = rp_of(c, e); dav_err de; int rc;
  memset(&de, 0, sizeof de);
  if (fault(c, 0)) { free(rp); return DAV_ECANCELED; }
  rc = dav_files_delete(c->s, rp, tree ? NULL : e->b_etag, &de); free(rp);
  if (rc == DAV_ECONFLICT) { c->res->deferred++; return 0; }   /* edited there meanwhile: next run brings it */
  if (rc) return step_error(c, e, rc, "delete", &de);
  if (fault(c, 1)) return DAV_ECANCELED;
  if (tree) forget_tree(c, e->path); else forget(c, e);
  touch(c, e->path); c->res->deleted_remote++; c->res->steps++;
  logf_(c, "delete there %s", e->path); emit(c, "delete-there", e->path);
  return 0;
}

/* ---- renames ---- */
static int lchanged_file(ent *e) { return e->l_ino != e->b_ino || e->l_size != e->b_lsize || e->l_mtime != e->b_lmtime; }

static int renames(ctx *c) {
  size_t i, j, nk = 0; int rc = 0; ent **k = NULL;
  sort_all(c);
  k = malloc((c->nv + 1) * sizeof *k);
  /* renamed on both sides (gone from both): the server's name wins, ours is renamed to it */
  for (i = 0; i < c->nv && !c->o->send_only; i++) if (c->v[i]->b_has && !c->v[i]->l_has && !c->v[i]->r_has && *c->v[i]->path && *c->v[i]->b_fileid) k[nk++] = c->v[i];
  for (j = 0; j < nk && !rc; j++) {
    ent *y = k[j], *xl = NULL, *xr = NULL; size_t q;
    for (q = 0; q < c->nv && (!xl || !xr); q++) {
      ent *x = c->v[q];
      if (!xl && x->l_has && !x->b_has && x->l_ino == y->b_ino && x->l_dir == y->b_dir &&
          (x->l_dir || (x->l_size == y->b_lsize && x->l_mtime == y->b_lmtime))) xl = x;
      if (!xr && x->r_has && !x->b_has && !strcmp(x->r_fileid, y->b_fileid) && x->r_dir == y->b_dir) xr = x;
    }
    if (!xl || !xr || under(xr->path, xl->path) || under(xl->path, xr->path)) continue;
    if (strcmp(xl->path, xr->path)) {
      char *from = lpath(c, xl->lname), *to = lpath(c, xr->path); struct stat st;
      if (fault(c, 0)) { free(from); free(to); free(k); return DAV_ECANCELED; }
      if (!lstat(to, &st) || parent_dirs(to) || rename(from, to)) { free(from); free(to); continue; }
      free(from); free(to);
      if (fault(c, 1)) { free(k); return DAV_ECANCELED; }
      logf_(c, "renamed on both sides: %s here -> %s (the server's name)", xl->path, xr->path); emit(c, "move-here", xr->path);
      { char *a = dupstr(xl->path), *b = dupstr(xr->path), *al = dupstr(xl->lname);
        move_tree(c, a, b, SIDE_L, al, b); touch(c, a); free(a); free(b); free(al); }
      c->res->moved_local++; c->res->steps++;
    }
    { char *a = dupstr(y->path), *b = dupstr(xr->path);
      move_tree(c, a, b, SIDE_B, NULL, NULL); touch(c, a); touch(c, b); free(a); free(b); }
  }
  /* candidates: recorded paths gone here */
  nk = 0;
  for (i = 0; i < c->nv; i++) if (c->v[i]->b_has && !c->v[i]->l_has && *c->v[i]->path) k[nk++] = c->v[i];
  /* here: a new path whose inode was a recorded path that's gone */
  for (i = 0; i < c->nv && !rc; i++) {
    ent *x = c->v[i], *y = NULL;
    if (!x->l_has || x->b_has || x->r_has || x->done) continue;
    if (!nk) break;
    for (j = 0; j < nk; j++)
      if (k[j]->b_has && !k[j]->l_has && k[j]->b_ino == x->l_ino && k[j]->b_dir == x->l_dir && k[j]->r_has && k[j]->r_dir == k[j]->b_dir) { y = k[j]; break; }
    if (!y || (!x->l_dir && (x->l_size != y->b_lsize || x->l_mtime != y->b_lmtime || strcmp(y->r_etag, y->b_etag)))) continue;
    if (under(x->path, y->path)) continue;               /* moved into itself */
    {
      char *from = rp_of(c, y), *to = rpath(c, x->path); dav_err de; int r;
      memset(&de, 0, sizeof de);
      if (fault(c, 0)) { free(from); free(to); free(k); return DAV_ECANCELED; }
      r = dav_files_move(c->s, from, to, 0, x->l_dir ? NULL : y->b_etag, &de);
      if (r == DAV_ENOTFOUND) {                         /* the new folder isn't there yet */
        char *par = dupstr(to), *sl = strrchr(par, '/');
        if (sl) { *sl = 0; if (!dav_files_mkdirs(c->s, par, &de)) r = dav_files_move(c->s, from, to, 0, x->l_dir ? NULL : y->b_etag, &de); }
        free(par);
      }
      free(from); free(to);
      if (r) { if (net_or_auth(r)) { free(k); return r; } logf_(c, "move there %s -> %s didn't work (%s); copying instead", y->path, x->path, de.msg); continue; }
      if (fault(c, 1)) { free(k); return DAV_ECANCELED; }
      logf_(c, "move there %s -> %s", y->path, x->path); emit(c, "move-there", x->path);
      { char *old = dupstr(y->path), *new = dupstr(x->path);
        move_tree(c, old, new, SIDE_R | SIDE_B, NULL, NULL);
        touch(c, old); touch(c, new); free(old); free(new); }
      c->res->moved_remote++; c->res->steps++;
    }
  }
  /* there: a new remote path whose fileid was a recorded path that's gone (not in send-only) */
  nk = 0;
  for (i = 0; i < c->nv && !c->o->send_only; i++) if (c->v[i]->b_has && !c->v[i]->r_has && *c->v[i]->path) k[nk++] = c->v[i];
  for (i = 0; i < c->nv && !rc; i++) {
    ent *x = c->v[i], *y = NULL;
    if (!x->r_has || x->b_has || x->l_has || !*x->r_fileid) continue;
    if (!nk) break;
    for (j = 0; j < nk; j++)
      if (k[j]->b_has && !k[j]->r_has && !strcmp(k[j]->b_fileid, x->r_fileid) && k[j]->b_dir == x->r_dir && k[j]->l_has && k[j]->l_dir == k[j]->b_dir) { y = k[j]; break; }
    if (!y || (!x->r_dir && (lchanged_file(y) || x->r_size != y->b_rsize))) continue;
    if (under(x->path, y->path)) continue;
    {
      char *from = lpath(c, y->lname), *to = lpath(c, x->path); struct stat st;
      if (fault(c, 0)) { free(from); free(to); free(k); return DAV_ECANCELED; }
      if (!lstat(to, &st) || parent_dirs(to) || rename(from, to)) {
        logf_(c, "move here %s -> %s didn't work; copying instead", y->path, x->path);
        free(from); free(to); continue;
      }
      free(from); free(to);
      if (fault(c, 1)) { free(k); return DAV_ECANCELED; }
      logf_(c, "move here %s -> %s", y->path, x->path); emit(c, "move-here", x->path);
      { char *old = dupstr(y->path), *new = dupstr(x->path), *oldl = dupstr(y->lname);
        move_tree(c, old, new, SIDE_L | SIDE_B, oldl, new); free(oldl);
        touch(c, old); touch(c, new); free(old); free(new); }
      c->res->moved_local++; c->res->steps++;
    }
  }
  free(k);
  return rc;
}

/* ---- planning ---- */
enum { A_NONE, A_AGREE, A_UPLOAD, A_UPLOAD_NEW, A_DOWNLOAD, A_SAME, A_CONFLICT, A_MKDIR_R, A_MKDIR_L,
       A_DEL_L, A_DEL_R, A_DEL_L_TREE, A_DEL_R_TREE, A_FORGET, A_SEND_SAME, A_MAKE_PH, A_UPDATE_PH, A_DROP_PH };

/* files a tree delete removes; here (local) in the mirror only downloaded files count: placeholders hold
 * nothing. (Placeholders deleted here do count when it's Nextcloud's real files that would go.) */
static int count_files_below(ctx *c, const char *path, int here) {
  size_t i; int n = 0;
  for (i = 0; i < c->nv; i++) {
    ent *e = c->v[i];
    if (!under(e->path, path)) continue;
    if (here && c->o->on_demand) { if (e->l_has && !e->l_dir && !e->l_ph) n++; }
    else if (e->b_has && !e->b_dir) n++;
  }
  return n;
}
static void mark_done_below(ctx *c, const char *path) {
  size_t i;
  for (i = 0; i < c->nv; i++) if (under(c->v[i]->path, path)) c->v[i]->done = 1;
}
static void flag_up(ctx *c, const char *path, int side) {
  char *p = dupstr(path), *s; ent *a;
  while ((s = strrchr(p, '/'))) { *s = 0; if ((a = find(&c->m, p))) { if (side == SIDE_L) a->lsub = 1; else a->rsub = 1; } }
  free(p);
}

static int plan(ctx *c, int *deletes) {
  size_t i;
  *deletes = 0;
  /* which folders have changes below them, on which side */
  for (i = 0; i < c->nv; i++) {
    ent *e = c->v[i];
    int lchg = e->l_has && (!e->b_has || e->l_dir != e->b_dir || (!e->l_dir && lchanged_file(e)));
    int rchg = e->r_has && (!e->b_has || e->r_dir != e->b_dir || (!e->r_dir && strcmp(e->r_etag, e->b_etag)));
    if (lchg) flag_up(c, e->path, SIDE_L);
    if (rchg) flag_up(c, e->path, SIDE_R);
  }
  for (i = 0; i < c->nv; i++) {
    ent *e = c->v[i]; int L = e->l_has, R = e->r_has, B = e->b_has, lchg, rchg;
    e->act = A_NONE;
    if (!*e->path || e->done) continue;
    lchg = L && B && (e->l_dir != e->b_dir || (!e->l_dir && lchanged_file(e)));
    rchg = R && B && (e->r_dir != e->b_dir || (!e->r_dir && strcmp(e->r_etag, e->b_etag)));
    if (c->o->exclude && excluded(c, e->path)) { forget(c, e); continue; }   /* synced elsewhere: not ours */
    if (c->o->on_demand && !(L && e->l_dir) && !(R && e->r_dir) && !(B && e->b_dir)) {   /* files of the Finder mirror */
      if (!B) {
        if (L && R) e->act = e->l_ph ? A_AGREE : A_SAME;  /* (a placeholder left from a stopped run: adopt it) */
        else if (L) e->act = e->l_ph ? A_DROP_PH : A_UPLOAD_NEW;
        else if (R) e->act = A_MAKE_PH;                   /* new in Nextcloud: a placeholder, nothing downloads */
        continue;
      }
      if (e->b_ph) {
        if (L && R) {
          if (e->l_ph) { if (rchg) e->act = A_UPDATE_PH; }
          else e->act = rchg ? A_SAME : A_UPLOAD;         /* something was written into it: it goes up */
        } else if (L) e->act = e->l_ph ? A_DROP_PH : A_UPLOAD_NEW;   /* gone from Nextcloud */
        else if (R) { if (rchg) e->act = A_MAKE_PH; else { e->act = A_DEL_R; (*deletes)++; } }   /* placeholder deleted here */
        else e->act = A_FORGET;
        continue;
      }
      /* downloaded: two-way, below; but a delete here meets a change there with a placeholder, and a
       * placeholder where a downloaded file was (freed while the record didn't see it) is just noted */
      if (!L && R && rchg) { e->act = A_MAKE_PH; continue; }
      if (L && e->l_ph) { e->act = R ? A_UPDATE_PH : A_DROP_PH; continue; }
    }
    if (c->o->send_only) {                                /* the Mac sends; nothing comes back */
      if (!B) {
        if (L && R) e->act = e->l_dir != e->r_dir ? A_NONE : e->l_dir ? A_AGREE : A_SEND_SAME;
        else if (L) e->act = e->l_dir ? A_MKDIR_R : A_UPLOAD_NEW;
      } else if (L && R) {
        if (e->l_dir != e->r_dir) e->act = A_NONE;
        else if (!e->l_dir && lchg) e->act = rchg ? A_SEND_SAME : A_UPLOAD;
        else if (rchg) touch(c, e->path);                 /* a change there we leave alone: keep reading this folder,
                                                             so a later change here sees it (not the old record) */
      } else if (L) e->act = e->l_dir ? A_MKDIR_R : A_UPLOAD_NEW;   /* gone from Nextcloud: up again */
      else e->act = A_FORGET;                             /* deleted here: Nextcloud keeps it */
      continue;
    }
    if (!B) {
      if (L && R) e->act = e->l_dir && e->r_dir ? A_AGREE : (!e->l_dir && !e->r_dir ? A_SAME : A_CONFLICT);
      else if (L) e->act = e->l_dir ? A_MKDIR_R : A_UPLOAD_NEW;
      else if (R) e->act = e->r_dir ? A_MKDIR_L : A_DOWNLOAD;
      continue;
    }
    if (L && R) {
      if (e->l_dir != e->r_dir) e->act = A_CONFLICT;
      else if (e->l_dir) { if (!e->b_dir) e->act = A_AGREE; }
      else if (lchg && rchg) e->act = A_SAME;
      else if (lchg) e->act = A_UPLOAD;
      else if (rchg) e->act = A_DOWNLOAD;
    } else if (L && !R && c->o->restore_deletes) {      /* "put them back": up again */
      e->act = e->l_dir ? A_MKDIR_R : A_UPLOAD_NEW;
    } else if (!L && R && c->o->restore_deletes) {      /* down again */
      e->act = e->r_dir ? A_MKDIR_L : A_DOWNLOAD;
    } else if (L && !R) {                                 /* gone there */
      if (e->l_dir) {
        if (e->lsub) e->act = A_MKDIR_R;                  /* new or edited things below: keep the folder */
        else { e->act = A_DEL_L_TREE; *deletes += count_files_below(c, e->path, 1); mark_done_below(c, e->path); }
      } else if (lchg) e->act = A_UPLOAD_NEW;             /* edited here: the edit wins */
      else { e->act = A_DEL_L; (*deletes)++; }
    } else if (!L && R) {                                 /* gone here */
      if (e->r_dir) {
        if (e->rsub) e->act = A_MKDIR_L;
        else { e->act = A_DEL_R_TREE; *deletes += count_files_below(c, e->path, 0); mark_done_below(c, e->path); }
      } else if (rchg) e->act = A_DOWNLOAD;
      else { e->act = A_DEL_R; (*deletes)++; }
    } else e->act = A_FORGET;                             /* gone on both sides */
  }
  return 0;
}

/* send-only, both changed: Nextcloud's version moves aside as a conflicted copy there; ours goes up */
static int do_send_conflict(ctx *c, ent *e) {
  char *cn, *from, *to; dav_err de; int rc, n;
  char stamp[40]; time_t t = time(NULL);
  const char *bn = base_name(e->path), *dot = strrchr(bn, '.'); size_t stem = dot && dot != bn ? (size_t)(dot - e->path) : strlen(e->path);
  memset(&de, 0, sizeof de);
  strftime(stamp, sizeof stamp, "%Y-%m-%d %H%M%S", localtime(&t));
  cn = malloc(strlen(e->path) + 80);
  for (n = 1; n < 50; n++) {
    ent *k;
    memcpy(cn, e->path, stem); cn[stem] = 0;
    if (n == 1) sprintf(cn + stem, " (conflicted copy, Nextcloud %s)%s", stamp, e->path + stem);
    else sprintf(cn + stem, " (conflicted copy %d, Nextcloud %s)%s", n, stamp, e->path + stem);
    k = find(&c->m, cn);
    if (!k || (!k->r_has && !k->l_has)) break;
  }
  if (fault(c, 0)) { free(cn); return DAV_ECANCELED; }
  from = rp_of(c, e); to = rpath(c, cn);
  rc = dav_files_move(c->s, from, to, 0, e->r_etag, &de);
  free(from); free(to);
  if (rc == DAV_ECONFLICT) { free(cn); c->res->deferred++; return 0; }
  if (rc) { free(cn); return step_error(c, e, rc, "conflict", &de); }
  logf_(c, "conflict %s: changed in both places; Nextcloud's is now %s, this Mac's goes up", e->path, cn);
  emit(c, "conflict", e->path);
  c->res->conflicts++;
  free(cn);
  e->r_has = 0;
  return do_upload(c, e, "");
}

/* ---- placeholder steps (on-demand) ---- */
static int ph_done(ctx *c, ent *e, const char *full) {
  struct stat st;
  if (lstat(full, &st)) return step_error(c, e, DAV_EIO, "placeholder", NULL);
  e->l_has = 1; e->l_dir = 0; e->l_ph = 1; e->l_ino = st.st_ino; e->l_size = 0; e->l_mtime = st.st_mtime;
  setstr(&e->lname, e->path);
  agree(c, e);
  return 0;
}
static int do_make_ph(ctx *c, ent *e) {
  char *full = lpath(c, e->l_has ? e->lname : e->path); int rc;
  if (e->l_has && !e->l_ph) { free(full); return 0; }   /* (a real file there: left to the two-way rules) */
  if (fault(c, 0)) { free(full); return DAV_ECANCELED; }
  if (parent_dirs(full) || nb_make_placeholder(full, e->r_mtime)) { free(full); return step_error(c, e, DAV_EIO, "placeholder", NULL); }
  if (fault(c, 1)) { free(full); return DAV_ECANCELED; }
  rc = ph_done(c, e, full);
  if (!rc) { c->res->placeholders++; c->res->steps++; touch(c, e->path); }
  free(full);
  return rc;
}
static int do_drop_ph(ctx *c, ent *e) {
  char *full = lpath(c, e->lname);
  if (nb_is_placeholder(full)) unlink(full);              /* holds nothing: no Trash */
  free(full);
  forget(c, e); touch(c, e->path); c->res->steps++;
  return 0;
}

static int run_step(ctx *c, ent *e) {
  int rc = 0, r2;
  switch (e->act) {
  case A_AGREE:
    if (fault(c, 0) || fault(c, 1)) return DAV_ECANCELED;
    agree(c, e); break;
  case A_UPLOAD: rc = do_upload(c, e, e->b_etag); break;
  case A_UPLOAD_NEW: rc = do_upload(c, e, ""); break;
  case A_DOWNLOAD: rc = do_download(c, e); break;
  case A_SAME:
    if (same_bytes(c, e, &r2)) {
      if (fault(c, 0) || fault(c, 1)) return DAV_ECANCELED;
      agree(c, e); c->res->adopted++; logf_(c, "same %s", e->path);
    } else rc = r2 ? r2 : do_conflict(c, e);
    break;
  case A_CONFLICT: rc = do_conflict(c, e); break;
  case A_MAKE_PH: case A_UPDATE_PH: rc = do_make_ph(c, e); break;
  case A_DROP_PH: rc = do_drop_ph(c, e); break;
  case A_SEND_SAME:
    if (same_bytes(c, e, &r2)) {
      if (fault(c, 0) || fault(c, 1)) return DAV_ECANCELED;
      agree(c, e); c->res->adopted++;
    } else rc = r2 ? r2 : do_send_conflict(c, e);
    break;
  case A_MKDIR_R: rc = do_mkdir_remote(c, e); break;
  case A_MKDIR_L: rc = do_mkdir_local(c, e); break;
  case A_FORGET: forget(c, e); break;
  }
  return rc;
}
static int run_delete(ctx *c, ent *e) {
  switch (e->act) {
  case A_DEL_L: return do_delete_local(c, e, 0);
  case A_DEL_L_TREE: return do_delete_local(c, e, 1);
  case A_DEL_R: return do_delete_remote(c, e, 0);
  case A_DEL_R_TREE: return do_delete_remote(c, e, 1);
  }
  return 0;
}

/* ---------------------------------------------------------------------------------------- */

static void free_all(ctx *c) {
  size_t i;
  for (i = 0; i < c->m.nb; i++) {
    ent *e = c->m.b[i], *n;
    for (; e; e = n) { n = e->hnext; free(e->path); free(e->lname); free(e->rname); free(e->r_etag); free(e->r_fileid); free(e->b_etag); free(e->b_fileid); free(e); }
  }
  free(c->m.b); free(c->v);
  if (c->journal) fclose(c->journal);
  free(c->exsig); c->exsig = NULL;
  if (c->lockfd >= 0) { flock(c->lockfd, LOCK_UN); close(c->lockfd); c->lockfd = -1; }
}

/* the run's paths and what was agreed last time (state + journal) */
static int setup(ctx *c, dav_session *s, const nb_sync_opts *o, nb_sync_result *res, dav_err *err) {
  struct stat st; char *jp;
  memset(c, 0, sizeof *c); memset(res, 0, sizeof *res); c->lockfd = -1;
  c->s = s; c->o = o; c->res = res; c->err = err;
  snprintf(c->lroot, sizeof c->lroot, "%s", o->local_root);
  while (strlen(c->lroot) > 1 && c->lroot[strlen(c->lroot) - 1] == '/') c->lroot[strlen(c->lroot) - 1] = 0;
  { const char *r = o->remote_root ? o->remote_root : ""; while (*r == '/') r++;
    snprintf(c->rroot, sizeof c->rroot, "%s", r);
    while (*c->rroot && c->rroot[strlen(c->rroot) - 1] == '/') c->rroot[strlen(c->rroot) - 1] = 0; }
  if (o->mac_name && *o->mac_name) snprintf(c->mac, sizeof c->mac, "%s", o->mac_name);
  else { gethostname(c->mac, sizeof c->mac); c->mac[sizeof c->mac - 1] = 0; { char *d = strchr(c->mac, '.'); if (d) *d = 0; } }
  if (o->trash_dir) snprintf(c->trash, sizeof c->trash, "%s", o->trash_dir);
  else snprintf(c->trash, sizeof c->trash, "%s/.Trash", getenv("HOME") ? getenv("HOME") : "/tmp");
  snprintf(c->tmpdir, sizeof c->tmpdir, "%s/%s", c->lroot, TMPNAME);
  if (lstat(c->lroot, &st) || !S_ISDIR(st.st_mode)) return fail(c, DAV_EARG, "the local folder %s isn't there", c->lroot);
  if (mkdirs(o->state_dir)) return fail(c, DAV_EIO, "can't make %s", o->state_dir);
  /* one at a time per pair: a sync and a Download Now / Free Up Space take turns */
  { char *lk = spath(c, "lock"); c->lockfd = open(lk, O_RDWR | O_CREAT, 0600); free(lk);
    if (c->lockfd < 0 || flock(c->lockfd, LOCK_EX)) { if (c->lockfd >= 0) close(c->lockfd); return fail(c, DAV_EIO, "can't lock the sync state in %s", o->state_dir); } }
  { char *sp = spath(c, "state"); load_file(c, sp); free(sp); }
  /* a folder no longer left out (or newly left out) sits below folders whose etags didn't change,
   * so the pruned walk wouldn't see it: when the excludes differ from the last sync, walk it all */
  { const char *const *x; size_t n = 1; char *sp, old[8192] = ""; FILE *f;
    for (x = o->exclude; x && *x; x++) n += strlen(*x) + 1;
    c->exsig = calloc(1, n);
    for (x = o->exclude; x && *x; x++) { strcat(c->exsig, *x); strcat(c->exsig, "\n"); }
    sp = spath(c, "excludes");
    if ((f = fopen(sp, "r"))) { size_t k = fread(old, 1, sizeof old - 1, f); old[k] = 0; fclose(f); }
    free(sp);
    c->fullwalk = strcmp(old, c->exsig) != 0; }
  jp = spath(c, "journal"); load_file(c, jp);
  c->journal = fopen(jp, "a"); free(jp);
  if (!c->journal) { free_all(c); return fail(c, DAV_EIO, "can't write the sync state in %s", o->state_dir); }
  return 0;
}

/* Download Now / Free Up Space, for a file or everything under a folder (on-demand pairs) */
int nb_ondemand(dav_session *s, const nb_sync_opts *o, const char *rel0, int action, nb_sync_result *res, dav_err *err) {
  ctx c; int rc, matched = 0; size_t i; char *rel;
  if ((rc = setup(&c, s, o, res, err))) return rc;
  rel = nb_nfc(rel0 ? rel0 : "");
  { char *p = rel; size_t n; while (*p == '/') p++; memmove(rel, p, strlen(p) + 1); n = strlen(rel); while (n && rel[n - 1] == '/') rel[--n] = 0; }
  sort_all(&c);
  for (i = 0; i < c.nv && !rc; i++) {
    ent *e = c.v[i]; char *full; struct stat st;
    if (!e->b_has || e->b_dir || !*e->path || (*rel && strcmp(e->path, rel) && !under(e->path, rel))) continue;
    matched++;
    full = lpath(&c, e->path);
    /* the remote side is what was agreed; the local side, what's on disk now */
    e->r_has = 1; e->r_dir = 0; setstr(&e->r_etag, e->b_etag); setstr(&e->r_fileid, e->b_fileid);
    e->r_size = e->b_rsize; e->r_mtime = e->b_rmtime;
    if (lstat(full, &st)) { free(full); continue; }
    e->l_has = 1; e->l_dir = 0; e->l_ino = st.st_ino; e->l_size = st.st_size; e->l_mtime = st.st_mtime;
    e->l_ph = nb_is_placeholder(full); setstr(&e->lname, e->path);
    if (action == NB_HYDRATE && e->b_ph) {
      if (!e->l_ph) res->deferred++;                      /* replaced meanwhile: the next sync sorts it */
      else rc = do_download(&c, e);
    } else if (action == NB_FREE && !e->b_ph) {
      if (!same_stat(full, 0, e->b_ino, e->b_lsize, e->b_lmtime)) res->deferred++;   /* changed here: it goes up first */
      else if (nb_make_placeholder(full, e->b_rmtime)) rc = step_error(&c, e, DAV_EIO, "free up space", NULL);
      else if (!(rc = ph_done(&c, e, full))) { res->placeholders++; res->steps++; logf_(&c, "freed %s", e->path); }
    }
    free(full);
  }
  free(rel);
  if (!rc && !matched) rc = fail(&c, DAV_ENOTFOUND, "%s isn't in the Nextcloud folder (yet)", rel0);
  if (!rc || rc == DAV_ENOTFOUND) { int r2 = compact(&c); if (!rc) rc = r2; }
  { char *tmpd = dupstr(c.tmpdir); rmdir(tmpd); free(tmpd); }
  free_all(&c);
  return rc;
}

int nb_sync(dav_session *s, const nb_sync_opts *o, nb_sync_result *res, dav_err *err) {
  ctx c; int rc = 0, deletes, files = 0, held = 0; size_t i; ent *root; dav_entry *rv; int rn;
  if ((rc = setup(&c, s, o, res, err))) return rc;
  root = get(&c.m, "");

  /* 1. remote */
  rc = dav_files_list(s, c.rroot, 0, &rv, &rn, err);
  if (rc == DAV_ENOTFOUND) {
    for (i = 0; i < c.m.nb && !files; i++) { ent *e; for (e = c.m.b[i]; e; e = e->hnext) if (e->b_has && *e->path) files++; }
    if (files) { free_all(&c); return fail(&c, NB_EGONE, "the folder \"%s\" isn't on the server any more; nothing was changed", c.rroot); }
    if ((rc = dav_files_mkdirs(s, c.rroot, err))) { free_all(&c); return rc; }
    rc = dav_files_list(s, c.rroot, 0, &rv, &rn, err);
  }
  if (rc) { free_all(&c); return rc; }
  root->r_has = 1; root->r_dir = 1; setstr(&root->r_etag, rn ? rv[0].etag : "");
  dav_entries_free(rv, rn);
  if (!c.fullwalk && root->b_has && *root->b_etag && !strcmp(root->b_etag, root->r_etag)) fill_pruned(&c, 1);   /* nothing changed there */
  else {
    if ((rc = dav_files_walk(s, c.rroot, on_remote, &c, err))) { free_all(&c); return rc; }
    fill_pruned(&c, 0);
  }

  /* 2. local */
  if ((rc = scan_dir(&c, ""))) { free_all(&c); return rc; }
  root->l_has = 1; root->l_dir = 1;

  /* 3. renames, 4. the plan */
  if ((rc = renames(&c))) goto out;
  sort_all(&c);
  plan(&c, &deletes);
  for (i = 0; i < c.nv; i++) if (c.v[i]->b_has && !c.v[i]->b_dir) files++;
  /* too many deletes: they wait for an answer; everything else still syncs */
  if (deletes > 20 && (deletes * 4 > files || o->on_demand) && !o->allow_deletes) { res->pending_deletes = deletes; held = 1; }
  /* 5. creations and changes, parents first; then deletes, children first */
  for (i = 0; i < c.nv; i++) if (c.v[i]->act != A_NONE) touch(&c, c.v[i]->path);   /* (done or not: walk these again) */
  for (i = 0; i < c.nv && !rc; i++) rc = run_step(&c, c.v[i]);
  for (i = c.nv; i-- > 0 && !rc && !held; ) rc = run_delete(&c, c.v[i]);
  if (rc) goto out;

  /* folders nothing happened below keep their etag: next time they're skipped unread */
  for (i = 0; i < c.nv; i++) {
    ent *e = c.v[i];
    if (e->b_has && e->b_dir && e->r_has && e->r_dir && !e->touched && strcmp(e->b_etag, e->r_etag)) { setstr(&e->b_etag, e->r_etag); journal(&c, e); }
    else if (e->b_has && e->b_dir && e->touched && *e->b_etag) { setstr(&e->b_etag, ""); journal(&c, e); }
    /* fileids learned from the server (a folder we made had none yet): renames there need them */
    if (e->b_has && e->r_has && e->r_dir == e->b_dir && *e->r_fileid && strcmp(e->b_fileid, e->r_fileid)) { setstr(&e->b_fileid, e->r_fileid); journal(&c, e); }
  }
  root->b_has = 1; root->b_dir = 1; setstr(&root->b_etag, root->touched ? "" : root->r_etag); journal(&c, root);
  rc = compact(&c);
  if (!rc && c.fullwalk) {                              /* seen in full: prune again from now on */
    char *sp = spath(&c, "excludes"), *tp = spath(&c, "excludes.tmp"); FILE *f = fopen(tp, "w");
    if (f) { fputs(c.exsig, f); if (fclose(f) == 0) rename(tp, sp); }
    free(sp); free(tp);
  }
  if (!rc && held) rc = fail(&c, NB_EDELETES, "%d files would be deleted; NextBridge waits until you allow it (the rest is synced)", deletes);
out:
  res->files = 0;
  for (i = 0; i < c.nv; i++) if (c.v[i]->b_has && !c.v[i]->b_dir && *c.v[i]->path) res->files++;
  { char *tmpd = dupstr(c.tmpdir); rmdir(tmpd); free(tmpd); }  /* (only when empty) */
  if (rc == DAV_ECANCELED && c.stopped) fail(&c, DAV_ECANCELED, "stopped (test)");
  free_all(&c);
  return rc;
}
