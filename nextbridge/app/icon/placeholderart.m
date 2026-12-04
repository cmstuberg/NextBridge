/* placeholderart: the icon of a Nextcloud placeholder in the Finder (512 px PNG): a white page with
 * a folded corner and a blue cloud on it. Run once through tools/gui-run; the PNG and the .icns
 * made from it are committed. */
#import <Cocoa/Cocoa.h>

int main(int argc, char **argv) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSImage *img; NSBitmapImageRep *rep; NSBezierPath *page, *fold, *cl; NSShadow *sh;
  NSColor *blue = [NSColor colorWithCalibratedRed:0.13 green:0.45 blue:0.86 alpha:1];
  float x0 = 96, y0 = 40, w = 320, h = 432, f = 96;           /* the page, and its folded corner */
  [NSApplication sharedApplication];
  img = [[NSImage alloc] initWithSize:NSMakeSize(512, 512)];
  [img lockFocus];
  [[NSColor clearColor] set]; NSRectFill(NSMakeRect(0, 0, 512, 512));
  page = [NSBezierPath bezierPath];
  [page moveToPoint:NSMakePoint(x0, y0)]; [page lineToPoint:NSMakePoint(x0 + w, y0)];
  [page lineToPoint:NSMakePoint(x0 + w, y0 + h - f)]; [page lineToPoint:NSMakePoint(x0 + w - f, y0 + h)];
  [page lineToPoint:NSMakePoint(x0, y0 + h)]; [page closePath];
  [NSGraphicsContext saveGraphicsState];
  sh = [[[NSShadow alloc] init] autorelease]; [sh setShadowOffset:NSMakeSize(0, -6)]; [sh setShadowBlurRadius:14];
  [sh setShadowColor:[NSColor colorWithCalibratedWhite:0 alpha:0.35]]; [sh set];
  [[NSColor whiteColor] set]; [page fill];
  [NSGraphicsContext restoreGraphicsState];
  [[NSColor colorWithCalibratedWhite:0.7 alpha:1] set]; [page setLineWidth:4]; [page stroke];
  fold = [NSBezierPath bezierPath];
  [fold moveToPoint:NSMakePoint(x0 + w - f, y0 + h)]; [fold lineToPoint:NSMakePoint(x0 + w - f, y0 + h - f)];
  [fold lineToPoint:NSMakePoint(x0 + w, y0 + h - f)]; [fold closePath];
  [[NSColor colorWithCalibratedWhite:0.88 alpha:1] set]; [fold fill];
  [[NSColor colorWithCalibratedWhite:0.7 alpha:1] set]; [fold setLineWidth:4]; [fold stroke];
  /* the cloud: three circles on a rounded base, in the middle of the page */
  cl = [NSBezierPath bezierPath];
  [cl appendBezierPathWithOvalInRect:NSMakeRect(156, 170, 110, 110)];
  [cl appendBezierPathWithOvalInRect:NSMakeRect(210, 200, 130, 130)];
  [cl appendBezierPathWithOvalInRect:NSMakeRect(282, 170, 96, 96)];
  [cl appendBezierPathWithRect:NSMakeRect(191, 170, 152, 70)];                  /* the base, rounded by two circles */
  [cl appendBezierPathWithOvalInRect:NSMakeRect(156, 170, 70, 70)];
  [cl appendBezierPathWithOvalInRect:NSMakeRect(308, 170, 70, 70)];
  [blue set]; [cl fill];
  [img unlockFocus];
  rep = [NSBitmapImageRep imageRepWithData:[img TIFFRepresentation]];
  [[rep representationUsingType:NSPNGFileType properties:[NSDictionary dictionary]] writeToFile:[NSString stringWithUTF8String:argv[1]] atomically:YES];
  [pool release];
  return 0;
}
