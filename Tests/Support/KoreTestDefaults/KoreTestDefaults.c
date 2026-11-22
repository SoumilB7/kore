// Every test process gets a `UserDefaults.standard` of its own. Kore reads and writes `.standard`
// (BoxList, NetPauses, a Workspace's tabs, the KoreNet switch). In a test process that is the test
// runner's domain, which every test process on the Mac shares through cfprefsd: bundles run side
// by side (a gate, another clone's gate, parallel runs) wiped and wrote over each other's state
// mid-test. Made before any test runs (a load-time constructor, after Foundation's), removed at exit.
#include "KoreTestDefaults.h"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <dirent.h>
#include <errno.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

static id own;
static char name[64];

static id ownStandard(id self, SEL cmd) {
    (void)self;
    (void)cmd;
    return own;
}

/// The user's Preferences folder (the real home: a test may point HOME elsewhere).
static int preferences(char *out, size_t size) {
    struct passwd *user = getpwuid(getuid());
    if (!user || !user->pw_dir) return 0;
    return snprintf(out, size, "%s/Library/Preferences", user->pw_dir) < (int)size;
}

static void removeOwn(void) {
    CFStringRef domain = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    ((void (*)(id, SEL, id))objc_msgSend)(own, sel_registerName("removePersistentDomainForName:"), (id)domain);
    CFRelease(domain);
    // Emptied, its file stays: it goes too.
    char folder[1024], file[1200];
    if (preferences(folder, sizeof folder) && snprintf(file, sizeof file, "%s/%s.plist", folder, name) < (int)sizeof file) unlink(file);
}

/// Domains of test processes gone without their exit (killed, crashed): their files go.
static void sweep(void) {
    char folder[1024], file[1200];
    if (!preferences(folder, sizeof folder)) return;
    DIR *dir = opendir(folder);
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        int pid = 0;
        if (strncmp(entry->d_name, "kore-tests-", 11) != 0 || sscanf(entry->d_name + 11, "%d-", &pid) != 1 || pid <= 0) continue;
        if (kill(pid, 0) == 0 || errno != ESRCH) continue;
        if (snprintf(file, sizeof file, "%s/%s", folder, entry->d_name) < (int)sizeof file) unlink(file);
    }
    closedir(dir);
}

__attribute__((constructor)) static void install(void) {
    Class defaults = objc_getClass("NSUserDefaults");
    Method standard = defaults ? class_getClassMethod(defaults, sel_registerName("standardUserDefaults")) : NULL;
    if (!standard) return;
    sweep();
    snprintf(name, sizeof name, "kore-tests-%d-%08x", (int)getpid(), arc4random());
    CFStringRef domain = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    id made = ((id (*)(id, SEL))objc_msgSend)((id)defaults, sel_registerName("alloc"));
    own = ((id (*)(id, SEL, id))objc_msgSend)(made, sel_registerName("initWithSuiteName:"), (id)domain);
    CFRelease(domain);
    if (!own) {
        name[0] = 0;
        return;
    }
    method_setImplementation(standard, (IMP)ownStandard);
    atexit(removeOwn);
}

const char *kore_test_defaults(void) { return name; }
#else
const char *kore_test_defaults(void) { return ""; }
#endif
