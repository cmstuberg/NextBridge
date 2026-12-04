/* NBTask: runs the nextbridge engine for the NextBridge app, without blocking its menu.
 * 10.4+, ObjC 1. Output arrives line by line (stdout) and the end with the exit status and the
 * last thing it said on stderr (the human-readable error). */
#import <Cocoa/Cocoa.h>

@interface NBTask : NSObject {
  NSTask *task;
  NSPipe *outPipe, *errPipe, *inPipe;
  NSMutableString *outBuf, *allOut, *errText;
  id target; SEL lineSel, doneSel;     /* -line:(NSString *)l task:(NBTask *)t ; -taskDone:(NBTask *)t */
  NSString *tag;
  BOOL outClosed, errClosed, exited;
  int status;
}
/* runs `engine args...`; input (may be nil) goes to its stdin and stdin is closed */
+ (NBTask *)run:(NSString *)engine args:(NSArray *)args input:(NSString *)input
         target:(id)t line:(SEL)ls done:(SEL)ds tag:(NSString *)tag;
- (int)status;
- (NSString *)output;                  /* all of stdout */
- (NSString *)errorText;               /* the last non-empty stderr line */
- (NSString *)tag;
- (void)stop;
@end
