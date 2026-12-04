#import "NBClipboard.h"
#import "NBController.h"
#import "NBServe.h"
#import "NBUI.h"
#import "NBBrowser.h"
#import "NBFolders.h"
#include <SystemConfiguration/SystemConfiguration.h>
#include <sys/stat.h>
#include <unistd.h>

#define LQ "\xe2\x80\x9c"
#define RQ "\xe2\x80\x9d"

static NSArray *textExts(void) { return [NSArray arrayWithObjects:@"txt", @"text", @"md", @"", nil]; }
static NSArray *pictureExts(void) { return [NSArray arrayWithObjects:@"png", @"jpg", @"jpeg", @"gif", @"tif", @"tiff", nil]; }

/* the clipboard's files here on the way up and down: only for this user */
static NSString *workDir(NSString *sub) {
  NSFileManager *fm = [NSFileManager defaultManager]; NSDictionary *a = [NSDictionary dictionaryWithObject:[NSNumber numberWithInt:0700] forKey:NSFilePosixPermissions];
  NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/NextBridge"];
  [fm createDirectoryAtPath:d attributes:nil];
  d = [d stringByAppendingPathComponent:@"Clipboard"]; [fm createDirectoryAtPath:d attributes:a];
  d = [d stringByAppendingPathComponent:sub]; [fm createDirectoryAtPath:d attributes:a];
  return d;
}
static NSString *computerName(void) {
  NSString *n = [(NSString *)SCDynamicStoreCopyComputerName(NULL, NULL) autorelease];
  NSMutableString *m = [NSMutableString stringWithString:[n length] ? n : @"Mac"];
  [m replaceOccurrencesOfString:@")" withString:@"" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"/" withString:@"-" options:0 range:NSMakeRange(0, [m length])];
  return [m length] ? m : @"Mac";
}
/* the first words, fit for a file name: one line, no / or :, at most 40 characters */
static NSString *firstWords(NSString *s) {
  NSMutableString *w = [NSMutableString string]; unsigned i; BOOL space = NO;
  for (i = 0; i < [s length] && [w length] < 40; i++) {
    unichar c = [s characterAtIndex:i];
    if (c == '/' || c == ':' || c == '\\' || c < 32 || c == ' ' || c == 0xA0 || c == 0x2028 || c == 0x2029) { space = [w length] > 0; continue; }
    if (space) { [w appendString:@" "]; space = NO; }
    [w appendFormat:@"%C", c];
  }
  if (i < [s length]) {                                  /* cut short: at the last whole word */
    NSRange sp = [w rangeOfString:@" " options:NSBackwardsSearch];
    if (sp.location != NSNotFound && sp.location >= 20) [w deleteCharactersInRange:NSMakeRange(sp.location, [w length] - sp.location)];
  }
  if ([w hasPrefix:@"."]) [w replaceCharactersInRange:NSMakeRange(0, 1) withString:@"_"];
  return [w length] ? w : @"Text";
}
/* "2026-12-03 16.30.12 (Cube) first words.txt" -> from Cube, "first words"; other names as they are */
static NSDictionary *describe(NSString *name, long long size, long mtime) {
  NSString *ext = [[name pathExtension] lowercaseString], *base = [name stringByDeletingPathExtension], *from = @"", *words = base;
  if ([base length] > 22 && [base characterAtIndex:4] == '-' && [base characterAtIndex:10] == ' ' && [base characterAtIndex:13] == '.' && [[base substringWithRange:NSMakeRange(19, 2)] isEqual:@" ("]) {
    NSRange r = [base rangeOfString:@") " options:0 range:NSMakeRange(21, [base length] - 21)];
    if (r.location != NSNotFound) { from = [base substringWithRange:NSMakeRange(21, r.location - 21)]; words = [base substringFromIndex:NSMaxRange(r)]; }
  }
  return [NSDictionary dictionaryWithObjectsAndKeys:name, @"name", [NSNumber numberWithLongLong:size], @"size", [NSNumber numberWithLong:mtime], @"mtime",
          from, @"from", words, @"words", ext, @"ext", nil];
}
static int newestFirst(id a, id b, void *x) {
  long ta = [[a objectForKey:@"mtime"] longValue], tb = [[b objectForKey:@"mtime"] longValue]; (void)x;
  if (ta != tb) return ta > tb ? NSOrderedAscending : NSOrderedDescending;
  return [[b objectForKey:@"name"] compare:[a objectForKey:@"name"]];
}

@interface NBClipboard (Private)
- (void)fill;
@end

@implementation NBClipboard

- (id)initWithController:(NBController *)c {
  if ((self = [super init])) {
    controller = c;
    serve = [[NBServe alloc] initWithController:c];
    [serve setRepliesWhileMenusOpen:YES];
    items = [[NSMutableArray alloc] init]; incoming = [[NSMutableArray alloc] init];
  }
  return self;
}
- (void)dealloc {
  [NSObject cancelPreviousPerformRequestsWithTarget:self];
  [serve stop]; [serve release]; [items release]; [incoming release];
  [problem release]; [sent release]; [sentAt release]; [listedAt release]; [shown release];
  [super dealloc];
}
- (NSArray *)items { return items; }
- (BOOL)busy { return listing || taking > 0 || [serve busy]; }
- (void)stop { [NSObject cancelPreviousPerformRequestsWithTarget:self]; [serve stop]; }
- (NSString *)folder {
  const char *e = getenv("NEXTBRIDGE_CLIPBOARD_FOLDER");
  return e && *e ? [NSString stringWithUTF8String:e] : @"NextBridge Clipboard";
}
- (void)idle { if (![serve busy]) [serve stop]; }      /* the engine goes after a few quiet minutes */
- (void)request:(NSArray *)f kind:(NSString *)kind extra:(NSDictionary *)x {
  NSMutableDictionary *d = x ? [[x mutableCopy] autorelease] : [NSMutableDictionary dictionary];
  [d setObject:kind forKey:@"kind"];
  [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(idle) object:nil];
  [serve send:f extra:d target:self];
}
- (void)setProblem:(NSString *)p { [problem release]; problem = [p copy]; }

/* ---- the list ---- */
- (void)refreshNow {
  if (listing) return;
  listing = YES;
  [incoming removeAllObjects];
  [self request:[NSArray arrayWithObjects:@"LS", [self folder], nil] kind:@"ls" extra:nil];
  [self performSelector:@selector(fill) withObject:nil afterDelay:0];
}
- (void)refresh {
  if (listedAt && -[listedAt timeIntervalSinceNow] < 5) return;
  [self refreshNow];
}

/* ---- sending ---- */
- (NSString *)whatsCopied {
  NSPasteboard *pb = [NSPasteboard generalPasteboard]; NSArray *t = [pb types];
  if ([t containsObject:@"org.nspasteboard.ConcealedType"] || [t containsObject:@"org.nspasteboard.TransientType"])
    return @"What's copied is marked private (a password, for example), so it isn't sent.";
  if ([[pb stringForType:NSStringPboardType] length]) return nil;
  if ([t containsObject:NSTIFFPboardType] || [t containsObject:NSPICTPboardType]) return nil;
  if ([t containsObject:NSFilenamesPboardType]) return U("Files are copied: use Upload Files" NB_ELLIPSIS " for those.");
  return @"Nothing is copied.";
}
- (NSString *)send {
  NSPasteboard *pb = [NSPasteboard generalPasteboard]; NSString *why = [self whatsCopied], *s, *name, *file, *ext, *words;
  NSData *d = nil; NSString *stamp;
  if (why) { [self setProblem:why]; return why; }
  s = [pb stringForType:NSStringPboardType];
  if ([s length]) {
    NSData *rtf = [[pb types] containsObject:NSRTFPboardType] ? [pb dataForType:NSRTFPboardType] : nil;
    if (rtf && [rtf length] <= NB_CLIP_MAX_BYTES) { d = rtf; ext = @"rtf"; }
    else { d = [s dataUsingEncoding:NSUTF8StringEncoding]; ext = @"txt"; }
    words = firstWords(s);
  } else {
    NSImage *img = [[[NSImage alloc] initWithPasteboard:pb] autorelease]; NSBitmapImageRep *rep;
    rep = img ? [NSBitmapImageRep imageRepWithData:[img TIFFRepresentation]] : nil;
    d = rep ? [rep representationUsingType:NSPNGFileType properties:[NSDictionary dictionary]] : nil;
    if (!d) { why = @"That picture couldn't be read."; [self setProblem:why]; return why; }
    ext = @"png"; words = [NSString stringWithFormat:@"Picture %dx%d", (int)[rep pixelsWide], (int)[rep pixelsHigh]];
  }
  if ([d length] > NB_CLIP_MAX_BYTES) { why = [NSString stringWithFormat:@"It's too big to send (%@; up to 10 MB).", NBSize([d length])]; [self setProblem:why]; return why; }
  stamp = [[NSCalendarDate calendarDate] descriptionWithCalendarFormat:@"%Y-%m-%d %H.%M.%S"];
  name = [NSString stringWithFormat:@"%@ (%@) %@.%@", stamp, computerName(), words, ext];
  file = [workDir(@"out") stringByAppendingPathComponent:name];
  if (![d writeToFile:file atomically:NO]) { why = @"Couldn't write it down first (is the disk full?)."; [self setProblem:why]; return why; }
  chmod([file fileSystemRepresentation], 0600);
  [self setProblem:nil];
  if (!madeFolder) [self request:[NSArray arrayWithObjects:@"MKDIR", [self folder], nil] kind:@"mkdir" extra:nil];   /* (already there: fine) */
  [self request:[NSArray arrayWithObjects:@"PUT", file, [self folder], @"keep", nil] kind:@"put"
          extra:[NSDictionary dictionaryWithObjectsAndKeys:file, @"local", words, @"words", nil]];
  return nil;
}

/* ---- taking ---- */
- (BOOL)takeable:(NSDictionary *)it {
  NSString *x = [it objectForKey:@"ext"];
  if ([[it objectForKey:@"size"] longLongValue] > NB_CLIP_MAX_BYTES) return NO;
  return [textExts() containsObject:x] || [x isEqual:@"rtf"] || [pictureExts() containsObject:x];
}
- (void)take:(NSDictionary *)it {
  NSString *local;
  if (![self takeable:it]) return;
  local = [workDir(@"in") stringByAppendingPathComponent:[NSString stringWithFormat:@"%d-%@", (int)getpid(), [it objectForKey:@"name"]]];
  taking++;
  [self request:[NSArray arrayWithObjects:@"GET", [[self folder] stringByAppendingPathComponent:[it objectForKey:@"name"]], local, nil] kind:@"get"
          extra:[NSDictionary dictionaryWithObjectsAndKeys:local, @"local", it, @"item", nil]];
}
- (BOOL)paste:(NSString *)file item:(NSDictionary *)it {
  NSPasteboard *pb = [NSPasteboard generalPasteboard]; NSString *x = [it objectForKey:@"ext"];
  NSData *d = [NSData dataWithContentsOfFile:file];
  if (!d) return NO;
  if ([x isEqual:@"rtf"]) {
    NSAttributedString *a = [[[NSAttributedString alloc] initWithRTF:d documentAttributes:NULL] autorelease];
    if (!a) return NO;
    [pb declareTypes:[NSArray arrayWithObjects:NSRTFPboardType, NSStringPboardType, nil] owner:nil];
    [pb setData:d forType:NSRTFPboardType]; [pb setString:[a string] forType:NSStringPboardType];
    return YES;
  }
  if ([pictureExts() containsObject:x]) {
    NSImage *img = [[[NSImage alloc] initWithData:d] autorelease];
    if (!img || ![[img representations] count]) return NO;
    [pb declareTypes:[NSArray arrayWithObject:NSTIFFPboardType] owner:nil];
    [pb setData:[img TIFFRepresentation] forType:NSTIFFPboardType];
    return YES;
  }
  { NSString *s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    if (!s) s = [[[NSString alloc] initWithData:d encoding:NSMacOSRomanStringEncoding] autorelease];
    if (!s) return NO;
    [pb declareTypes:[NSArray arrayWithObject:NSStringPboardType] owner:nil];
    [pb setString:s forType:NSStringPboardType];
    return YES; }
}

/* ---- the engine's replies ---- */
- (void)serve:(NBServe *)s item:(NSArray *)f request:(NSDictionary *)r {
  (void)s;
  if (![[r objectForKey:@"kind"] isEqual:@"ls"] || [f count] < 5 || [[f objectAtIndex:0] isEqual:@"1"]) return;
  if ([[f objectAtIndex:4] hasPrefix:@"."]) return;
  [incoming addObject:describe([f objectAtIndex:4], NBLongLong([f objectAtIndex:1]), [[f objectAtIndex:2] intValue])];
}
- (void)serve:(NBServe *)s progress:(long long)done of:(long long)total request:(NSDictionary *)r { (void)s; (void)done; (void)total; (void)r; }
- (void)serve:(NBServe *)s done:(NSString *)status info:(NSArray *)f request:(NSDictionary *)r {
  NSString *kind = [r objectForKey:@"kind"], *msg = [f count] ? [f objectAtIndex:0] : @""; BOOL ok = [status isEqual:@"OK"];
  (void)s;
  if ([kind isEqual:@"ls"]) {
    listing = NO;
    [listedAt release]; listedAt = [[NSDate date] retain];
    if (ok) {
      unsigned i, mine = 0;
      madeFolder = YES;
      [items setArray:[incoming sortedArrayUsingFunction:newestFirst context:NULL]];
      [self setProblem:nil];
      for (i = 0; i < [items count]; i++) {                    /* the oldest sent from Macs go */
        NSDictionary *it = [items objectAtIndex:i];
        if (![[it objectForKey:@"from"] length] || ++mine <= NB_CLIP_KEEP) continue;
        [self request:[NSArray arrayWithObjects:@"DELETE", [[self folder] stringByAppendingPathComponent:[it objectForKey:@"name"]], nil] kind:@"delete" extra:nil];
      }
    } else if ([msg rangeOfString:@"not found" options:NSCaseInsensitiveSearch].location != NSNotFound || [msg rangeOfString:@"isn't there"].location != NSNotFound ||
               [msg rangeOfString:@"404"].location != NSNotFound) {
      [items removeAllObjects]; [self setProblem:nil];          /* nothing shared yet */
    } else [self setProblem:msg];
    [incoming removeAllObjects];
  } else if ([kind isEqual:@"mkdir"]) {
    madeFolder = YES;                                          /* (an error here: it was there already) */
  } else if ([kind isEqual:@"put"]) {
    unlink([[r objectForKey:@"local"] fileSystemRepresentation]);
    if (ok) {
      [sent release]; sent = [[NSString stringWithFormat:U("Sent " LQ "%@" RQ), [r objectForKey:@"words"]] retain];
      [sentAt release]; sentAt = [[NSDate date] retain];
      [listedAt release]; listedAt = nil;
      [self refreshNow];
    } else {
      [self setProblem:[NSString stringWithFormat:@"Not sent: %@", msg]];
      NSBeep();
    }
  } else if ([kind isEqual:@"get"]) {
    taking--;
    if (!ok || ![self paste:[r objectForKey:@"local"] item:[r objectForKey:@"item"]]) {
      [self setProblem:ok ? @"That item couldn't be read." : [NSString stringWithFormat:@"Couldn't get it: %@", msg]];
      NSBeep();
    }
    unlink([[r objectForKey:@"local"] fileSystemRepresentation]);
  }
  [self fill];
  if (![serve busy]) [self performSelector:@selector(idle) withObject:nil afterDelay:300];
}

/* ---- the submenu ---- */
- (NSMenu *)menu {
  NSMenu *m = [[[NSMenu alloc] initWithTitle:@"Clipboard"] autorelease];
  [m setDelegate:self];
  [m addItemWithTitle:U("Send Clipboard") action:@selector(sendItem:) keyEquivalent:@""];   /* (so it isn't empty) */
  [[m itemAtIndex:0] setTarget:self];
  return m;
}
- (void)menuNeedsUpdate:(NSMenu *)m { if (m != shown) { [shown release]; shown = [m retain]; } [self fill]; }
- (void)sendItem:(id)x { (void)x; if ([self send]) NSBeep(); }
- (void)takeItem:(NSMenuItem *)i { [self take:[i representedObject]]; }
- (void)showFolder:(id)x { (void)x; [[controller browser] go:[self folder]]; [[controller browser] show]; }
static NSMenuItem *line(NSMenu *m, NSString *t, id target, SEL a) {
  NSMenuItem *i = [m addItemWithTitle:t action:a keyEquivalent:@""]; [i setTarget:target]; [i setEnabled:a != NULL]; return i;
}
- (void)fill {
  NSMenu *m = shown; NSMenuItem *i; unsigned k, n = 0; NSString *why;
  if (!m) return;
  while ([m numberOfItems]) [m removeItemAtIndex:0];
  why = [self whatsCopied];
  i = line(m, @"Send Clipboard", self, why ? NULL : @selector(sendItem:));
  if (why) [i setToolTip:why];
  if (sent && sentAt && -[sentAt timeIntervalSinceNow] < 120) { i = line(m, sent, nil, NULL); [i setIndentationLevel:1]; }
  [m addItem:[NSMenuItem separatorItem]];
  if (problem) { i = line(m, problem, nil, NULL); }
  for (k = 0; k < [items count] && n < 10; k++, n++) {
    NSDictionary *it = [items objectAtIndex:k]; NSString *w = [it objectForKey:@"words"], *t;
    if ([w length] > 36) w = [[w substringToIndex:35] stringByAppendingString:U(NB_ELLIPSIS)];
    t = [[it objectForKey:@"from"] length] ? [NSString stringWithFormat:U(LQ "%@" RQ "  " NB_DASH " %@, %@"), w, [it objectForKey:@"from"], NBShortTime([[it objectForKey:@"mtime"] longValue])]
                                           : [NSString stringWithFormat:U("%@  " NB_DASH " %@"), [it objectForKey:@"name"], NBShortTime([[it objectForKey:@"mtime"] longValue])];
    i = line(m, t, self, [self takeable:it] ? @selector(takeItem:) : NULL);
    [i setRepresentedObject:it];
    [i setToolTip:[self takeable:it] ? @"Choose it to put it on this Mac's clipboard." : @"Too big, or not text or a picture: open it from Browse Nextcloud."];
  }
  if (![items count] && !problem) line(m, listing ? U("Getting the list" NB_ELLIPSIS) : @"Nothing shared yet", nil, NULL);
  [m addItem:[NSMenuItem separatorItem]];
  line(m, @"Show in Browse Nextcloud", self, @selector(showFolder:));
}
@end
