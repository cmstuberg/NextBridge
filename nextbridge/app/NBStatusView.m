#import "NBStatusView.h"

#define W 26.0

/* the cloud, 18 x 11, with its bottom edge at y */
static NSBezierPath *cloud(float x, float y) {
  NSBezierPath *p = [NSBezierPath bezierPath];
  [p moveToPoint:NSMakePoint(x + 4, y)];
  [p lineToPoint:NSMakePoint(x + 14.5, y)];
  [p appendBezierPathWithArcWithCenter:NSMakePoint(x + 14.5, y + 3.5) radius:3.5 startAngle:270 endAngle:75];
  [p appendBezierPathWithArcWithCenter:NSMakePoint(x + 10, y + 6.5) radius:4.5 startAngle:20 endAngle:160];
  [p appendBezierPathWithArcWithCenter:NSMakePoint(x + 4.5, y + 4) radius:3 startAngle:100 endAngle:270];
  [p closePath];
  return p;
}

static void drawIcon(NSRect b, BOOL light, BOOL faded, double progress, BOOL done, BOOL attention) {
  NSColor *ink = light ? [NSColor whiteColor] : [NSColor colorWithCalibratedWhite:0.0 alpha:faded ? 0.35 : 0.85];
  float x = floor(NSMidX(b) - 9), y = floor(NSMidY(b) - 5) + 0.5;
  NSBezierPath *c = cloud(x, y);
  [ink set];
  [c setLineWidth:1.4];
  [c stroke];
  if (progress >= 0) {                     /* a ring inside the cloud, filling clockwise */
    NSPoint m = NSMakePoint(x + 10, y + 4.2); NSBezierPath *ring = [NSBezierPath bezierPath], *pie;
    [ring appendBezierPathWithArcWithCenter:m radius:2.6 startAngle:0 endAngle:360];
    [ring setLineWidth:0.8]; [ring stroke];
    pie = [NSBezierPath bezierPath];
    [pie moveToPoint:m];
    [pie appendBezierPathWithArcWithCenter:m radius:2.6 startAngle:90 endAngle:90 - 360 * (progress > 1 ? 1 : progress) clockwise:YES];
    [pie closePath]; [pie fill];
  } else if (done) {                       /* a check mark */
    NSBezierPath *k = [NSBezierPath bezierPath];
    [k moveToPoint:NSMakePoint(x + 7, y + 4.5)]; [k lineToPoint:NSMakePoint(x + 9.3, y + 2.2)]; [k lineToPoint:NSMakePoint(x + 13.5, y + 7)];
    [k setLineWidth:1.6]; [k stroke];
  }
  if (attention) {                         /* a dot at the top right */
    [(light ? [NSColor whiteColor] : [NSColor colorWithCalibratedRed:0.85 green:0.2 blue:0.15 alpha:1]) set];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + 16.5, y + 8.5, 5, 5)] fill];
  }
}

@implementation NBStatusView

- (id)initWithStatusItem:(NSStatusItem *)i delegate:(id)d {
  if ((self = [super initWithFrame:NSMakeRect(0, 0, W, [[NSStatusBar systemStatusBar] thickness])])) {
    item = i; delegate = d; progress = -1;
    [self registerForDraggedTypes:[NSArray arrayWithObject:NSFilenamesPboardType]];
  }
  return self;
}
- (void)dealloc { [doneTimer invalidate]; [super dealloc]; }

+ (NSImage *)iconHighlighted:(BOOL)h faded:(BOOL)f progress:(double)p done:(BOOL)d attention:(BOOL)a {
  NSImage *img = [[[NSImage alloc] initWithSize:NSMakeSize(W, 22)] autorelease];
  [img lockFocus];
  if (h) { [[NSColor selectedMenuItemColor] set]; NSRectFill(NSMakeRect(0, 0, W, 22)); }
  drawIcon(NSMakeRect(0, 0, W, 22), h, f, p, d, a);
  [img unlockFocus];
  return img;
}

- (void)drawRect:(NSRect)r {
  BOOL lit = highlighted || dragging;
  if (lit) {
    if ([item respondsToSelector:@selector(drawStatusBarBackgroundInRect:withHighlight:)])
      [item drawStatusBarBackgroundInRect:[self bounds] withHighlight:YES];
    else { [[NSColor selectedMenuItemColor] set]; NSRectFill([self bounds]); }
  }
  drawIcon([self bounds], lit, faded, progress, done, attention);
}

- (void)setHighlighted:(BOOL)h { highlighted = h; [self setNeedsDisplay:YES]; }
- (void)setFaded:(BOOL)f { faded = f; [self setNeedsDisplay:YES]; }
- (void)setAttention:(BOOL)a { attention = a; [self setNeedsDisplay:YES]; }
- (BOOL)attention { return attention; }
- (void)setProgress:(double)p { progress = p; [self setNeedsDisplay:YES]; }
- (void)endDone:(NSTimer *)t { (void)t; doneTimer = nil; done = NO; [self setNeedsDisplay:YES]; }
- (void)flashDone {
  done = YES; [self setNeedsDisplay:YES];
  [doneTimer invalidate];
  doneTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(endDone:) userInfo:nil repeats:NO];
}

- (void)mouseDown:(NSEvent *)e { (void)e; [delegate statusViewWantsMenu:self]; }
- (void)rightMouseDown:(NSEvent *)e { (void)e; [delegate statusViewWantsMenu:self]; }

/* ---- drops ---- */
- (NSArray *)pathsIn:(id <NSDraggingInfo>)info {
  NSArray *a = [[info draggingPasteboard] propertyListForType:NSFilenamesPboardType];
  return [a isKindOfClass:[NSArray class]] ? a : nil;
}
- (NSDragOperation)draggingEntered:(id <NSDraggingInfo>)info {
  if (![[self pathsIn:info] count]) return NSDragOperationNone;
  dragging = YES; [self setNeedsDisplay:YES];
  return NSDragOperationCopy;
}
- (NSDragOperation)draggingUpdated:(id <NSDraggingInfo>)info { return [[self pathsIn:info] count] ? NSDragOperationCopy : NSDragOperationNone; }
- (void)draggingExited:(id <NSDraggingInfo>)info { (void)info; dragging = NO; [self setNeedsDisplay:YES]; }
- (BOOL)prepareForDragOperation:(id <NSDraggingInfo>)info { return [[self pathsIn:info] count] > 0; }
- (BOOL)performDragOperation:(id <NSDraggingInfo>)info {
  NSArray *p = [self pathsIn:info];
  dragging = NO; [self setNeedsDisplay:YES];
  if (![p count]) return NO;
  [delegate statusView:self dropped:p];
  return YES;
}
- (void)concludeDragOperation:(id <NSDraggingInfo>)info { (void)info; dragging = NO; [self setNeedsDisplay:YES]; }
@end
