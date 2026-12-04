/* unit tests for the files layer (paths, dates, PROPFIND replies); #included by unit.c */

static const char FILES_207[] =
  "<?xml version=\"1.0\"?>\n"
  "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:s=\"http://sabredav.org/ns\">"
  "<d:response><d:href>/remote.php/dav/files/claude/Docs/</d:href>"
  "<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getlastmodified>Tue, 01 Dec 2026 10:00:00 GMT</d:getlastmodified>"
  "<d:getetag>&quot;692d6a7e1b2c3&quot;</d:getetag><oc:fileid>101</oc:fileid><oc:permissions>RGDNVCK</oc:permissions><oc:size>3072</oc:size></d:prop>"
  "<d:status>HTTP/1.1 200 OK</d:status></d:propstat>"
  "<d:propstat><d:prop><d:getcontentlength/><d:getcontenttype/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
  "<d:response><d:href>/remote.php/dav/files/claude/Docs/Caf%c3%a9%20%23%25%3f%26.txt</d:href>"
  "<d:propstat><d:prop><d:resourcetype/><d:getcontentlength>3072</d:getcontentlength><d:getlastmodified>Wed, 02 Dec 2026 23:59:59 GMT</d:getlastmodified>"
  "<d:getetag>\"abc\"</d:getetag><d:getcontenttype>text/plain</d:getcontenttype><oc:fileid>102</oc:fileid><oc:permissions>RGDNVW</oc:permissions></d:prop>"
  "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  "<d:response><d:href>/remote.php/dav/files/claude/Docs/Sub/</d:href>"
  "<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>\"e3\"</d:getetag><oc:fileid>103</oc:fileid></d:prop>"
  "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  "<d:response><d:href>/remote.php/dav/files/other/x</d:href>"     /* not below the root: dropped */
  "<d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  "</d:multistatus>";

static void test_files(void) {
  char *s; dav_entry *v; int n;
  s = dav_path_encode("Docs/Caf\xC3\xA9 #%?&+.txt"); CHECKS(s, "Docs/Caf%C3%A9%20%23%25%3F%26%2B.txt"); free(s);
  s = dav_path_encode(""); CHECKS(s, ""); free(s);
  s = dav_pct_decode("a%20b%C3%A9%2", 13); CHECKS(s, "a b\xC3\xA9%2"); free(s);
  s = dav_pct_decode("%zz%41", 6); CHECKS(s, "%zzA"); free(s);
  CHECK(dav_http_date("Tue, 01 Dec 2026 10:00:00 GMT") == 1796119200L);
  CHECK(dav_http_date("Thu, 01 Jan 1970 00:00:00 GMT") == 0);
  CHECK(dav_http_date("garbage") == 0);
  CHECK(dav_files_parse(FILES_207, sizeof FILES_207 - 1, "https://h.example/remote.php/dav/files/claude/Docs",
                        "https://h.example/remote.php/dav/files/claude/", &v, &n, NULL) == 0);
  CHECK(n == 3);
  if (n == 3) {
    CHECKS(v[0].path, "Docs"); CHECK(v[0].dir); CHECK(v[0].size == 3072); CHECKS(v[0].etag, "\"692d6a7e1b2c3\"");
    CHECK(v[0].mtime == 1796119200L); CHECKS(v[0].fileid, "101"); CHECKS(v[0].perms, "RGDNVCK");
    CHECKS(v[1].path, "Docs/Caf\xC3\xA9 #%?&.txt"); CHECK(!v[1].dir); CHECK(v[1].size == 3072);
    CHECKS(v[1].ctype, "text/plain"); CHECKS(v[1].href, "https://h.example/remote.php/dav/files/claude/Docs/Caf%c3%a9%20%23%25%3f%26.txt");
    CHECKS(v[2].path, "Docs/Sub"); CHECK(v[2].dir); CHECK(v[2].size == -1); CHECK(v[2].mtime == 0); CHECKS(v[2].perms, "");
  }
  dav_entries_free(v, n);
  /* the root itself is "" */
  CHECK(dav_files_parse(FILES_207, sizeof FILES_207 - 1, "https://h.example/", "https://h.example/remote.php/dav/files/claude/Docs/", &v, &n, NULL) == 0);
  CHECK(n == 3); if (n == 3) { CHECKS(v[0].path, ""); CHECKS(v[2].path, "Sub"); }
  dav_entries_free(v, n);
}

/* the home route: only private addresses, and only on the session's own server */
static void test_route(void) {
  dav_session *s = dav_session_new("https://h.example/", dav_auth_password_new("u", "p"), NULL);
  CHECK(s != NULL);
  if (!s) return;
  CHECK(dav_session_route(s) == NULL);
  CHECK(dav_session_set_route(s, "192.168.7.20:11000", NULL) == 0); CHECKS(dav_session_route(s), "192.168.7.20:11000");
  CHECK(dav_session_set_route(s, "10.0.0.5", NULL) == 0);
  CHECK(dav_session_set_route(s, "172.16.3.4:80", NULL) == 0);
  CHECK(dav_session_set_route(s, "172.32.3.4:80", NULL) == DAV_EARG);      /* outside 172.16/12 */
  CHECK(dav_session_set_route(s, "8.8.8.8:80", NULL) == DAV_EARG);
  CHECK(dav_session_set_route(s, "192.168.7.20:", NULL) == DAV_EARG);
  CHECK(dav_session_set_route(s, "192.168.7.20:11000/x", NULL) == DAV_EARG);
  CHECK(dav_session_set_route(s, "192.168.7.256", NULL) == DAV_EARG);
  CHECK(dav_session_set_route(s, "evil.example", NULL) == DAV_EARG);
  CHECK(dav_session_set_route(s, "192.168.7.20 ; x", NULL) == DAV_EARG);
  CHECKS(dav_session_route(s), "172.16.3.4:80");                             /* a refused one leaves it as it was */
  CHECK(dav_session_set_route(s, NULL, NULL) == 0); CHECK(dav_session_route(s) == NULL);
  CHECK(dav_route_probe(s, "8.8.8.8", 1, NULL) == DAV_EARG);                /* no request leaves for a public address */
  dav_session_free(s);
}
