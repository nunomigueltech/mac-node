#include <CoreFoundation/CoreFoundation.h>

/// Runs `block`, catching an Objective-C exception, which Swift cannot. Returns its name and reason (retained), or NULL.
CF_RETURNS_RETAINED CFTypeRef _Nullable harness_try(void (^_Nonnull block)(void));
