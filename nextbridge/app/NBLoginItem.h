/* Open at login, the way that works on both 10.4 and 10.5: the loginwindow
 * preferences' AutoLaunchedApplicationDictionary (what System Preferences > Accounts >
 * Login Items edits). $NEXTBRIDGE_LOGIN_DOMAIN replaces the "loginwindow" domain for tests. */
#import <Foundation/Foundation.h>

@interface NBLoginItem : NSObject
+ (BOOL)isEnabledForPath:(NSString *)appPath;
+ (void)setEnabled:(BOOL)on forPath:(NSString *)appPath;
@end
