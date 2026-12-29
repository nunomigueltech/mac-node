// Tells a Mac Catalyst copy, and no other process, that an automation client is reading it: SwiftUI builds the
// accessibility elements of a scroll view's content only then. No system setting is read or written.
#include <CoreFoundation/CoreFoundation.h>

extern int _AXSAutomationEnabled(void);
extern int _AXSApplicationAccessibilityEnabled(void);

// Only an app built from iOS code names the device families it runs on.
static int is_catalyst_app(void) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    return bundle && CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("UIDeviceFamily")) != NULL;
}

// A call from this library reaches the real function: an interposition does not apply to its own image.
static int automation_enabled(void) { return is_catalyst_app() ? 1 : _AXSAutomationEnabled(); }
static int accessibility_enabled(void) { return is_catalyst_app() ? 1 : _AXSApplicationAccessibilityEnabled(); }

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement, *original;
} interposed[] = {
    { (const void *)automation_enabled, (const void *)_AXSAutomationEnabled },
    { (const void *)accessibility_enabled, (const void *)_AXSApplicationAccessibilityEnabled },
};
