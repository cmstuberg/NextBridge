/* NextBridge: Nextcloud files, share links and clipboard for PowerPC Macs, 10.4+ (board e56).
 * A menu-bar app (LSUIElement). Nib-less, manual retain/release, no 10.5+ APIs.
 *
 *   NextBridge.app/Contents/MacOS/NextBridge --uitest DIR    drive the app (NBUITest.m) */
#import <Cocoa/Cocoa.h>
#include <signal.h>
#include <string.h>
#import "NBController.h"

int main(int argc, char *argv[]) {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NBController *c; int i;
  signal(SIGPIPE, SIG_IGN);
  [NSApplication sharedApplication];
  c = [[NBController alloc] init];
  for (i = 1; i < argc; i++)
    if (!strcmp(argv[i], "--uitest") && i + 1 < argc) [c setUITestDir:[NSString stringWithUTF8String:argv[++i]]];
  [NSApp setDelegate:c];
  [NSApp run];
  [c release];
  [pool release];
  return 0;
}
