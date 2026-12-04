/* NBFinder: NextBridge's Finder right-click items (a Contextual Menu plugin, 10.4 and 10.5; Finder
 * dropped these in 10.6). For things in the Nextcloud folder (the Finder mirror) or a synced folder
 * it adds a "NextBridge" submenu:
 *   Download Now      (anything not downloaded yet: placeholders, folders)
 *   Free Up Space     (anything downloaded, in the Nextcloud folder)
 *   Share Link...     (one item)
 *   Show in NextBridge (one item)
 * A choice opens nextbridge://<download|free|share|show>?path=...&path=... ; NextBridge (launched if
 * needed) does the work, so the plugin never talks to the network or the Keychain.
 * Tests: $NEXTBRIDGE_SUPPORT_DIR for the settings, $NEXTBRIDGE_PLUGIN_URL_OUT gets the URL instead of
 * opening it. Plain C, CoreFoundation + Carbon (HIToolbox, AE, LaunchServices). */
#include <Carbon/Carbon.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/attr.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

/* 6E1F5A8C-2B7D-4C1E-9F3A-0B4D5E6F7A81: this plugin's factory */
#define kNBFactoryID (CFUUIDGetConstantUUIDWithBytes(NULL, 0x6E, 0x1F, 0x5A, 0x8C, 0x2B, 0x7D, 0x4C, 0x1E, \
                                                     0x9F, 0x3A, 0x0B, 0x4D, 0x5E, 0x6F, 0x7A, 0x81))
enum { CMD_DOWNLOAD = 1, CMD_FREE, CMD_SHARE, CMD_SHOW };

typedef struct {
  ContextualMenuInterfaceStruct *vtbl;
  CFUUIDRef factory;
  UInt32 refs;
} NBPlugin;

/* ---- what's selected ---- */
#define MAXSEL 200
typedef struct { char path[1024]; int dir, ph; } item;
static char mirrorRoot[1024];
static char pairRoots[32][1024]; static int npairs;

static CFPropertyListRef readPlist(const char *path) {
  CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
  CFDataRef d = NULL; CFPropertyListRef p = NULL; SInt32 err;
  if (u && CFURLCreateDataAndPropertiesFromResource(NULL, u, &d, NULL, NULL, &err) && d)
    p = CFPropertyListCreateFromXMLData(NULL, d, kCFPropertyListImmutable, NULL);
  if (d) CFRelease(d);
  if (u) CFRelease(u);
  return p;
}
/* the folder's real path (the Finder hands over resolved paths: /private/tmp, not /tmp) */
static void cstr(CFTypeRef s, char *out, size_t cap) {
  char raw[1024], real[1024];
  out[0] = 0;
  if (!s || CFGetTypeID(s) != CFStringGetTypeID() || !CFStringGetFileSystemRepresentation((CFStringRef)s, raw, sizeof raw)) return;
  snprintf(out, cap, "%s", realpath(raw, real) ? real : raw);
}
static void loadSettings(void) {
  char p[1100]; const char *sd = getenv("NEXTBRIDGE_SUPPORT_DIR"); CFPropertyListRef pl; CFIndex i, n;
  mirrorRoot[0] = 0; npairs = 0;
  if (sd && *sd) snprintf(p, sizeof p, "%s/folders.plist", sd);
  else snprintf(p, sizeof p, "%s/Library/Application Support/NextBridge/folders.plist", getenv("HOME") ? getenv("HOME") : "");
  if (!(pl = readPlist(p)) || CFGetTypeID(pl) != CFDictionaryGetTypeID()) { if (pl) CFRelease(pl); return; }
  { CFDictionaryRef m = CFDictionaryGetValue(pl, CFSTR("mirror"));
    if (m && CFGetTypeID(m) == CFDictionaryGetTypeID()) {
      CFBooleanRef on = CFDictionaryGetValue(m, CFSTR("enabled"));
      if (on && CFGetTypeID(on) == CFBooleanGetTypeID() && CFBooleanGetValue(on)) cstr(CFDictionaryGetValue(m, CFSTR("local")), mirrorRoot, sizeof mirrorRoot);
    } }
  { CFArrayRef f = CFDictionaryGetValue(pl, CFSTR("folders"));
    if (f && CFGetTypeID(f) == CFArrayGetTypeID())
      for (i = 0, n = CFArrayGetCount(f); i < n && npairs < 32; i++) {
        CFDictionaryRef d = CFArrayGetValueAtIndex(f, i);
        if (CFGetTypeID(d) == CFDictionaryGetTypeID()) { cstr(CFDictionaryGetValue(d, CFSTR("local")), pairRoots[npairs], 1024); if (pairRoots[npairs][0]) npairs++; }
      } }
  CFRelease(pl);
}
static int within(const char *p, const char *root) {
  size_t n = strlen(root);
  return n && !strncmp(p, root, n) && (p[n] == '/' || !p[n]);
}
static int inMirror(const char *p) { return within(p, mirrorRoot); }
static int inPair(const char *p) { int i; for (i = 0; i < npairs; i++) if (within(p, pairRoots[i])) return 1; return 0; }
static int isPlaceholder(const char *p, const struct stat *st) {
  struct attrlist al; struct { u_int32_t len; char fi[32]; } __attribute__((packed)) b;
  if (!S_ISREG(st->st_mode) || st->st_size) return 0;
  memset(&al, 0, sizeof al); al.bitmapcount = ATTR_BIT_MAP_COUNT; al.commonattr = ATTR_CMN_FNDRINFO;
  if (getattrlist(p, &al, &b, sizeof b, FSOPT_NOFOLLOW)) return 0;
  return !memcmp(b.fi, "NBph", 4) && !memcmp(b.fi + 4, "NBrg", 4);
}
static int selection(const AEDesc *ctx, item *v) {
  long n = 0, i; int k = 0;
  if (!ctx || AECountItems(ctx, &n)) return 0;
  for (i = 1; i <= n && k < MAXSEL; i++) {
    AEKeyword kw; AEDesc d = { typeNull, NULL }; FSRef f; struct stat st;
    if (AEGetNthDesc(ctx, i, typeFSRef, &kw, &d)) continue;
    if (!AEGetDescData(&d, &f, sizeof f) && !FSRefMakePath(&f, (UInt8 *)v[k].path, sizeof v[k].path) && !lstat(v[k].path, &st)) {
      v[k].dir = S_ISDIR(st.st_mode); v[k].ph = isPlaceholder(v[k].path, &st); k++;
    }
    AEDisposeDesc(&d);
  }
  return k;
}

/* ---- the menu ---- */
static OSStatus addItem(AEDescList *list, const char *title, SInt32 cmd) {
  AERecord r; CFStringRef s = CFStringCreateWithCString(NULL, title, kCFStringEncodingUTF8);
  UniChar buf[256]; CFIndex n = CFStringGetLength(s); OSStatus e;
  if (n > 255) n = 255;
  CFStringGetCharacters(s, CFRangeMake(0, n), buf); CFRelease(s);
  if ((e = AECreateList(NULL, 0, true, &r))) return e;
  AEPutKeyPtr(&r, keyAEName, typeUnicodeText, buf, n * sizeof(UniChar));
  AEPutKeyPtr(&r, keyContextualMenuCommandID, typeSInt32, &cmd, sizeof cmd);
  e = AEPutDesc(list, 0, &r);
  AEDisposeDesc(&r);
  return e;
}
static OSStatus Examine(void *self, const AEDesc *ctx, AEDescList *out) {
  item *v = malloc(sizeof(item) * MAXSEL); int n, i, mirror = 1, any = 1, ph = 0, real = 0;
  AEDescList sub; AERecord top; OSStatus e = noErr;
  (void)self;
  loadSettings();
  n = selection(ctx, v);
  for (i = 0; i < n; i++) {
    if (!inMirror(v[i].path)) mirror = 0;
    if (!inMirror(v[i].path) && !inPair(v[i].path)) any = 0;
    if (v[i].dir || v[i].ph) ph = 1;                        /* a folder may hold placeholders */
    if (v[i].dir || !v[i].ph) real = 1;
  }
  if (!n || !any) { free(v); return noErr; }
  if ((e = AECreateList(NULL, 0, false, &sub))) { free(v); return e; }
  if (mirror && ph) addItem(&sub, "Download Now", CMD_DOWNLOAD);
  if (mirror && real) addItem(&sub, "Free Up Space", CMD_FREE);
  if (n == 1) { addItem(&sub, "Share Link\xe2\x80\xa6", CMD_SHARE); addItem(&sub, "Show in NextBridge", CMD_SHOW); }
  { long cnt = 0; AECountItems(&sub, &cnt);
    if (cnt) {
      CFStringRef s = CFSTR("NextBridge"); UniChar buf[16]; CFIndex len = CFStringGetLength(s);
      CFStringGetCharacters(s, CFRangeMake(0, len), buf);
      AECreateList(NULL, 0, true, &top);
      AEPutKeyPtr(&top, keyAEName, typeUnicodeText, buf, len * sizeof(UniChar));
      AEPutKeyDesc(&top, keyContextualMenuSubmenu, &sub);
      e = AEPutDesc(out, 0, &top);
      AEDisposeDesc(&top);
    } }
  AEDisposeDesc(&sub);
  free(v);
  return e;
}
static void appendEscaped(CFMutableStringRef u, const char *path) {
  CFStringRef p = CFStringCreateWithFileSystemRepresentation(NULL, path);
  CFStringRef e = CFURLCreateStringByAddingPercentEscapes(NULL, p, NULL, CFSTR("&=?/:+#%"), kCFStringEncodingUTF8);
  CFStringAppend(u, e); CFRelease(e); CFRelease(p);
}
static OSStatus HandleSel(void *self, AEDesc *ctx, SInt32 cmd) {
  item *v = malloc(sizeof(item) * MAXSEL); int n = selection(ctx, v), i;
  static const char *verb[] = { "", "download", "free", "share", "show" };
  CFMutableStringRef u; CFURLRef url; const char *out = getenv("NEXTBRIDGE_PLUGIN_URL_OUT");
  (void)self;
  if (!n || cmd < CMD_DOWNLOAD || cmd > CMD_SHOW) { free(v); return noErr; }
  u = CFStringCreateMutable(NULL, 0);
  CFStringAppendCString(u, "nextbridge://", kCFStringEncodingUTF8);
  CFStringAppendCString(u, verb[cmd], kCFStringEncodingUTF8);
  for (i = 0; i < n; i++) { CFStringAppend(u, i ? CFSTR("&path=") : CFSTR("?path=")); appendEscaped(u, v[i].path); }
  if (out && *out) {                                         /* tests */
    char b[8192]; FILE *f = fopen(out, "w");
    CFStringGetCString(u, b, sizeof b, kCFStringEncodingUTF8);
    if (f) { fputs(b, f); fclose(f); }
  } else if ((url = CFURLCreateWithString(NULL, u, NULL))) { LSOpenCFURLRef(url, NULL); CFRelease(url); }
  CFRelease(u);
  free(v);
  return noErr;
}
static void Cleanup(void *self) { (void)self; }

/* ---- COM plumbing ---- */
static UInt32 AddRef(void *self) { return ++((NBPlugin *)self)->refs; }
static UInt32 Release(void *self) {
  NBPlugin *p = self;
  if (--p->refs) return p->refs;
  CFPlugInRemoveInstanceForFactory(p->factory); CFRelease(p->factory); free(p);
  return 0;
}
static SInt32 Query(void *self, CFUUIDBytes iid, void **out) {
  CFUUIDRef id = CFUUIDCreateFromUUIDBytes(NULL, iid);
  int ok = CFEqual(id, kContextualMenuInterfaceID) || CFEqual(id, IUnknownUUID);
  CFRelease(id);
  if (ok) { AddRef(self); *out = self; return S_OK; }
  *out = NULL; return E_NOINTERFACE;
}
static ContextualMenuInterfaceStruct vtbl = { NULL, Query, AddRef, Release, Examine, HandleSel, Cleanup };

void *NBFinderFactory(CFAllocatorRef a, CFUUIDRef type) {
  NBPlugin *p;
  (void)a;
  if (!CFEqual(type, kContextualMenuTypeID)) return NULL;
  p = malloc(sizeof *p);
  p->vtbl = &vtbl; p->refs = 1; p->factory = CFRetain(kNBFactoryID);
  CFPlugInAddInstanceForFactory(p->factory);
  return p;
}
