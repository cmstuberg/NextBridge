/* NBStatusView: NextBridge's menu-bar icon. A custom status item view, because only a view
 * takes drops: files and folders dropped on it go to the delegate (-statusView:dropped:).
 * A click or a right-click opens the menu (-statusViewWantsMenu:). It draws its own highlight
 * (10.4 has no -drawStatusBarBackgroundInRect:withHighlight:).
 *
 * The icon: a plain cloud. Faded when not signed in; a progress ring
 * while uploading; a check mark for a moment after a link is ready; a dot when something
 * needs a look (a failure, without Growl). 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBStatusView;
@interface NSObject (NBStatusViewDelegate)
- (void)statusView:(NBStatusView *)v dropped:(NSArray *)paths;
- (void)statusViewWantsMenu:(NBStatusView *)v;
@end

@interface NBStatusView : NSView {
  id delegate;                 /* not retained */
  NSStatusItem *item;          /* not retained */
  BOOL highlighted, dragging, faded, attention, done;
  double progress;             /* < 0: not busy; 0..1 */
  NSTimer *doneTimer;
}
- (id)initWithStatusItem:(NSStatusItem *)i delegate:(id)d;
- (void)setHighlighted:(BOOL)h;
- (void)setFaded:(BOOL)f;
- (void)setAttention:(BOOL)a;
- (BOOL)attention;
- (void)setProgress:(double)p;      /* < 0 = not busy */
- (void)flashDone;                  /* the check mark, for two seconds */
/* the icon as an image in a given state (tests and review) */
+ (NSImage *)iconHighlighted:(BOOL)h faded:(BOOL)f progress:(double)p done:(BOOL)d attention:(BOOL)a;
@end
