// Built into the Mac Catalyst build of the harness only. Tells its copy, and no other process, that an automation client is reading it: SwiftUI builds the
// accessibility elements of a scroll view's content only then. No system setting is read or written.
#ifdef CATALYST

#include <CoreFoundation/CoreFoundation.h>

extern int _AXSAutomationEnabled(void);
extern int _AXSApplicationAccessibilityEnabled(void);

// A call from this library reaches the real function: an interposition does not apply to its own image.
static int automation_enabled(void) { return 1; }
static int accessibility_enabled(void) { return 1; }

__attribute__((used, section("__DATA,__interpose"))) static struct {
    const void *replacement, *original;
} interposed[] = {
    { (const void *)automation_enabled, (const void *)_AXSAutomationEnabled },
    { (const void *)accessibility_enabled, (const void *)_AXSApplicationAccessibilityEnabled },
};

#endif
