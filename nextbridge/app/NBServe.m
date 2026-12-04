#import "NBServe.h"
#import "NBController.h"
#import "NBUI.h"

static NSString *esc(NSString *s) {
  NSMutableString *m = [[s description] mutableCopy];
  [m replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"\t" withString:@"\\t" options:0 range:NSMakeRange(0, [m length])];
  [m replaceOccurrencesOfString:@"\n" withString:@"\\n" options:0 range:NSMakeRange(0, [m length])];
  return [m autorelease];
}
static NSString *unesc(NSString *s) {
  NSMutableString *o = [NSMutableString string]; unsigned i, n = [s length];
  for (i = 0; i < n; i++) {
    unichar c = [s characterAtIndex:i];
    if (c == '\\' && i + 1 < n) { unichar d = [s characterAtIndex:++i]; c = d == 't' ? '\t' : d == 'n' ? '\n' : d; }
    [o appendFormat:@"%C", c];
  }
  return o;
}

@interface NBServe (Reading)
- (void)readMore:(NSFileHandle *)h;
@end

@implementation NBServe

- (id)initWithController:(NBController *)c {
  if ((self = [super init])) {
    controller = c;
    buf = [[NSMutableString alloc] init];
    queue = [[NSMutableArray alloc] init];
  }
  return self;
}
- (void)dealloc { [self stop]; [buf release]; [queue release]; [current release]; [problem release]; [super dealloc]; }

- (void)start {
  NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
  if (task || ![controller engine]) return;
  task = [[NSTask alloc] init];
  [task setLaunchPath:[controller engine]];
  [task setArguments:[NSArray arrayWithObject:@"serve"]];
  [task setStandardInput:in]; [task setStandardOutput:out]; [task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(read:) name:NSFileHandleReadCompletionNotification object:[out fileHandleForReading]];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ended:) name:NSTaskDidTerminateNotification object:task];
  NS_DURING [task launch]; NS_HANDLER [task release]; task = nil; NS_ENDHANDLER
  if (!task) return;
  toEngine = [[in fileHandleForWriting] retain];
  ready = NO;
  [self readMore:[out fileHandleForReading]];
}
- (void)setRepliesWhileMenusOpen:(BOOL)yes { inMenus = yes; }
- (void)readMore:(NSFileHandle *)h {
  if (inMenus) [h readInBackgroundAndNotifyForModes:[NSArray arrayWithObjects:NSDefaultRunLoopMode, NSEventTrackingRunLoopMode, nil]];
  else [h readInBackgroundAndNotify];
}
- (void)stop {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  if (task && [task isRunning]) { NS_DURING [toEngine closeFile]; NS_HANDLER NS_ENDHANDLER [task terminate]; }
  [task release]; task = nil;
  [toEngine release]; toEngine = nil;
  ready = NO;
}

- (void)pump {
  NSString *line;
  if (current || ![queue count]) return;
  if (!task) [self start];
  if (!task || !ready) return;                      /* READY first */
  current = [[queue objectAtIndex:0] retain];
  [queue removeObjectAtIndex:0];
  { NSArray *f = [current objectForKey:@"fields"]; NSMutableArray *e = [NSMutableArray arrayWithObject:[current objectForKey:@"id"]]; unsigned i;
    for (i = 0; i < [f count]; i++) [e addObject:esc([f objectAtIndex:i])];
    line = [[e componentsJoinedByString:@"\t"] stringByAppendingString:@"\n"]; }
  NS_DURING [toEngine writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; NS_HANDLER NS_ENDHANDLER
}

- (void)send:(NSArray *)fields extra:(NSDictionary *)extra target:(id)target {
  NSMutableDictionary *r = extra ? [[extra mutableCopy] autorelease] : [NSMutableDictionary dictionary];
  [r setObject:[NSString stringWithFormat:@"%d", ++nextId] forKey:@"id"];
  [r setObject:fields forKey:@"fields"];
  if (target) [r setObject:[NSValue valueWithNonretainedObject:target] forKey:@"target"];
  [queue addObject:r];
  [self pump];
}
- (BOOL)busy { return current != nil || [queue count] > 0; }
- (NSDictionary *)current { return current; }
- (unsigned)waiting { return [queue count]; }
- (void)cancelCurrent { if (current && task) [task interrupt]; }
- (void)cancelAll { [queue removeAllObjects]; [self cancelCurrent]; }

- (void)finish:(NSString *)status fields:(NSArray *)f {
  NSDictionary *r = [current autorelease]; id t = [[r objectForKey:@"target"] nonretainedObjectValue];
  current = nil;
  if (t) [t serve:self done:status info:f request:r];
  [self pump];
}
- (void)line:(NSString *)l {
  NSArray *raw = [l componentsSeparatedByString:@"\t"]; NSMutableArray *f = [NSMutableArray array]; unsigned i; NSString *kind; id t;
  if ([raw count] < 2) return;
  for (i = 2; i < [raw count]; i++) [f addObject:unesc([raw objectAtIndex:i])];
  kind = [raw objectAtIndex:1];
  if ([[raw objectAtIndex:0] isEqual:@"0"]) {                      /* the engine itself */
    if ([kind isEqual:@"READY"]) { ready = YES; [problem release]; problem = nil; [self pump]; }
    else if ([kind isEqual:@"ERR"]) { [problem release]; problem = [[f lastObject] copy]; }
    return;
  }
  if (!current || ![[raw objectAtIndex:0] isEqual:[current objectForKey:@"id"]]) return;
  t = [[current objectForKey:@"target"] nonretainedObjectValue];
  if ([kind isEqual:@"ITEM"]) { if (t) [t serve:self item:f request:current]; }
  else if ([kind isEqual:@"PROGRESS"]) { if (t && [f count] == 2) [t serve:self progress:NBLongLong([f objectAtIndex:0]) of:NBLongLong([f objectAtIndex:1]) request:current]; }
  else [self finish:kind fields:f];
}
- (void)read:(NSNotification *)n {
  NSData *d = [[n userInfo] objectForKey:NSFileHandleNotificationDataItem]; NSRange r;
  if (![d length]) return;                                         /* (ended: handles it) */
  { NSString *s = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease]; if (s) [buf appendString:s]; }
  while ((r = [buf rangeOfString:@"\n"]).location != NSNotFound) {
    NSString *l = [[buf substringToIndex:r.location] retain];
    [buf deleteCharactersInRange:NSMakeRange(0, r.location + 1)];
    [self line:l];
    [l release];
  }
  [self readMore:[n object]];
}
- (void)ended:(NSNotification *)n {
  (void)n;
  [self stop];
  [buf setString:@""];
  /* whatever was under way failed; the queue starts a new engine */
  if (current) [self finish:@"ERR" fields:[NSArray arrayWithObject:problem ? problem : @"NextBridge's engine stopped."]];
  else if ([queue count] && problem) {                             /* it can't even start (signed out, offline) */
    NSArray *q = [[queue copy] autorelease]; unsigned i;
    [queue removeAllObjects];
    for (i = 0; i < [q count]; i++) { id t = [[[q objectAtIndex:i] objectForKey:@"target"] nonretainedObjectValue];
      if (t) [t serve:self done:@"ERR" info:[NSArray arrayWithObject:problem] request:[q objectAtIndex:i]]; }
  }
}
@end
