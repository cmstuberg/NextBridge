# fixstrings.py DIR: make a Growl source tree's .strings files acceptable to Xcode 3.1's
# copystrings, all as UTF-8 (Python 2.7):
#  - UTF-16 files (with a byte-order mark) are converted to UTF-8
#  - leading UTF-8 byte-order marks are stripped
#  - files whose UTF-8 bytes were once read as UTF-16BE and saved again as UTF-8 are
#    repaired (Growl 1.2.2's ru.lproj ones: they start with U+EFBB, the BOM's bytes
#    as one character)
#  - in every Xcode project under DIR, each .strings file is declared UTF-8
#    (fileEncoding = 4); Growl 1.1.6 declares some UTF-16 that are really UTF-8
import os, re, sys
top = sys.argv[1]
fixed = repaired = converted = 0
for root, dirs, files in os.walk(top):
    for f in files:
        if not f.endswith('.strings'): continue
        p = os.path.join(root, f)
        d = open(p, 'rb').read()
        s = d
        if s[:2] in ('\xff\xfe', '\xfe\xff'):
            s = s.decode('utf-16').encode('utf-8')
            converted += 1
        while s.startswith('\xef\xbb\xbf'): s = s[3:]
        try:
            u = s.decode('utf-8')
            if u[:1] == unichr(0xefbb):
                s = u.encode('utf-16-be')
                repaired += 1
        except UnicodeDecodeError:
            pass
        while s.startswith('\xef\xbb\xbf'): s = s[3:]
        if s != d:
            s.decode('utf-8')          # must be valid UTF-8 now
            open(p, 'wb').write(s); fixed += 1

declared = 0
projects = [os.path.join(r, 'project.pbxproj') for r, d, f in os.walk(top) if r.endswith('.xcodeproj') and 'project.pbxproj' in f]
for proj in projects:
    lines = open(proj).read().split('\n')
    for i, l in enumerate(lines):
        if 'isa = PBXFileReference;' in l and re.search(r'path = "?[^;]*\.strings"?;', l):
            n = re.sub(r'fileEncoding = \d+; ', '', l).replace('isa = PBXFileReference; ', 'isa = PBXFileReference; fileEncoding = 4; ', 1)
            if n != l: lines[i] = n; declared += 1
    open(proj, 'w').write('\n'.join(lines))
print 'fixstrings: %d files fixed (%d from UTF-16, %d de-mangled); %d project entries set to UTF-8' % (fixed, converted, repaired, declared)
