/* Growl 1.2.2's framework sources against the 10.4u SDK: the few 10.5 SDK names
 * they use. None of them changes behaviour on 10.4 or 10.5 (no garbage collection
 * in our apps; drain == release without GC). */
#ifndef PPC_GROWL_COMPAT_H
#define PPC_GROWL_COMPAT_H

#include <AvailabilityMacros.h>

#if MAC_OS_X_VERSION_MAX_ALLOWED < 1050
#ifdef __OBJC__
#import <Foundation/Foundation.h>
static inline id NSMakeCollectable (CFTypeRef cf) { return (id) cf; }
#endif
#ifndef NSINTEGER_DEFINED
typedef int NSInteger;
typedef unsigned int NSUInteger;
#define NSINTEGER_DEFINED 1
#endif
#endif

#endif
