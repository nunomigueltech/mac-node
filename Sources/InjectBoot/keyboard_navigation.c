// Makes this copy, and no other process, read System Settings > Keyboard > "Keyboard navigation" as on, when its
// session asked for that. HIToolbox reads the setting once, at AppKit's first question, so a copy cannot change it.
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>

// A call from this library reaches the real function: an interposition does not apply to its own image.
static CFPropertyListRef copy_value(CFStringRef key, CFStringRef application, CFStringRef user, CFStringRef host) {
    if (key && CFEqual(key, CFSTR("AppleKeyboardUIMode")) && getenv("HARNESS_KEYBOARD_NAVIGATION")) {
        int all_controls = 2;
        return CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &all_controls);
    }
    return CFPreferencesCopyValue(key, application, user, host);
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement, *original;
} interposed[] = {
    { (const void *)copy_value, (const void *)CFPreferencesCopyValue },
};
