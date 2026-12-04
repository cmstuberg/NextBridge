/* NBServe: one long-running `nextbridge serve` (engine/serve.m) for the window: requests go out one
 * at a time, in order; replies come back to a target. The window keeps two: one for browsing and
 * one for transfers, so a big upload doesn't stop you looking around. 10.4+, manual retain/release.
 *
 * A request's target gets
 *   -serve:(NBServe *)s item:(NSArray *)fields request:(NSDictionary *)r      LS: dir size mtime fileid name etag type
 *   -serve:(NBServe *)s progress:(long long)done of:(long long)total request:(NSDictionary *)r
 *   -serve:(NBServe *)s done:(NSString *)status info:(NSArray *)fields request:(NSDictionary *)r
 *     status: OK, EXISTS or ERR (fields: the reply's own fields: the url, the path, the message, ...)
 * The request dictionary is the one given to -send:..., plus "id", so callers can carry their own keys. */
#import <Cocoa/Cocoa.h>

@class NBController, NBServe;

@interface NSObject (NBServeTarget)
- (void)serve:(NBServe *)s item:(NSArray *)fields request:(NSDictionary *)r;
- (void)serve:(NBServe *)s progress:(long long)done of:(long long)total request:(NSDictionary *)r;
- (void)serve:(NBServe *)s done:(NSString *)status info:(NSArray *)fields request:(NSDictionary *)r;
@end

@interface NBServe : NSObject {
  NBController *controller;            /* not retained */
  NSTask *task;
  NSFileHandle *toEngine;
  NSMutableString *buf;
  NSMutableArray *queue;               /* requests waiting */
  NSMutableDictionary *current;        /* the one under way */
  int nextId;
  BOOL ready;
  NSString *problem;                   /* why the engine stopped, if it did */
  BOOL inMenus;                        /* replies arrive while a menu is open too */
}
- (id)initWithController:(NBController *)c;
/* fields: the request after the id ("LS", path); extra: the caller's own keys (may be nil) */
- (void)send:(NSArray *)fields extra:(NSDictionary *)extra target:(id)target;
- (void)cancelCurrent;                 /* the transfer under way stops (its reply: ERR cancelled) */
- (void)cancelAll;
- (BOOL)busy;
- (NSDictionary *)current;
- (unsigned)waiting;
- (void)stop;
- (void)setRepliesWhileMenusOpen:(BOOL)yes;   /* (the clipboard list fills in while its menu shows) */
@end
