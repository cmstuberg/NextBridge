/* plugintest: loads NBFinder.plugin the way the Finder does (CFPlugIn, the contextual menu
 * interface) and checks its items and the URLs it opens.
 *   plugintest <NBFinder.plugin> <test dir>     (makes its own settings and files there) */
#include <Carbon/Carbon.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/attr.h>

static int checks, fails;
#define CHECK(c, what) do { checks++; if (c) printf("  ok   %s\n", what); else { fails++; printf("  FAIL %s\n", what); } } while (0)

static void placeholder(const char *p) {
  struct attrlist al; char fi[32]; int fd = open(p, O_CREAT | O_TRUNC | O_WRONLY, 0644); close(fd);
  memset(fi, 0, 32); memcpy(fi, "NBph", 4); memcpy(fi + 4, "NBrg", 4);
  memset(&al, 0, sizeof al); al.bitmapcount = ATTR_BIT_MAP_COUNT; al.commonattr = ATTR_CMN_FNDRINFO;
  setattrlist(p, &al, fi, 32, 0);
}
static void ctx(AEDescList *l, const char **paths) {
  AECreateList(NULL, 0, false, l);
  for (; *paths; paths++) { FSRef f; FSPathMakeRef((const UInt8 *)*paths, &f, NULL); AEPutPtr(l, 0, typeFSRef, &f, sizeof f); }
}
/* the submenu's item titles, joined with | */
static void titles(AEDescList *out, char *buf, size_t cap) {
  long n = 0, i, m, j; buf[0] = 0;
  AECountItems(out, &n);
  for (i = 1; i <= n; i++) {
    AEKeyword k; AERecord top; AEDescList sub;
    AEGetNthDesc(out, i, typeAERecord, &k, &top);
    if (AEGetKeyDesc(&top, keyContextualMenuSubmenu, typeAEList, &sub)) continue;
    AECountItems(&sub, &m);
    for (j = 1; j <= m; j++) {
      AERecord r; UniChar u[128]; Size sz = 0; DescType t; CFStringRef s; char c[256];
      AEGetNthDesc(&sub, j, typeAERecord, &k, &r);
      AEGetKeyPtr(&r, keyAEName, typeUnicodeText, &t, u, sizeof u, &sz);
      s = CFStringCreateWithCharacters(NULL, u, sz / sizeof(UniChar)); CFStringGetCString(s, c, sizeof c, kCFStringEncodingUTF8); CFRelease(s);
      if (buf[0]) strncat(buf, "|", cap - strlen(buf) - 1);
      strncat(buf, c, cap - strlen(buf) - 1);
      AEDisposeDesc(&r);
    }
    AEDisposeDesc(&sub); AEDisposeDesc(&top);
  }
}

int main(int argc, char **argv) {
  CFURLRef u; CFPlugInRef pl; CFArrayRef fac; IUnknownVTbl **iu; ContextualMenuInterfaceStruct **cm;
  char D[1024], M[1100], P[1100], R[1100], O[1100], OUT[1100], sup[1100], buf[2000];
  AEDescList c, out;
  if (argc != 3) return 2;
  snprintf(D, sizeof D, "%s", argv[2]);
  snprintf(M, sizeof M, "%s/Nextcloud", D); snprintf(sup, sizeof sup, "%s/support", D);
  snprintf(P, sizeof P, "%s/photo.jpg", M); snprintf(R, sizeof R, "%s/real.txt", M); snprintf(O, sizeof O, "%s/outside.txt", D);
  snprintf(OUT, sizeof OUT, "%s/url.txt", D);
  { char cmd[4000]; snprintf(cmd, sizeof cmd, "mkdir -p '%s' '%s'; echo real > '%s'; echo out > '%s'", M, sup, R, O); system(cmd); }
  placeholder(P);
  { FILE *f; char p[1200]; snprintf(p, sizeof p, "%s/folders.plist", sup); f = fopen(p, "w");
    fprintf(f, "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>mirror</key><dict><key>enabled</key><true/><key>local</key><string>%s</string></dict>"
               "<key>folders</key><array></array></dict></plist>\n", M); fclose(f); }
  setenv("NEXTBRIDGE_SUPPORT_DIR", sup, 1); setenv("NEXTBRIDGE_PLUGIN_URL_OUT", OUT, 1);

  u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
  pl = CFPlugInCreate(NULL, u);
  CHECK(pl != NULL, "the plugin bundle loads");
  fac = pl ? CFPlugInFindFactoriesForPlugInTypeInPlugIn(kContextualMenuTypeID, pl) : NULL;
  CHECK(fac && CFArrayGetCount(fac) == 1, "it registers one contextual-menu factory (Info.plist)");
  if (!fac || !CFArrayGetCount(fac)) { printf("plugintest: %d checks, %d failed\n", checks, fails); return 1; }
  iu = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(fac, 0), kContextualMenuTypeID);
  CHECK(iu != NULL, "the factory makes an instance");
  (*iu)->QueryInterface(iu, CFUUIDGetUUIDBytes(kContextualMenuInterfaceID), (LPVOID *)&cm);
  CHECK(cm != NULL, "with the contextual menu interface");

  { const char *s[] = { P, NULL }; ctx(&c, s); AECreateList(NULL, 0, false, &out);
    (*cm)->ExamineContext(cm, &c, &out); titles(&out, buf, sizeof buf); printf("         | [%s]\n", buf);
    CHECK(!strcmp(buf, "Download Now|Share Link\xe2\x80\xa6|Show in NextBridge"), "a placeholder: Download Now, Share Link..., Show in NextBridge");
    (*cm)->HandleSelection(cm, &c, 1);
    { FILE *f = fopen(OUT, "r"); char got[2000] = ""; if (f) { fgets(got, sizeof got, f); fclose(f); }
      CHECK(!strncmp(got, "nextbridge://download?path=", 27) && strstr(got, "photo.jpg"), "Download Now opens nextbridge://download?path=..."); }
    AEDisposeDesc(&c); AEDisposeDesc(&out); }
  { const char *s[] = { R, NULL }; ctx(&c, s); AECreateList(NULL, 0, false, &out);
    (*cm)->ExamineContext(cm, &c, &out); titles(&out, buf, sizeof buf); printf("         | [%s]\n", buf);
    CHECK(!strcmp(buf, "Free Up Space|Share Link\xe2\x80\xa6|Show in NextBridge"), "a downloaded file: Free Up Space instead");
    AEDisposeDesc(&c); AEDisposeDesc(&out); }
  { const char *s[] = { P, R, NULL }; ctx(&c, s); AECreateList(NULL, 0, false, &out);
    (*cm)->ExamineContext(cm, &c, &out); titles(&out, buf, sizeof buf); printf("         | [%s]\n", buf);
    CHECK(!strcmp(buf, "Download Now|Free Up Space"), "both selected: both actions, no single-item ones");
    (*cm)->HandleSelection(cm, &c, 2);
    { FILE *f = fopen(OUT, "r"); char got[2000] = ""; if (f) { fgets(got, sizeof got, f); fclose(f); }
      CHECK(!strncmp(got, "nextbridge://free?path=", 23) && strstr(got, "&path="), "Free Up Space sends every selected path"); }
    AEDisposeDesc(&c); AEDisposeDesc(&out); }
  { const char *s[] = { O, NULL }; ctx(&c, s); AECreateList(NULL, 0, false, &out);
    (*cm)->ExamineContext(cm, &c, &out); titles(&out, buf, sizeof buf); printf("         | [%s]\n", buf);
    CHECK(!buf[0], "outside the Nextcloud folder: nothing added");
    AEDisposeDesc(&c); AEDisposeDesc(&out); }
  (*cm)->Release(cm); (*iu)->Release(iu);
  printf("plugintest [%s]: %d checks, %d failed\n", PPC_SLICE, checks, fails);
  return fails != 0;
}
