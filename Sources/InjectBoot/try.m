#import <Foundation/Foundation.h>

#import "InjectBoot.h"

// Swift cannot catch an Objective-C exception. Returns its name and reason (retained), or nil.
CFTypeRef harness_try(void (^block)(void)) {
    @try { block(); return NULL; }
    @catch (NSException *e) {
        return CFBridgingRetain([NSString stringWithFormat:@"%@: %@", e.name, e.reason]);
    }
}
