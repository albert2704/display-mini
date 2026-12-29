// Thin Objective-C / C bridge for Display Mini.
// Pure application logic and tests live in Blood and never touch hardware.
// Every Apple-only API is deliberately isolated behind display_bridge_* symbols.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <pwd.h>
#import <signal.h>
#import <spawn.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

#define MAX_DISPLAYS 64
#define MAX_MODES 256
#define MAX_OWNED 64

typedef struct {
    int32_t mode_id;
    int32_t width;
    int32_t height;
    int32_t pixel_width;
    int32_t pixel_height;
    int32_t refresh_milli_hz;
} BridgeMode;

typedef struct {
    uint32_t display_id;
    char uuid[64];
    char name[160];
    int builtin;
    int online;
    int active;
    int virtual_display;
    int native_brightness;
    double hardware_brightness;
    double brightness;
    double software_fraction;
    int volume_supported;
    double volume;
    int has_remembered_volume;
    double remembered_volume;
    int contrast_supported;
    double contrast;
    int current_mode_id;
    int cur_width;
    int cur_height;
    int cur_pixel_width;
    int cur_pixel_height;
    int cur_refresh_milli;
    int mode_count;
    BridgeMode modes[MAX_MODES];
    int force_software;
    int slow_timing;
    int ddc_probed;
    int ddc_probe_ok;
    int ddc_transport; // 0 standard, 1 mcdp, 2 none, 3 ambiguous
    int ddc_service_count;
    int ddc_delay_ms;
    int ddc_brightness_status;
    int ddc_brightness_attempts;
    int ddc_brightness_current;
    int ddc_brightness_max;
    int ddc_volume_status;
    int ddc_volume_attempts;
    int ddc_volume_current;
    int ddc_volume_max;
    int ddc_advanced_ok;
    int ddc_contrast_status;
    int ddc_contrast_current;
    int ddc_contrast_max;
    int ddc_input_status;
    int ddc_input_current;
    uint64_t wake_registry_id;
} BridgeDisplay;

static BridgeDisplay g_displays[MAX_DISPLAYS];
static int g_display_count = 0;

static uint32_t g_owned_ids[MAX_OWNED];
static char g_owned_uuids[MAX_OWNED][64];
static uint64_t g_owned_registry[MAX_OWNED];
static int g_owned_count = 0;

static char g_helper_path[PATH_MAX];
static int g_helper_checked = 0;

static void *g_display_services = NULL;
static void *g_sky_light = NULL;

static NSStatusItem *g_status_item = nil;
static id g_status_target = nil;
static NSMutableDictionary<NSString *, NSWindow *> *g_overlay_windows = nil;

static EventHandlerRef g_hotkey_handler = NULL;
static EventHotKeyRef g_hotkey_refs[16] = { NULL };
static int g_hotkey_used[16] = { 0 };
static volatile int32_t g_hotkey_queue[64];
static volatile int g_hotkey_head = 0;
static volatile int g_hotkey_tail = 0;

static IOPMAssertionID g_awake_assertion = 0;
static int g_awake_active = 0;

static volatile int64_t g_display_change_generation = 0;
static volatile uint32_t g_last_reconfig_display = 0;
static volatile uint64_t g_last_reconfig_flags = 0;
static int g_reconfig_callback_registered = 0;
static id g_screen_params_observer = nil;
static NSMutableArray *g_workspace_observers = nil;
static volatile int g_session_asleep = 0;
static volatile int g_session_inactive = 0;
static int g_io_observers_installed = 0;
static IONotificationPortRef g_io_notify_port = NULL;
static io_iterator_t g_io_notify_iters[8] = { 0 };
static int g_io_notify_count = 0;
static id g_activity_token = nil;
static volatile int32_t g_last_auto_wake_rc = 0;
static volatile int32_t g_last_auto_cg_error = 0;
static volatile int32_t g_last_auto_user_activity_rc = 0;

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

static void dm_log_recovery_line(const char *message, size_t len) {
    if (!message || len == 0) return;
    char text[768];
    size_t n = len < sizeof(text) - 1 ? len : sizeof(text) - 1;
    memcpy(text, message, n);
    text[n] = '\0';
    fprintf(stderr, "Display Mini recovery: %s\n", text);
    fflush(stderr);
    NSLog(@"Display Mini recovery: %s", text);
    const char *home = getenv("HOME");
    if (!home || !home[0]) {
        struct passwd *pw = getpwuid(getuid());
        home = (pw && pw->pw_dir) ? pw->pw_dir : "/tmp";
    }
    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/Library/Application Support/DisplayMini", home);
    mkdir(dir, 0755);
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/recovery.log", dir);
    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > 512 * 1024) {
        char rotated[PATH_MAX];
        snprintf(rotated, sizeof(rotated), "%s.1", path);
        rename(path, rotated);
    }
    FILE *file = fopen(path, "a");
    if (!file) return;
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    char stamp[32];
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &lt);
    fprintf(file, "%s %s\n", stamp, text);
    fclose(file);
}

__attribute__((visibility("default")))
void display_bridge_log_recovery(const char *message, size_t len) {
    dm_log_recovery_line(message, len);
}

static double clamp01(double v) {
    if (v != v) return 1.0;
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static double now_seconds(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

static int find_display_by_id(uint32_t display_id) {
    for (int i = 0; i < g_display_count; i++) {
        if (g_displays[i].display_id == display_id) return i;
    }
    return -1;
}

static int find_display_by_uuid(const char *uuid) {
    for (int i = 0; i < g_display_count; i++) {
        if (strcmp(g_displays[i].uuid, uuid) == 0) return i;
    }
    return -1;
}

/// macOS creates a placeholder fallback display when no physical panel remains
/// active: vendor "unkn" (0x756e6b6e), model "virt" (0x76697274), serial 0,
/// or an all-zero placeholder entry. It must not count as an external monitor.
static int display_is_virtual_id(uint32_t display_id) {
    if (CGDisplayIsBuiltin(display_id) == 1) return 0;
    uint32_t vendor = CGDisplayVendorNumber(display_id);
    uint32_t model = CGDisplayModelNumber(display_id);
    uint32_t serial = CGDisplaySerialNumber(display_id);
    if (vendor == 0u && model == 0u && serial == 0u) return 1;
    if (vendor == 0x756e6b6eu && model == 0x76697274u) return 1;
    if (vendor == UINT32_MAX && model == UINT32_MAX && serial == UINT32_MAX) return 1;
    return 0;
}

static void display_services_symbol(const char *name, void **out) {
    *out = NULL;
    if (!g_display_services) {
        g_display_services = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    }
    if (g_display_services) *out = dlsym(g_display_services, name);
}

static void sky_light_symbol(const char *name, void **out) {
    *out = NULL;
    if (!g_sky_light) {
        g_sky_light = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    }
    if (g_sky_light) *out = dlsym(g_sky_light, name);
}

// ---------------------------------------------------------------------------
// External m1ddc helper
// ---------------------------------------------------------------------------

static const char *helper_path(void) {
    if (g_helper_checked) return g_helper_path[0] ? g_helper_path : NULL;
    g_helper_checked = 1;
    g_helper_path[0] = '\0';
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundle = [[NSBundle mainBundle] bundlePath];
    NSString *cwd = [[NSFileManager defaultManager] currentDirectoryPath];
    NSArray<NSString *> *candidates = @[
        [bundle stringByAppendingPathComponent:@"Contents/Helpers/m1ddc"],
        [cwd stringByAppendingPathComponent:@"vendor/m1ddc"],
        [cwd stringByAppendingPathComponent:@"Vendor/m1ddc"],
    ];
    for (NSString *path in candidates) {
        const char *p = path.UTF8String;
        if (p && access(p, X_OK) == 0) {
            snprintf(g_helper_path, sizeof(g_helper_path), "%s", p);
            break;
        }
    }
    (void)fm;
    return g_helper_path[0] ? g_helper_path : NULL;
}

static int run_process(const char *path, const char *const *args, int arg_count,
                       char *out, size_t out_cap, int *exit_code, int timeout_ms) {
    if (out && out_cap > 0) out[0] = '\0';
    if (exit_code) *exit_code = -1;
    if (!path || access(path, X_OK) != 0) return -1;
    int fds[2];
    if (pipe(fds) != 0) return -1;
    fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_addclose(&actions, fds[1]);
    const char *argv[24];
    if (arg_count > 22) arg_count = 22;
    argv[0] = path;
    for (int i = 0; i < arg_count; i++) argv[i + 1] = args[i];
    argv[arg_count + 1] = NULL;
    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return -2;
    }
    size_t used = 0;
    double deadline = now_seconds() + (double)(timeout_ms > 0 ? timeout_ms : 3000) / 1000.0;
    int status = 0;
    int reaped = 0;
    while (now_seconds() < deadline) {
        struct pollfd pfd = { .fd = fds[0], .events = POLLIN | POLLHUP };
        poll(&pfd, 1, 25);
        if (pfd.revents & (POLLIN | POLLHUP)) {
            char buf[1024];
            ssize_t n = read(fds[0], buf, sizeof(buf));
            if (n > 0) {
                if (out && out_cap > 1 && used < out_cap - 1) {
                    size_t keep = (size_t)n;
                    if (keep > out_cap - 1 - used) keep = out_cap - 1 - used;
                    memcpy(out + used, buf, keep);
                    used += keep;
                    out[used] = '\0';
                }
                if (out && out_cap > 0 && used >= out_cap - 1) {
                    // Cap helper output; stop collecting but still wait briefly.
                }
            }
        }
        if (!reaped) {
            pid_t w = waitpid(pid, &status, WNOHANG);
            if (w == pid) reaped = 1;
        }
        if (reaped) {
            // Drain any remaining bytes already buffered.
            for (;;) {
                char buf[512];
                ssize_t n = read(fds[0], buf, sizeof(buf));
                if (n <= 0) break;
                if (out && out_cap > 1 && used < out_cap - 1) {
                    size_t keep = (size_t)n;
                    if (keep > out_cap - 1 - used) keep = out_cap - 1 - used;
                    memcpy(out + used, buf, keep);
                    used += keep;
                    out[used] = '\0';
                }
            }
            break;
        }
    }
    if (!reaped) {
        kill(pid, SIGTERM);
        usleep(100000);
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == 0) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
        }
        close(fds[0]);
        return -3; // timed out
    }
    close(fds[0]);
    if (exit_code) *exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -4;
    return 0;
}

static int helper_display_command(const char *uuid, int delay_ms, const char *const *extra,
                                  int extra_count, char *out, size_t out_cap, int timeout_ms) {
    const char *hp = helper_path();
    if (!hp) return -1;
    char delay_buf[24];
    snprintf(delay_buf, sizeof(delay_buf), "%d", delay_ms);
    const char *args[12];
    int n = 0;
    args[n++] = "--delay-ms";
    args[n++] = delay_buf;
    args[n++] = "display";
    args[n++] = uuid;
    for (int i = 0; i < extra_count && n < 11; i++) args[n++] = extra[i];
    int code = -1;
    int rc = run_process(hp, args, n, out, out_cap, &code, timeout_ms);
    if (rc != 0) return rc;
    return (code == 0) ? 0 : -2;
}

static int helper_set_verified(const char *uuid, int delay_ms, const char *attribute, int value) {
    char out[256];
    const char *set_args[3] = { "set", attribute, NULL };
    char value_buf[24];
    snprintf(value_buf, sizeof(value_buf), "%d", value);
    set_args[2] = value_buf;
    if (helper_display_command(uuid, delay_ms, set_args, 3, out, sizeof(out), 3500) != 0) return -1;
    const char *get_args[2] = { "get", attribute };
    if (helper_display_command(uuid, delay_ms, get_args, 2, out, sizeof(out), 3500) != 0) return -2;
    char *end = NULL;
    long got = strtol(out, &end, 10);
    if (end == out || got != (long)value) return -3;
    return 0;
}

// ---------------------------------------------------------------------------
// Software dimming overlay windows
// ---------------------------------------------------------------------------

static NSScreen *screen_for_display(uint32_t display_id) {
    for (NSScreen *screen in [NSScreen screens]) {
        NSNumber *num = [[screen deviceDescription] objectForKey:@"NSScreenNumber"];
        if (num && [num unsignedIntValue] == display_id) return screen;
    }
    return nil;
}

static void apply_software_overlay(const BridgeDisplay *d) {
    if (!g_overlay_windows) g_overlay_windows = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithUTF8String:d->uuid];
    if (!key) return;
    NSWindow *existing = [g_overlay_windows objectForKey:key];
    double fraction = d->software_fraction;
    if (fraction >= 0.999 || d->online == 0) {
        if (existing) {
            [existing orderOut:nil];
            [g_overlay_windows removeObjectForKey:key];
        }
        return;
    }
    NSScreen *screen = screen_for_display(d->display_id);
    if (!screen) return;
    NSWindow *window = existing;
    if (!window) {
        window = [[NSWindow alloc] initWithContentRect:screen.frame
                                             styleMask:NSWindowStyleMaskBorderless
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
        window.backgroundColor = [NSColor blackColor];
        window.opaque = NO;
        window.hasShadow = NO;
        window.ignoresMouseEvents = YES;
        window.hidesOnDeactivate = NO;
        window.releasedWhenClosed = NO;
        window.level = (NSWindowLevel)(NSStatusWindowLevel - 1);
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary
            | NSWindowCollectionBehaviorStationary
            | NSWindowCollectionBehaviorIgnoresCycle;
        [g_overlay_windows setObject:window forKey:key];
    }
    [window setFrame:screen.frame display:YES];
    double alpha = 1.0 - clamp01(fraction);
    if (alpha > 0.97) alpha = 0.97;
    window.alphaValue = alpha;
    [window orderFrontRegardless];
}

static void hide_all_overlays(void) {
    for (NSWindow *window in [g_overlay_windows allValues]) {
        [window orderOut:nil];
    }
    [g_overlay_windows removeAllObjects];
}

// ---------------------------------------------------------------------------
// Display enumeration, modes, brightness
// ---------------------------------------------------------------------------

static uint64_t capture_builtin_registry_id(uint32_t display_id, const char *expected_uuid) {
    if (CGDisplayIsBuiltin(display_id) != 1) return 0;
    void *framework = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
    if (!framework) return 0;
    typedef CFDictionaryRef (*CreateInfoFn)(uint32_t);
    CreateInfoFn create_info = (CreateInfoFn)dlsym(framework, "CoreDisplay_DisplayCreateInfoDictionary");
    if (!create_info) return 0;
    CFDictionaryRef info = create_info(display_id);
    uint64_t result = 0;
    if (info) {
        NSDictionary *dict = (__bridge NSDictionary *)info;
        NSString *location = [dict objectForKey:@"IODisplayLocation"];
        if ([location isKindOfClass:[NSString class]]) {
            io_service_t service = IORegistryEntryCopyFromPath(kIOMainPortDefault, (__bridge CFStringRef)location);
            if (service) {
                if (IOObjectConformsTo(service, "IOMobileFramebuffer") == 1) {
                    CFTypeRef marker = IORegistryEntryCreateCFProperty(service, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
                    if (marker) {
                        NSString *matched = CFBridgingRelease(marker);
                        if ([matched isKindOfClass:[NSString class]] && [matched hasPrefix:@"disp0"]) {
                            uint64_t entry_id = 0;
                            if (IORegistryEntryGetRegistryEntryID(service, &entry_id) == KERN_SUCCESS && entry_id != 0 && entry_id != UINT64_MAX) {
                                result = entry_id;
                            }
                        }
                    }
                }
                IOObjectRelease(service);
            }
        }
        CFRelease(info);
    }
    (void)expected_uuid;
    return result;
}

static void fill_name(BridgeDisplay *d, int index) {
    NSScreen *screen = screen_for_display(d->display_id);
    NSString *localized = screen.localizedName;
    if ([localized isKindOfClass:[NSString class]] && localized.length > 0) {
        snprintf(d->name, sizeof(d->name), "%s", localized.UTF8String ?: "");
        if (d->name[0] != '\0') return;
    }
    if (d->builtin) {
        snprintf(d->name, sizeof(d->name), "Built-in Display");
    } else {
        snprintf(d->name, sizeof(d->name), "External Display %d", index + 1);
    }
}

static int private_display_list(CGDirectDisplayID *ids, uint32_t *count) {
    typedef CGError (*GetListFn)(uint32_t, uint32_t *, uint32_t *);
    void *sym = NULL;
    sky_light_symbol("SLSGetDisplayList", &sym);
    if (!sym) sky_light_symbol("CGSGetDisplayList", &sym);
    if (sym) {
        GetListFn get = (GetListFn)sym;
        uint32_t n = 0;
        if (get(MAX_DISPLAYS, ids, &n) == kCGErrorSuccess && n <= MAX_DISPLAYS) {
            *count = n;
            return 1;
        }
    }
    uint32_t n = 0;
    if (CGGetOnlineDisplayList(MAX_DISPLAYS, ids, &n) == kCGErrorSuccess) {
        if (n > MAX_DISPLAYS) n = MAX_DISPLAYS;
        *count = n;
        return 1;
    }
    *count = 0;
    return 0;
}

static void refresh_displays(void) {
    BridgeDisplay old[MAX_DISPLAYS];
    int old_count = g_display_count;
    memcpy(old, g_displays, sizeof(old));
    memset(g_displays, 0, sizeof(g_displays));
    g_display_count = 0;

    CGDirectDisplayID ids[MAX_DISPLAYS];
    uint32_t count = 0;
    private_display_list(ids, &count);
    if (count > MAX_DISPLAYS) count = MAX_DISPLAYS;

    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID did = ids[i];
        char raw_uuid[64] = "";
        CFUUIDRef cf = CGDisplayCreateUUIDFromDisplayID(did);
        if (cf) {
            CFStringRef s = CFUUIDCreateString(kCFAllocatorDefault, cf);
            if (s) {
                NSString *str = CFBridgingRelease(s);
                snprintf(raw_uuid, sizeof(raw_uuid), "%s", str.UTF8String ?: "");
            }
            CFRelease(cf);
        }
        int old_ix = -1;
        for (int o = 0; o < old_count; o++) {
            if (old[o].display_id == did) { old_ix = o; break; }
        }
        if (old_ix < 0 && raw_uuid[0]) {
            for (int o = 0; o < old_count; o++) {
                if (strcmp(old[o].uuid, raw_uuid) == 0) { old_ix = o; break; }
            }
        }
        int builtin = CGDisplayIsBuiltin(did) == 1 ? 1 : 0;
        int online = CGDisplayIsOnline(did) == 1 ? 1 : 0;
        int active = CGDisplayIsActive(did) == 1 ? 1 : 0;
        uint32_t vendor = CGDisplayVendorNumber(did);
        // Keep online displays, real built-in panels (even while offline), and
        // rows this process already knew about (e.g. toggled off in this run).
        if (!online && !(builtin && vendor != 0) && old_ix < 0) continue;

        BridgeDisplay *d = &g_displays[g_display_count];
        d->display_id = did;
        if (raw_uuid[0]) {
            snprintf(d->uuid, sizeof(d->uuid), "%s", raw_uuid);
        } else if (old_ix >= 0 && old[old_ix].uuid[0]) {
            snprintf(d->uuid, sizeof(d->uuid), "%s", old[old_ix].uuid);
        }
        d->builtin = builtin;
        d->online = online;
        d->active = active;
        d->virtual_display = display_is_virtual_id(did);
        fill_name(d, g_display_count);
        d->software_fraction = 1.0;
        d->brightness = 1.0;
        d->hardware_brightness = 1.0;
        d->volume = 1.0;

        if (old_ix >= 0) {
            d->software_fraction = old[old_ix].software_fraction;
            d->force_software = old[old_ix].force_software;
            d->slow_timing = old[old_ix].slow_timing;
            d->volume_supported = old[old_ix].volume_supported;
            d->volume = old[old_ix].volume;
            d->has_remembered_volume = old[old_ix].has_remembered_volume;
            d->remembered_volume = old[old_ix].remembered_volume;
            d->contrast_supported = old[old_ix].contrast_supported;
            d->contrast = old[old_ix].contrast;
            d->ddc_probed = old[old_ix].ddc_probed;
            d->ddc_probe_ok = old[old_ix].ddc_probe_ok;
            d->ddc_transport = old[old_ix].ddc_transport;
            d->ddc_service_count = old[old_ix].ddc_service_count;
            d->ddc_delay_ms = old[old_ix].ddc_delay_ms;
            d->ddc_brightness_status = old[old_ix].ddc_brightness_status;
            d->ddc_brightness_attempts = old[old_ix].ddc_brightness_attempts;
            d->ddc_brightness_current = old[old_ix].ddc_brightness_current;
            d->ddc_brightness_max = old[old_ix].ddc_brightness_max;
            d->ddc_volume_status = old[old_ix].ddc_volume_status;
            d->ddc_volume_attempts = old[old_ix].ddc_volume_attempts;
            d->ddc_volume_current = old[old_ix].ddc_volume_current;
            d->ddc_volume_max = old[old_ix].ddc_volume_max;
            d->ddc_advanced_ok = old[old_ix].ddc_advanced_ok;
            d->ddc_contrast_status = old[old_ix].ddc_contrast_status;
            d->ddc_contrast_current = old[old_ix].ddc_contrast_current;
            d->ddc_contrast_max = old[old_ix].ddc_contrast_max;
            d->ddc_input_status = old[old_ix].ddc_input_status;
            d->ddc_input_current = old[old_ix].ddc_input_current;
            d->wake_registry_id = old[old_ix].wake_registry_id;
        }

        if (online) {
            typedef int32_t (*GetBrightnessFn)(uint32_t, float *);
            GetBrightnessFn get_b = NULL;
            display_services_symbol("DisplayServicesGetBrightness", (void **)&get_b);
            float hw = 0.0f;
            if (get_b && get_b(did, &hw) == 0 && hw >= 0.0f && hw <= 1.0f) {
                d->native_brightness = 1;
                d->hardware_brightness = (double)hw;
                if (d->software_fraction < 0.999) {
                    d->brightness = clamp01(d->software_fraction) * 0.2;
                } else {
                    d->brightness = 0.2 + clamp01((double)hw) * 0.8;
                }
            } else {
                d->native_brightness = 0;
                d->hardware_brightness = 0.0;
                d->brightness = clamp01(d->software_fraction >= 0.999 ? 0.0 : d->software_fraction);
                if (d->force_software == 0 && d->software_fraction >= 0.999) {
                    d->brightness = 1.0;
                }
            }

            CFArrayRef mode_array = CGDisplayCopyAllDisplayModes(did, NULL);
            if (mode_array) {
                CFIndex mc = CFArrayGetCount(mode_array);
                for (CFIndex m = 0; m < mc && d->mode_count < MAX_MODES; m++) {
                    CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(mode_array, m);
                    if (!mode) continue;
                    BridgeMode *bm = &d->modes[d->mode_count];
                    bm->mode_id = (int32_t)CGDisplayModeGetIODisplayModeID(mode);
                    bm->width = (int32_t)CGDisplayModeGetWidth(mode);
                    bm->height = (int32_t)CGDisplayModeGetHeight(mode);
                    bm->pixel_width = (int32_t)CGDisplayModeGetPixelWidth(mode);
                    bm->pixel_height = (int32_t)CGDisplayModeGetPixelHeight(mode);
                    bm->refresh_milli_hz = (int32_t)(CGDisplayModeGetRefreshRate(mode) * 1000.0 + 0.5);
                    d->mode_count++;
                }
                CFRelease(mode_array);
            }
            CGDisplayModeRef current = CGDisplayCopyDisplayMode(did);
            if (current) {
                d->current_mode_id = (int32_t)CGDisplayModeGetIODisplayModeID(current);
                d->cur_width = (int32_t)CGDisplayModeGetWidth(current);
                d->cur_height = (int32_t)CGDisplayModeGetHeight(current);
                d->cur_pixel_width = (int32_t)CGDisplayModeGetPixelWidth(current);
                d->cur_pixel_height = (int32_t)CGDisplayModeGetPixelHeight(current);
                d->cur_refresh_milli = (int32_t)(CGDisplayModeGetRefreshRate(current) * 1000.0 + 0.5);
                CFRelease(current);
            }
        }
        d->wake_registry_id = capture_builtin_registry_id(did, d->uuid);
        apply_software_overlay(d);
        g_display_count++;
    }
}

static int set_native_brightness(uint32_t did, double value) {
    typedef int32_t (*SetBrightnessFn)(uint32_t, float);
    SetBrightnessFn set_b = NULL;
    display_services_symbol("DisplayServicesSetBrightness", (void **)&set_b);
    if (!set_b) return -1;
    return set_b(did, (float)clamp01(value)) == 0 ? 0 : -2;
}

// ---------------------------------------------------------------------------
// DDC probe JSON parsing
// ---------------------------------------------------------------------------

static int status_code(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return 6;
    NSString *v = [s lowercaseString];
    if ([v isEqualToString:@"ok"]) return 0;
    if ([v isEqualToString:@"unsupported"]) return 1;
    if ([v isEqualToString:@"invalidreply"]) return 2;
    if ([v isEqualToString:@"invalidrange"]) return 3;
    if ([v isEqualToString:@"writeerror"]) return 4;
    if ([v isEqualToString:@"readerror"]) return 5;
    return 6;
}

static int transport_code(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return 3;
    NSString *v = [s lowercaseString];
    if ([v isEqualToString:@"standard"]) return 0;
    if ([v isEqualToString:@"mcdp"]) return 1;
    if ([v isEqualToString:@"none"]) return 2;
    return 3;
}

static int json_int(NSDictionary *d, NSString *key, int fallback) {
    id v = [d objectForKey:key];
    if ([v isKindOfClass:[NSNumber class]]) return [v intValue];
    return fallback;
}

static int json_int_any(NSDictionary *d, NSString *primary, NSString *legacy, int fallback) {
    id v = [d objectForKey:primary];
    if (!v && legacy) v = [d objectForKey:legacy];
    if ([v isKindOfClass:[NSNumber class]]) return [v intValue];
    return fallback;
}

static void parse_probe_json(BridgeDisplay *rec, const char *json, int advanced) {
    if (!json || !json[0]) return;
    NSData *data = [NSData dataWithBytes:json length:strlen(json)];
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *root = (NSDictionary *)obj;
    if ([root objectForKey:@"schema"] == nil) return;
    if (json_int_any(root, @"delayMS", @"delay_ms", 0) != (rec->slow_timing ? 150 : 50)) return;
    rec->ddc_service_count = json_int_any(root, @"serviceCount", @"service_count", 0);
    rec->ddc_delay_ms = json_int_any(root, @"delayMS", @"delay_ms", 0);
    rec->ddc_transport = transport_code([root objectForKey:@"transport"]);
    if (!advanced) {
        NSDictionary *b = [root objectForKey:@"brightness"];
        NSDictionary *v = [root objectForKey:@"volume"];
        if (![b isKindOfClass:[NSDictionary class]] || ![v isKindOfClass:[NSDictionary class]]) return;
        rec->ddc_brightness_status = status_code([b objectForKey:@"status"]);
        rec->ddc_brightness_attempts = json_int(b, @"attempts", 0);
        rec->ddc_brightness_current = json_int(b, @"current", -1);
        rec->ddc_brightness_max = json_int(b, @"maximum", -1);
        rec->ddc_volume_status = status_code([v objectForKey:@"status"]);
        rec->ddc_volume_attempts = json_int(v, @"attempts", 0);
        rec->ddc_volume_current = json_int(v, @"current", -1);
        rec->ddc_volume_max = json_int(v, @"maximum", -1);
        rec->ddc_probe_ok = 1;
        rec->ddc_probed = 1;
    } else {
        NSDictionary *c = [root objectForKey:@"contrast"];
        NSDictionary *in = [root objectForKey:@"input"];
        if (![c isKindOfClass:[NSDictionary class]] || ![in isKindOfClass:[NSDictionary class]]) return;
        rec->ddc_contrast_status = status_code([c objectForKey:@"status"]);
        rec->ddc_contrast_current = json_int(c, @"current", -1);
        rec->ddc_contrast_max = json_int(c, @"maximum", -1);
        rec->ddc_input_status = status_code([in objectForKey:@"status"]);
        rec->ddc_input_current = json_int(in, @"current", -1);
        rec->ddc_advanced_ok = 1;
    }
}


__attribute__((visibility("default")))
int32_t display_bridge_local_part(int32_t part) {
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    switch (part) {
        case 0: return lt.tm_year + 1900;
        case 1: return lt.tm_mon + 1;
        case 2: return lt.tm_mday;
        case 3: return lt.tm_hour;
        case 4: return lt.tm_min;
        case 5: return (lt.tm_wday + 6) % 7; // Monday = 0
        case 6: return lt.tm_sec;
        default: return 0;
    }
}

__attribute__((visibility("default")))
int64_t display_bridge_day_index(void) {
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    // Civil day count via mktime with DST-safe midday normalization.
    struct tm copy = lt;
    copy.tm_hour = 12; copy.tm_min = 0; copy.tm_sec = 0; copy.tm_isdst = -1;
    time_t noon = mktime(&copy);
    return (int64_t)((noon + (time_t)(lt.tm_gmtoff)) / 86400);
}

// ---------------------------------------------------------------------------
// Hotkeys
// ---------------------------------------------------------------------------

static OSStatus hotkey_handler(EventHandlerCallRef call, EventRef event, void *context) {
    (void)call; (void)context;
    EventHotKeyID hotkey_id;
    OSStatus status = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                                        sizeof(hotkey_id), NULL, &hotkey_id);
    if (status == noErr && hotkey_id.signature == 'DMIB') {
        int next = (g_hotkey_tail + 1) % 64;
        if (next != g_hotkey_head) {
            g_hotkey_queue[g_hotkey_tail] = (int32_t)hotkey_id.id;
            g_hotkey_tail = next;
        }
    }
    return noErr;
}

static void ensure_hotkey_handler(void) {
    if (g_hotkey_handler) return;
    EventTypeSpec spec = { .eventClass = kEventClassKeyboard, .eventKind = kEventHotKeyPressed };
    InstallEventHandler(GetApplicationEventTarget(), hotkey_handler, 1, &spec, NULL, &g_hotkey_handler);
}

// ---------------------------------------------------------------------------
// Wake helper (runs before AppKit starts when invoked as a short-lived child)
// ---------------------------------------------------------------------------

static int lid_is_open_for_wake(void) {
    io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!root) return 0;
    int open = 0;
    CFTypeRef value = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
            open = CFBooleanGetValue((CFBooleanRef)value) ? 0 : 1;
        }
        CFRelease(value);
    }
    IOObjectRelease(root);
    return open;
}

static io_service_t copy_validated_framebuffer(uint64_t entry_id) {
    if (entry_id == 0 || entry_id == UINT64_MAX) return 0;
    CFMutableDictionaryRef match = IORegistryEntryIDMatching(entry_id);
    if (!match) return 0;
    io_service_t target = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!target) return 0;
    int marker_ok = 0;
    if (IOObjectConformsTo(target, "IOMobileFramebuffer") == 1) {
        CFTypeRef marker = IORegistryEntryCreateCFProperty(target, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
        if (marker) {
            NSString *s = CFBridgingRelease(marker);
            if ([s isKindOfClass:[NSString class]]) {
                NSString *first = [[s componentsSeparatedByString:@","] firstObject];
                marker_ok = [first isEqualToString:@"disp0"];
            }
        }
    }
    int count = 0, internal_count = 0, target_found = 0;
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &iterator) == KERN_SUCCESS) {
        io_service_t service;
        while ((service = IOIteratorNext(iterator)) != 0) {
            count++;
            if (count > 64) { IOObjectRelease(service); break; }
            CFTypeRef marker = IORegistryEntryCreateCFProperty(service, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
            int is_internal = 0;
            if (marker) {
                NSString *s = CFBridgingRelease(marker);
                if ([s isKindOfClass:[NSString class]]) {
                    NSString *first = [[s componentsSeparatedByString:@","] firstObject];
                    is_internal = [first isEqualToString:@"disp0"];
                }
            }
            if (is_internal) {
                internal_count++;
                if (IOObjectIsEqualTo(service, target) == 1) target_found = 1;
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iterator);
    }
    if (!marker_ok || count > 64 || internal_count != 1 || !target_found) {
        IOObjectRelease(target);
        return 0;
    }
    return target;
}

static int wake_child_direct(uint64_t entry_id) {
    alarm(2);
    io_service_t service = copy_validated_framebuffer(entry_id);
    if (!service) {
        printf("panel wake: captured internal service unavailable\n");
        alarm(0);
        return 3;
    }
    void *fw = dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer", RTLD_LAZY);
    if (!fw) {
        IOObjectRelease(service);
        printf("panel wake: framework unavailable\n");
        alarm(0);
        return 4;
    }
    typedef kern_return_t (*OpenFn)(io_service_t, mach_port_t, uint32_t, void **);
    typedef kern_return_t (*PowerFn)(void *, uint32_t);
    OpenFn open_fn = (OpenFn)dlsym(fw, "IOMobileFramebufferOpen");
    PowerFn power_fn = (PowerFn)dlsym(fw, "IOMobileFramebufferRequestPowerChange");
    if (!open_fn || !power_fn) {
        IOObjectRelease(service);
        printf("panel wake: required symbols unavailable\n");
        alarm(0);
        return 4;
    }
    if (!lid_is_open_for_wake()) {
        IOObjectRelease(service);
        printf("panel wake: lid is closed or unknown\n");
        alarm(0);
        return 5;
    }
    void *framebuffer = NULL;
    if (open_fn(service, mach_task_self(), 0, &framebuffer) != KERN_SUCCESS || !framebuffer) {
        IOObjectRelease(service);
        printf("panel wake: open failed\n");
        alarm(0);
        return 6;
    }
    if (!lid_is_open_for_wake()) {
        IOObjectRelease(service);
        printf("panel wake: lid changed or unknown\n");
        alarm(0);
        return 5;
    }
    if (power_fn(framebuffer, 1) != KERN_SUCCESS) {
        IOObjectRelease(service);
        printf("panel wake: power request failed\n");
        alarm(0);
        return 7;
    }
    IOObjectRelease(service);
    printf("panel wake: request accepted\n");
    alarm(0);
    return 0;
}

// ---------------------------------------------------------------------------
// Exported C ABI
// ---------------------------------------------------------------------------

__attribute__((visibility("default")))
int32_t display_bridge_run_wake_helper_if_requested(void) {
    NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
    if (args.count < 2 || ![args[1] isEqualToString:@"--wake-built-in-panel"]) return -1;
    if (args.count != 3) {
        printf("panel wake: invalid arguments\n");
        return 2;
    }
    const char *text = args[2].UTF8String;
    char *end = NULL;
    unsigned long long entry = strtoull(text ?: "", &end, 10);
    if (!text || end == text || *end != '\0' || entry == 0 || entry == UINT64_MAX) {
        printf("panel wake: invalid arguments\n");
        return 2;
    }
    return wake_child_direct((uint64_t)entry);
}

__attribute__((visibility("default")))
int32_t display_bridge_other_instance_running(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if (!bid || bid.length == 0) return 0;
        pid_t self_pid = getpid();
        NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
        for (NSRunningApplication *app in apps) {
            if (app.processIdentifier != self_pid) return 1;
        }
        return 0;
    }
}





__attribute__((visibility("default")))
int32_t display_bridge_ddc_probe(int32_t i);

__attribute__((visibility("default")))
int32_t display_bridge_refresh(void) {
    @autoreleasepool {
        refresh_displays();
        if (helper_path()) {
            for (int i = 0; i < g_display_count; i++) {
                if (!g_displays[i].builtin && !g_displays[i].virtual_display && g_displays[i].online) {
                    display_bridge_ddc_probe(i);
                }
            }
        }
        return g_display_count;
    }
}

__attribute__((visibility("default")))
int32_t display_bridge_display_count(void) { return g_display_count; }

__attribute__((visibility("default")))
int32_t display_bridge_uuid_len(int32_t i) {
    if (i < 0 || i >= g_display_count) return 0;
    return (int32_t)strlen(g_displays[i].uuid);
}

__attribute__((visibility("default")))
int32_t display_bridge_uuid_byte(int32_t i, int32_t off) {
    if (i < 0 || i >= g_display_count) return -1;
    size_t n = strlen(g_displays[i].uuid);
    if (off < 0 || (size_t)off >= n) return -1;
    return (unsigned char)g_displays[i].uuid[off];
}

__attribute__((visibility("default")))
int32_t display_bridge_name_len(int32_t i) {
    if (i < 0 || i >= g_display_count) return 0;
    return (int32_t)strlen(g_displays[i].name);
}

__attribute__((visibility("default")))
int32_t display_bridge_name_byte(int32_t i, int32_t off) {
    if (i < 0 || i >= g_display_count) return -1;
    size_t n = strlen(g_displays[i].name);
    if (off < 0 || (size_t)off >= n) return -1;
    return (unsigned char)g_displays[i].name[off];
}

__attribute__((visibility("default")))
int32_t display_bridge_is_builtin(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].builtin : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_is_online(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].online : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_is_active(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].active : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_is_virtual(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].virtual_display : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_display_id(int32_t i) {
    return (i >= 0 && i < g_display_count) ? (int32_t)g_displays[i].display_id : 0;
}

__attribute__((visibility("default")))
double display_bridge_brightness(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].brightness : 0.0;
}

__attribute__((visibility("default")))
double display_bridge_hardware_brightness(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].hardware_brightness : 0.0;
}

__attribute__((visibility("default")))
double display_bridge_software_fraction(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].software_fraction : 1.0;
}

__attribute__((visibility("default")))
int32_t display_bridge_native_brightness_supported(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].native_brightness : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_brightness(int32_t i, double value) {
    if (i < 0 || i >= g_display_count) return -1;
    @autoreleasepool {
        BridgeDisplay *d = &g_displays[i];
        double v = clamp01(value);
        // Combined brightness: below 20% the hardware floor is 0 and the software
        // overlay handles the low range; above it hardware owns the full range.
        double hw = 0.0;
        double sw = 1.0;
        if (v < 0.2) {
            hw = 0.0;
            sw = clamp01(v / 0.2);
        } else {
            hw = clamp01((v - 0.2) / 0.8);
            sw = 1.0;
        }
        if (d->native_brightness && d->force_software == 0) {
            if (set_native_brightness(d->display_id, hw) == 0) {
                d->hardware_brightness = hw;
                d->brightness = v;
                d->software_fraction = sw;
                apply_software_overlay(d);
                return 0;
            }
        }
        int delay = d->slow_timing ? 150 : 50;
        if (!d->builtin && d->force_software == 0 && helper_path()) {
            int raw = (int)(hw * 100.0 + 0.5);
            if (helper_set_verified(d->uuid, delay, "brightness", raw) == 0) {
                d->hardware_brightness = hw;
                d->brightness = v;
                d->software_fraction = sw;
                apply_software_overlay(d);
                return 0;
            }
        }
        // Software-only displays have no hardware floor to preserve: the overlay
        // carries the full requested range directly.
        d->hardware_brightness = 0.0;
        d->brightness = v;
        d->software_fraction = v < 0.999 ? v : 1.0;
        apply_software_overlay(d);
        return 0;
    }
}

__attribute__((visibility("default")))
int32_t display_bridge_force_software(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].force_software : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_force_software(int32_t i, int32_t enabled) {
    if (i < 0 || i >= g_display_count) return -1;
    g_displays[i].force_software = enabled ? 1 : 0;
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_timing_slow(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].slow_timing : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_timing_slow(int32_t i, int32_t slow) {
    if (i < 0 || i >= g_display_count) return -1;
    g_displays[i].slow_timing = slow ? 1 : 0;
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_volume_supported(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].volume_supported : 0;
}

__attribute__((visibility("default")))
double display_bridge_volume(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].volume : 0.0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_volume(int32_t i, double value) {
    if (i < 0 || i >= g_display_count) return -1;
    @autoreleasepool {
        BridgeDisplay *d = &g_displays[i];
        double v = clamp01(value);
        int delay = d->slow_timing ? 150 : 50;
        int raw = (int)(v * 100.0 + 0.5);
        if (helper_set_verified(d->uuid, delay, "volume", raw) == 0) {
            if (v > 0.0) {
                d->remembered_volume = v;
                d->has_remembered_volume = 1;
            }
            d->volume = v;
            d->volume_supported = 1;
            return 0;
        }
        return -2;
    }
}

__attribute__((visibility("default")))
int32_t display_bridge_toggle_mute(int32_t i) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    if (d->volume > 0.0) {
        d->remembered_volume = d->volume;
        d->has_remembered_volume = 1;
        return display_bridge_set_volume(i, 0.0);
    }
    double restore = 0.25;
    if (d->has_remembered_volume && d->remembered_volume > 0.0 && d->remembered_volume <= 1.0) {
        restore = d->remembered_volume;
    }
    return display_bridge_set_volume(i, restore);
}

__attribute__((visibility("default")))
int32_t display_bridge_contrast_supported(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].contrast_supported : 0;
}

__attribute__((visibility("default")))
double display_bridge_contrast(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].contrast : 0.0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_contrast(int32_t i, double value) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    double v = clamp01(value);
    int delay = d->slow_timing ? 150 : 50;
    int raw = (int)(v * 100.0 + 0.5);
    if (helper_set_verified(d->uuid, delay, "contrast", raw) == 0) {
        d->contrast = v;
        d->contrast_supported = 1;
        return 0;
    }
    return -2;
}

__attribute__((visibility("default")))
int32_t display_bridge_switch_input(int32_t i, int32_t input_value) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    char value_buf[24];
    snprintf(value_buf, sizeof(value_buf), "%d", input_value);
    const char *args[3] = { "set", "input", value_buf };
    char out[256];
    int delay = d->slow_timing ? 150 : 50;
    return helper_display_command(d->uuid, delay, args, 3, out, sizeof(out), 3500);
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_probe(int32_t i) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    if (!helper_path()) return -1;
    char out[8192];
    const char *args[2] = { "probe", "probe-advanced" };
    int delay = d->slow_timing ? 150 : 50;
    int r1 = helper_display_command(d->uuid, delay, &args[0], 1, out, sizeof(out), 4500);
    if (r1 == 0) parse_probe_json(d, out, 0);
    int r2 = helper_display_command(d->uuid, delay, &args[1], 1, out, sizeof(out), 4500);
    if (r2 == 0) parse_probe_json(d, out, 1);
    if (d->ddc_probe_ok) {
        if (d->ddc_brightness_status == 0 && d->ddc_brightness_max > 0 && d->ddc_brightness_current >= 0
            && !d->native_brightness && !d->force_software) {
            double hw = clamp01((double)d->ddc_brightness_current / (double)d->ddc_brightness_max);
            d->hardware_brightness = hw;
            d->brightness = 0.2 + 0.8 * hw;
            d->software_fraction = 1.0;
            apply_software_overlay(d);
        }
        if (d->ddc_volume_status == 0 && d->ddc_volume_max > 0 && d->ddc_volume_current >= 0) {
            d->volume_supported = 1;
            d->volume = (double)d->ddc_volume_current / (double)d->ddc_volume_max;
        } else {
            d->volume_supported = 0;
        }
        if (d->ddc_advanced_ok && d->ddc_contrast_status == 0 && d->ddc_contrast_max > 0) {
            d->contrast_supported = 1;
            d->contrast = (double)d->ddc_contrast_current / (double)d->ddc_contrast_max;
        }
        return 0;
    }
    return -2;
}

__attribute__((visibility("default")))
int32_t display_bridge_helper_available(void) {
    return helper_path() ? 1 : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_probe_ok(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_probe_ok : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_transport(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_transport : 3;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_service_count(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_service_count : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_delay_ms(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_delay_ms : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_brightness_status(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_brightness_status : 6;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_brightness_attempts(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_brightness_attempts : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_brightness_current(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_brightness_current : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_brightness_max(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_brightness_max : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_volume_status(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_volume_status : 6;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_volume_attempts(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_volume_attempts : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_volume_current(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_volume_current : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_volume_max(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_volume_max : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_advanced_ok(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_advanced_ok : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_contrast_status(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_contrast_status : 6;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_contrast_current(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_contrast_current : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_contrast_max(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_contrast_max : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_input_status(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_input_status : 6;
}

__attribute__((visibility("default")))
int32_t display_bridge_ddc_input_current(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].ddc_input_current : -1;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_count(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].mode_count : 0;
}

static const BridgeMode *mode_at(int32_t i, int32_t m) {
    if (i < 0 || i >= g_display_count) return NULL;
    if (m < 0 || m >= g_displays[i].mode_count) return NULL;
    return &g_displays[i].modes[m];
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_id(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->mode_id : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_width(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->width : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_height(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->height : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_pixel_width(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->pixel_width : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_pixel_height(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->pixel_height : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_mode_refresh_milli(int32_t i, int32_t m) {
    const BridgeMode *bm = mode_at(i, m);
    return bm ? bm->refresh_milli_hz : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_mode_id(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].current_mode_id : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_width(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].cur_width : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_height(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].cur_height : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_pixel_width(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].cur_pixel_width : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_pixel_height(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].cur_pixel_height : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_current_refresh_milli(int32_t i) {
    return (i >= 0 && i < g_display_count) ? g_displays[i].cur_refresh_milli : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_mode(int32_t i, int32_t mode_id, int32_t permanent) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    CGDisplayModeRef chosen = NULL;
    CFArrayRef array = CGDisplayCopyAllDisplayModes(d->display_id, NULL);
    if (array) {
        CFIndex mc = CFArrayGetCount(array);
        for (CFIndex m = 0; m < mc; m++) {
            CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(array, m);
            if (mode && (int32_t)CGDisplayModeGetIODisplayModeID(mode) == mode_id) {
                chosen = (CGDisplayModeRef)CFRetain(mode);
                break;
            }
        }
        CFRelease(array);
    }
    if (!chosen) return -2;
    CGDisplayConfigRef config = NULL;
    CGError begin = CGBeginDisplayConfiguration(&config);
    if (begin != kCGErrorSuccess || !config) {
        CFRelease(chosen);
        return -3;
    }
    CGError set = CGConfigureDisplayWithDisplayMode(config, d->display_id, chosen, NULL);
    if (set != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        CFRelease(chosen);
        return -4;
    }
    CGError done = CGCompleteDisplayConfiguration(config, permanent ? kCGConfigurePermanently : kCGConfigureForSession);
    CFRelease(chosen);
    if (done != kCGErrorSuccess) return -5;
    d->current_mode_id = mode_id;
    return 0;
}

static int owned_index(const char *uuid) {
    for (int i = 0; i < g_owned_count; i++) {
        if (strcmp(g_owned_uuids[i], uuid) == 0) return i;
    }
    return -1;
}

static void remove_owned_at(int ix) {
    if (ix < 0 || ix >= g_owned_count) return;
    for (int i = ix; i + 1 < g_owned_count; i++) {
        g_owned_ids[i] = g_owned_ids[i + 1];
        g_owned_registry[i] = g_owned_registry[i + 1];
        memcpy(g_owned_uuids[i], g_owned_uuids[i + 1], sizeof(g_owned_uuids[i]));
    }
    g_owned_count--;
}

static int set_enabled_for_display_ex(uint32_t did, int32_t enabled, int32_t *out_stage, int32_t *out_cg_error) {
    if (out_stage) *out_stage = 0;
    if (out_cg_error) *out_cg_error = 0;
    int ix = find_display_by_id(did);
    // A disabled built-in panel disappears from SLSGetDisplayList while headless.
    // Enabling it must still reach the SkyLight transaction by its stable ID.
    if (ix < 0 && !enabled) return -1;
    BridgeDisplay *d = ix >= 0 ? &g_displays[ix] : NULL;
    if (!enabled) {
        int active = 0;
        for (int k = 0; k < g_display_count; k++) if (g_displays[k].active) active++;
        if (active <= 1) return -2;
    }
    typedef CGError (*SetEnabledFn)(CGDisplayConfigRef, uint32_t, bool);
    SetEnabledFn set_enabled = NULL;
    void *sym = NULL;
    sky_light_symbol("SLSConfigureDisplayEnabled", &sym);
    if (!sym) sky_light_symbol("CGSConfigureDisplayEnabled", &sym);
    if (!sym) return -3;
    set_enabled = (SetEnabledFn)sym;
    CGDisplayConfigRef config = NULL;
    CGError begin = CGBeginDisplayConfiguration(&config);
    if (begin != kCGErrorSuccess || !config) {
        if (out_cg_error) *out_cg_error = (int32_t)begin;
        return -4;
    }
    CGError changed = set_enabled(config, did, enabled ? true : false);
    if (changed != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        if (out_stage) *out_stage = 1;
        if (out_cg_error) *out_cg_error = (int32_t)changed;
        return (int32_t)changed != 0 ? (int32_t)changed : -5;
    }
    CGError complete = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    if (complete != kCGErrorSuccess) {
        if (out_stage) *out_stage = 2;
        if (out_cg_error) *out_cg_error = (int32_t)complete;
        return (int32_t)complete != 0 ? (int32_t)complete : -6;
    }
    if (!enabled) {
        if (d) {
            if (owned_index(d->uuid) < 0 && g_owned_count < MAX_OWNED) {
                int ix2 = g_owned_count++;
                g_owned_ids[ix2] = d->display_id;
                snprintf(g_owned_uuids[ix2], sizeof(g_owned_uuids[ix2]), "%s", d->uuid);
                g_owned_registry[ix2] = d->wake_registry_id;
            }
            d->active = 0;
            d->online = 0;
        }
    } else {
        for (int k = g_owned_count - 1; k >= 0; k--) {
            if (g_owned_ids[k] == did || (d && strcmp(g_owned_uuids[k], d->uuid) == 0)) remove_owned_at(k);
        }
        if (d) {
            d->active = 1;
            d->online = 1;
        }
    }
    return 0;
}

static int set_enabled_for_display(uint32_t did, int32_t enabled) {
    int32_t stage = 0;
    int32_t rc = set_enabled_for_display_ex(did, enabled, &stage, NULL);
    if (rc > 0) return stage == 2 ? -6 : -5;
    if (rc < 0) return rc;
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_set_enabled(int32_t i, int32_t enabled) {
    if (i < 0 || i >= g_display_count) return -1;
    return set_enabled_for_display(g_displays[i].display_id, enabled);
}

__attribute__((visibility("default")))
int32_t display_bridge_set_enabled_by_id(int32_t did, int32_t enabled) {
    if (did <= 0) return -1;
    return set_enabled_for_display((uint32_t)did, enabled);
}

__attribute__((visibility("default")))
int32_t display_bridge_offline_builtin_id(void) {
    for (int i = 0; i < g_display_count; i++) {
        if (g_displays[i].builtin && !g_displays[i].online) return (int32_t)g_displays[i].display_id;
    }
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_owned_count(void) { return g_owned_count; }

__attribute__((visibility("default")))
int32_t display_bridge_owned_uuid_len(int32_t ix) {
    if (ix < 0 || ix >= g_owned_count) return 0;
    return (int32_t)strlen(g_owned_uuids[ix]);
}

__attribute__((visibility("default")))
int32_t display_bridge_owned_uuid_byte(int32_t ix, int32_t off) {
    if (ix < 0 || ix >= g_owned_count) return -1;
    size_t n = strlen(g_owned_uuids[ix]);
    if (off < 0 || (size_t)off >= n) return -1;
    return (unsigned char)g_owned_uuids[ix][off];
}

__attribute__((visibility("default")))
int32_t display_bridge_owned_registry_id(int32_t ix) {
    if (ix < 0 || ix >= g_owned_count) return 0;
    return g_owned_registry[ix] != 0 ? 1 : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_owned_is_disconnected(int32_t i) {
    if (i < 0 || i >= g_display_count) return 0;
    return owned_index(g_displays[i].uuid) >= 0 ? 1 : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_restore_owned(void) {
    typedef CGError (*SetEnabledFn)(CGDisplayConfigRef, uint32_t, bool);
    SetEnabledFn set_enabled = NULL;
    void *sym = NULL;
    sky_light_symbol("SLSConfigureDisplayEnabled", &sym);
    if (!sym) sky_light_symbol("CGSConfigureDisplayEnabled", &sym);
    if (!sym) return -1;
    set_enabled = (SetEnabledFn)sym;
    int restored = 0;
    for (int k = g_owned_count - 1; k >= 0; k--) {
        uint32_t did = g_owned_ids[k];
        CGDisplayConfigRef config = NULL;
        if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess || !config) continue;
        CGError changed = set_enabled(config, did, true);
        if (changed != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(config);
            continue;
        }
        if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) != kCGErrorSuccess) continue;
        remove_owned_at(k);
        restored++;
    }
    return restored;
}

__attribute__((visibility("default")))
int32_t display_bridge_lid_closed(void) {
    io_service_t root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (!root) return -1;
    int result = -1;
    CFTypeRef value = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) result = CFBooleanGetValue((CFBooleanRef)value) ? 1 : 0;
        CFRelease(value);
    }
    IOObjectRelease(root);
    return result;
}

__attribute__((visibility("default")))
int32_t display_bridge_active_external_count(void) {
    int n = 0;
    uint32_t active = 0;
    CGDirectDisplayID active_ids[MAX_DISPLAYS];
    if (CGGetActiveDisplayList(MAX_DISPLAYS, active_ids, &active) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < active && i < MAX_DISPLAYS; i++) {
        if (CGDisplayIsBuiltin(active_ids[i]) != 1 && !display_is_virtual_id(active_ids[i])) n++;
    }
    return n;
}

__attribute__((visibility("default")))
int32_t display_bridge_active_builtin_count(void) {
    int n = 0;
    uint32_t active = 0;
    CGDirectDisplayID active_ids[MAX_DISPLAYS];
    if (CGGetActiveDisplayList(MAX_DISPLAYS, active_ids, &active) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < active && i < MAX_DISPLAYS; i++) {
        if (CGDisplayIsBuiltin(active_ids[i]) == 1) n++;
    }
    return n;
}

static int any_display_asleep(void) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    uint32_t count = 0;
    private_display_list(ids, &count);
    for (uint32_t i = 0; i < count && i < MAX_DISPLAYS; i++) {
        if (CGDisplayIsAsleep(ids[i]) == 1) return 1;
    }
    CGDirectDisplayID online[MAX_DISPLAYS];
    uint32_t online_count = 0;
    if (CGGetOnlineDisplayList(MAX_DISPLAYS, online, &online_count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < online_count && i < MAX_DISPLAYS; i++) {
            if (CGDisplayIsAsleep(online[i]) == 1) return 1;
        }
    }
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_recovery_sleeping(void) {
    if (g_session_asleep || g_session_inactive) return 1;
    return any_display_asleep() ? 1 : 0;
}

static uint64_t internal_framebuffer_entry_id(void) {
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &iterator) != KERN_SUCCESS) return 0;
    int count = 0, internal = 0;
    uint64_t found = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != 0) {
        count++;
        if (count > 64) { IOObjectRelease(service); break; }
        int is_internal = 0;
        CFTypeRef marker = IORegistryEntryCreateCFProperty(service, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
        if (marker) {
            NSString *s = CFBridgingRelease(marker);
            if ([s isKindOfClass:[NSString class]]) {
                NSString *first = [[s componentsSeparatedByString:@","] firstObject];
                is_internal = [first isEqualToString:@"disp0"] && IOObjectConformsTo(service, "IOMobileFramebuffer") == 1;
            }
        }
        if (is_internal) {
            uint64_t eid = 0;
            if (IORegistryEntryGetRegistryEntryID(service, &eid) == KERN_SUCCESS) found = eid;
            internal++;
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    if (count > 64 || internal != 1 || found == 0 || found == UINT64_MAX) return 0;
    return found;
}

static int wake_builtin_by_display_id(uint32_t did) {
    if (display_bridge_lid_closed() != 0) return -3;
    uint64_t entry = 0;
    int ix = find_display_by_id(did);
    if (ix >= 0 && g_displays[ix].wake_registry_id != 0 && g_displays[ix].wake_registry_id != UINT64_MAX) {
        entry = g_displays[ix].wake_registry_id;
    }
    if (entry == 0) entry = internal_framebuffer_entry_id();
    if (entry == 0) return -2;
    char entry_buf[32];
    snprintf(entry_buf, sizeof(entry_buf), "%llu", (unsigned long long)entry);
    const char *exe = [[[NSProcessInfo processInfo] arguments][0] UTF8String];
    if (!exe) return -4;
    const char *args[2] = { "--wake-built-in-panel", entry_buf };
    char out[256];
    int code = -1;
    int rc = run_process(exe, args, 2, out, sizeof(out), &code, 3500);
    if (rc != 0) return -5;
    if (code == 0 && strstr(out, "request accepted")) return 0;
    return code == 0 ? -6 : code;
}

__attribute__((visibility("default")))
int32_t display_bridge_wake_builtin(int32_t i) {
    if (i < 0 || i >= g_display_count) return -1;
    BridgeDisplay *d = &g_displays[i];
    if (!d->builtin) return -2;
    return wake_builtin_by_display_id(d->display_id);
}

__attribute__((visibility("default")))
int32_t display_bridge_wake_builtin_by_id(int32_t did) {
    if (did <= 0) return -1;
    return wake_builtin_by_display_id((uint32_t)did);
}

__attribute__((visibility("default")))
int32_t display_bridge_enable_display_waking(int32_t did, int32_t builtin) {
    if (did <= 0) return -1;
    if (builtin) {
        if (display_bridge_lid_closed() == 1) return -3;
        int wrc = wake_builtin_by_display_id((uint32_t)did);
        if (wrc == -3) return -3;
        usleep(700000);
    }
    int rc = set_enabled_for_display((uint32_t)did, 1);
    if (rc != 0 && builtin) {
        usleep(500000);
        rc = set_enabled_for_display((uint32_t)did, 1);
    }
    return rc;
}

__attribute__((visibility("default")))
int32_t display_bridge_auto_recovery_last_wake(void) { return g_last_auto_wake_rc; }

__attribute__((visibility("default")))
int32_t display_bridge_auto_recovery_last_cg_error(void) { return g_last_auto_cg_error; }

__attribute__((visibility("default")))
int32_t display_bridge_auto_recovery_last_user_activity(void) { return g_last_auto_user_activity_rc; }

/// One automatic recovery attempt: declare user activity, wake the captured
/// internal panel, then run one SkyLight enable transaction. Returns 0 on
/// accepted transaction, the raw CGError (for example 1014) on rejection, or
/// a negative code. Display sleep must wake normally and is never overridden.
__attribute__((visibility("default")))
int32_t display_bridge_auto_recovery_step(int32_t did, int32_t builtin) {
    g_last_auto_wake_rc = 0;
    g_last_auto_cg_error = 0;
    g_last_auto_user_activity_rc = 0;
    if (did <= 0) return -1;
    if (display_bridge_lid_closed() != 0) return -3;
    if (display_bridge_recovery_sleeping() != 0) return -4;
    int32_t wake_rc = 0;
    if (builtin) {
        IOPMAssertionID user_activity_id = 0;
        IOReturn user_activity = IOPMAssertionDeclareUserActivity(
            CFSTR("Display Mini: restore built-in display"), kIOPMUserActiveLocal, &user_activity_id);
        g_last_auto_user_activity_rc = (int32_t)user_activity;
        wake_rc = wake_builtin_by_display_id((uint32_t)did);
        g_last_auto_wake_rc = wake_rc;
        if (wake_rc == -3) return -3;
        usleep(250000);
    }
    int32_t stage = 0;
    int32_t cg_error = 0;
    int32_t rc = set_enabled_for_display_ex((uint32_t)did, 1, &stage, &cg_error);
    g_last_auto_cg_error = cg_error;
    if (rc == 0) return 0;
    if (rc > 0) return rc;
    if (builtin && wake_rc != 0) {
        int32_t magnitude = wake_rc < 0 ? -wake_rc : wake_rc;
        return -200 - magnitude;
    }
    return rc;
}

// ---------------------------------------------------------------------------
// Editable global shortcuts (Carbon)
// ---------------------------------------------------------------------------

static UInt32 carbon_mods(int32_t bits) {
    UInt32 mods = 0;
    if (bits & 1) mods |= controlKey;
    if (bits & 2) mods |= optionKey;
    if (bits & 4) mods |= shiftKey;
    if (bits & 8) mods |= cmdKey;
    return mods;
}

__attribute__((visibility("default")))
int32_t display_bridge_shortcut_reset(void) {
    for (int i = 0; i < 16; i++) {
        if (g_hotkey_used[i] && g_hotkey_refs[i]) UnregisterEventHotKey(g_hotkey_refs[i]);
        g_hotkey_refs[i] = NULL;
        g_hotkey_used[i] = 0;
    }
    g_hotkey_head = 0;
    g_hotkey_tail = 0;
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_shortcut_register(int32_t action_id, int32_t key_code, int32_t mod_bits) {
    if (action_id < 1 || action_id > 9) return paramErr;
    ensure_hotkey_handler();
    int slot = -1;
    for (int i = 0; i < 16; i++) {
        if (g_hotkey_used[i] && g_hotkey_refs[i]) {
            EventHotKeyID existing;
            // Unregister by action id if re-registering; keep slots simple by scanning prior array index.
        }
        if (!g_hotkey_used[i] && slot < 0) slot = i;
        if (i == action_id && g_hotkey_used[i] && g_hotkey_refs[i]) {
            UnregisterEventHotKey(g_hotkey_refs[i]);
            g_hotkey_refs[i] = NULL;
            g_hotkey_used[i] = 0;
            slot = i;
        }
    }
    if (slot < 0) slot = action_id;
    EventHotKeyID hotkey_id = { .signature = 'DMIB', .id = (UInt32)action_id };
    EventHotKeyRef ref = NULL;
    OSStatus status = RegisterEventHotKey((UInt32)key_code, carbon_mods(mod_bits), hotkey_id,
                                          GetApplicationEventTarget(), 0, &ref);
    if (status == noErr && ref) {
        g_hotkey_refs[slot] = ref;
        g_hotkey_used[slot] = 1;
        return 0;
    }
    return status == noErr ? eventNotHandledErr : (int32_t)status;
}

__attribute__((visibility("default")))
int32_t display_bridge_shortcut_poll(void) {
    for (;;) {
        if (g_hotkey_head == g_hotkey_tail) return 0;
        int32_t id = g_hotkey_queue[g_hotkey_head];
        g_hotkey_head = (g_hotkey_head + 1) % 64;
        if (id >= 1 && id <= 9) return id;
    }
}

// ---------------------------------------------------------------------------
// Keep Displays Awake (IOKit power assertion)
// ---------------------------------------------------------------------------

__attribute__((visibility("default")))
int32_t display_bridge_keep_awake_start(int32_t seconds) {
    if (seconds <= 0) return kIOReturnBadArgument;
    if (g_awake_active) {
        IOPMAssertionRelease(g_awake_assertion);
        g_awake_active = 0;
        g_awake_assertion = 0;
    }
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
                                                             &kCFTypeDictionaryKeyCallBacks,
                                                             &kCFTypeDictionaryValueCallBacks);
    if (!props) return kIOReturnNoMemory;
    CFDictionarySetValue(props, kIOPMAssertionTypeKey, kIOPMAssertionTypePreventUserIdleDisplaySleep);
    CFStringRef name = CFSTR("Display Mini: Keep Displays Awake");
    CFDictionarySetValue(props, kIOPMAssertionNameKey, name);
    int level = kIOPMAssertionLevelOn;
    CFNumberRef level_ref = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &level);
    if (level_ref) {
        CFDictionarySetValue(props, kIOPMAssertionLevelKey, level_ref);
        CFRelease(level_ref);
    }
    CFNumberRef timeout = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &seconds);
    if (timeout) {
        CFDictionarySetValue(props, kIOPMAssertionTimeoutKey, timeout);
        CFRelease(timeout);
    }
    CFDictionarySetValue(props, kIOPMAssertionTimeoutActionKey, kIOPMAssertionTimeoutActionRelease);
    IOPMAssertionID assertion = 0;
    IOReturn status = IOPMAssertionCreateWithProperties(props, &assertion);
    CFRelease(props);
    if (status != kIOReturnSuccess) return (int32_t)status;
    g_awake_assertion = assertion;
    g_awake_active = 1;
    return 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_keep_awake_stop(void) {
    if (!g_awake_active) return 0;
    IOReturn status = IOPMAssertionRelease(g_awake_assertion);
    if (status != kIOReturnSuccess && status != kIOReturnNotFound) return (int32_t)status;
    g_awake_active = 0;
    g_awake_assertion = 0;
    return 0;
}

// ---------------------------------------------------------------------------
// Native AppKit menu-bar shell: NSStatusItem + NSPopover (replaces pkg/ui)
// ---------------------------------------------------------------------------

enum {
    DBActTab = 1,
    DBActSelectDisplay = 2,
    DBActBrightness = 3,
    DBActVolume = 4,
    DBActContrast = 5,
    DBActMute = 6,
    DBActToggleForceSoftware = 7,
    DBActToggleSlowTiming = 8,
    DBActToggleFavorite = 9,
    DBActToggleConnected = 10,
    DBActRestoreDisplays = 11,
    DBActDetectDDC = 12,
    DBActDetectAdvanced = 13,
    DBActSwitchInput = 14,
    DBActApplyMode = 15,
    DBActKeepResolution = 16,
    DBActRevertResolution = 17,
    DBActRefresh = 18,
    DBActSavePreset = 19,
    DBActDeletePreset = 20,
    DBActApplyPreset = 21,
    DBActRenamePreset = 22,
    DBActToggleLinkedBrightness = 23,
    DBActLinkMode = 24,
    DBActToggleLinkMember = 25,
    DBActSaveSchedule = 26,
    DBActToggleSchedule = 27,
    DBActDeleteSchedule = 28,
    DBActToggleShortcuts = 29,
    DBActSaveShortcut = 30,
    DBActResetShortcuts = 31,
    DBActRenameDisplay = 32,
    DBActKeepAwake = 33,
    DBActKeepAwakeStop = 34,
    DBActDismissMessage = 35,
    DBActApplySize = 36,
    DBActSetFavorite = 37,
    DBActDetectDDC2 = 38,
    DBActRemoveSavedFavorite = 39,
    DBActQuit = 100,
};

static int g_pending_action = 0;
static int g_pending_index = 0;
static int g_pending_arg = 0;
static int g_pending_flag = 0;
static int g_pending_extra = 0;
static double g_pending_value = 0.0;
static NSString *g_pending_text = nil;
static BOOL g_ui_ready = NO;
static BOOL g_ui_finished = NO;

static double db_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static void db_queue_action(int action, int index, int arg, int flag, int extra, double value, NSString *text) {
    g_pending_action = action;
    g_pending_index = index;
    g_pending_arg = arg;
    g_pending_flag = flag;
    g_pending_extra = extra;
    g_pending_value = value;
    g_pending_text = text ? [text copy] : nil;
}

static void db_queue_action_simple(int action) {
    db_queue_action(action, 0, 0, 0, 0, 0.0, nil);
}

// Custom compact slider (mirrors the original Swift CompactSlider, without NSSlider modal tracking).
@interface DBSlider : NSControl
@property (nonatomic) double minValue;
@property (nonatomic) double maxValue;
@property (nonatomic, copy) NSString *controlKey;
@property (nonatomic, copy) NSString *controlLabel;
@end

@implementation DBSlider {
    double _value;
    BOOL _dragging;
    BOOL _continuous;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        _minValue = 0.0;
        _maxValue = 1.0;
        _value = 0.0;
        _continuous = YES;
    }
    return self;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isFlipped { return YES; }
- (BOOL)isContinuous { return _continuous; }
- (void)setContinuous:(BOOL)c { _continuous = c; }
- (void)setMinValue:(double)v { _minValue = v; [self setNeedsDisplay:YES]; }
- (void)setMaxValue:(double)v { _maxValue = v; [self setNeedsDisplay:YES]; }
- (void)setDoubleValue:(double)v {
    double clamped = v;
    if (clamped < _minValue) clamped = _minValue;
    if (clamped > _maxValue) clamped = _maxValue;
    if (clamped != _value) {
        _value = clamped;
        [self setNeedsDisplay:YES];
    }
}
- (double)doubleValue { return _value; }
- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    [self setNeedsDisplay:YES];
}
- (BOOL)dragging { return _dragging; }

- (double)fraction {
    if (_maxValue <= _minValue) return 0.0;
    double f = (_value - _minValue) / (_maxValue - _minValue);
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;
    return f;
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat knobR = 9.0;
    CGFloat trackH = 5.0;
    NSRect track = NSMakeRect(knobR, (h - trackH) / 2.0, MAX(1.0, w - knobR * 2.0), trackH);
    BOOL on = self.enabled;
    [[NSColor.labelColor colorWithAlphaComponent:(on ? 0.22 : 0.10)] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:trackH / 2.0 yRadius:trackH / 2.0] fill];
    double f = [self fraction];
    NSRect fill = track;
    fill.size.width = track.size.width * f;
    if (fill.size.width > 0.5) {
        [[NSColor.labelColor colorWithAlphaComponent:(on ? 0.95 : 0.30)] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:trackH / 2.0 yRadius:trackH / 2.0] fill];
    }
    NSRect knob = NSMakeRect(knobR + track.size.width * f - knobR, (h - knobR * 2.0) / 2.0, knobR * 2.0, knobR * 2.0);
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [[NSColor blackColor] colorWithAlphaComponent:0.2];
    shadow.shadowBlurRadius = 2.0;
    shadow.shadowOffset = NSMakeSize(0, -1);
    [shadow set];
    [[NSColor.whiteColor colorWithAlphaComponent:(on ? 0.95 : 0.40)] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:knob] fill];
    [NSGraphicsContext restoreGraphicsState];
}

- (void)updateFromEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat knobR = 9.0;
    CGFloat usable = self.bounds.size.width - knobR * 2.0;
    double f = usable > 1.0 ? (p.x - knobR) / usable : 0.0;
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;
    [self setDoubleValue:_minValue + f * (_maxValue - _minValue)];
    [self sendAction:self.action to:self.target];
}

- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) return;
    _dragging = YES;
    [self updateFromEvent:event];
    if (!_continuous) return;
}

- (void)mouseDragged:(NSEvent *)event {
    if (!self.enabled || !_dragging) return;
    [self updateFromEvent:event];
}

- (void)mouseUp:(NSEvent *)event {
    if (!self.enabled) return;
    if (_dragging) {
        [self updateFromEvent:event];
        _dragging = NO;
        if (!_continuous) {
            [self sendAction:self.action to:self.target];
        }
    }
}

- (void)keyDown:(NSEvent *)event {
    if (!self.enabled) return;
    unichar ch = [event.charactersIgnoringModifiers length] > 0 ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    double step = (_maxValue - _minValue) / 20.0;
    if (ch == NSLeftArrowFunctionKey) [self setDoubleValue:_value - step];
    else if (ch == NSRightArrowFunctionKey) [self setDoubleValue:_value + step];
    else { [super keyDown:event]; return; }
    [self sendAction:self.action to:self.target];
}
@end

@interface DBFlippedView : NSView
@end
@implementation DBFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface DBBoxView : NSView
@end
@implementation DBBoxView
- (BOOL)isFlipped { return YES; }
@end

static NSTextField *DBLabel(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:text ?: @""];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color ?: [NSColor labelColor];
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    l.maximumNumberOfLines = 1;
    l.selectable = NO;
    return l;
}

static NSTextField *DBWrapLabel(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color, CGFloat width) {
    NSTextField *l = [NSTextField wrappingLabelWithString:text ?: @""];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color ?: [NSColor secondaryLabelColor];
    l.selectable = NO;
    l.preferredMaxLayoutWidth = width;
    [l.widthAnchor constraintLessThanOrEqualToConstant:width + 0.5].active = YES;
    return l;
}

static NSView *DBSpacer(void) {
    NSView *v = [[NSView alloc] init];
    [v setContentHuggingPriority:1.0 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [v setContentCompressionResistancePriority:1.0 forOrientation:NSLayoutConstraintOrientationHorizontal];
    return v;
}

static NSStackView *DBVStack(NSArray<NSView *> *views, CGFloat spacing) {
    NSStackView *s = [[NSStackView alloc] init];
    s.orientation = NSUserInterfaceLayoutOrientationVertical;
    s.alignment = NSLayoutAttributeLeading;
    s.spacing = spacing;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView *v in views) {
        if (v) [s addArrangedSubview:v];
    }
    return s;
}

static NSStackView *DBHStack(NSArray<NSView *> *views, CGFloat spacing) {
    NSStackView *s = [[NSStackView alloc] init];
    s.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    s.alignment = NSLayoutAttributeCenterY;
    s.spacing = spacing;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView *v in views) {
        if (v) [s addArrangedSubview:v];
    }
    return s;
}

static NSButton *DBTextButton(NSString *title, id target, SEL action, BOOL primary, BOOL small) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.controlSize = small ? NSControlSizeSmall : NSControlSizeRegular;
    b.bezelStyle = NSBezelStyleRounded;
    b.font = [NSFont systemFontOfSize:small ? 11.0 : 12.0];
    if (primary) {
        b.bezelColor = [NSColor controlAccentColor];
        b.contentTintColor = [NSColor whiteColor];
    }
    return b;
}

static NSButton *DBIconButton(NSString *symbol, NSString *tooltip, id target, SEL action) {
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tooltip];
    NSButton *b = [[NSButton alloc] init];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.bordered = NO;
    b.image = img;
    b.imageScaling = NSImageScaleProportionallyDown;
    b.contentTintColor = [NSColor secondaryLabelColor];
    b.toolTip = tooltip;
    b.target = target;
    b.action = action;
    [b.widthAnchor constraintEqualToConstant:24].active = YES;
    [b.heightAnchor constraintEqualToConstant:24].active = YES;
    return b;
}

static id DBSwitchButton(BOOL on, id target, SEL action, NSString *key) {
    NSSwitch *sw = [[NSSwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    sw.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    sw.target = target;
    sw.action = action;
    sw.controlSize = NSControlSizeMini;
    (void)key;
    return sw;
}

static NSImageView *DBImageView(NSString *symbol, CGFloat size, NSColor *color) {
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    img = [img imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]];
    NSImageView *iv = [[NSImageView alloc] init];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.image = img;
    iv.contentTintColor = color ?: [NSColor labelColor];
    [iv.widthAnchor constraintEqualToConstant:size + 5.0].active = YES;
    [iv.heightAnchor constraintEqualToConstant:size + 5.0].active = YES;
    return iv;
}

static NSView *DBCard(NSStackView *content, CGFloat width, CGFloat radius, CGFloat alpha) {
    DBBoxView *box = [[DBBoxView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.wantsLayer = YES;
    box.layer.cornerRadius = radius;
    box.layer.backgroundColor = [[NSColor labelColor] colorWithAlphaComponent:alpha].CGColor;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [box.widthAnchor constraintEqualToConstant:width],
        [content.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [content.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
        [content.topAnchor constraintEqualToAnchor:box.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-12],
    ]];
    return box;
}

static NSView *DBInset(NSView *child, CGFloat h, CGFloat v) {
    DBBoxView *box = [[DBBoxView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    child.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:child];
    [NSLayoutConstraint activateConstraints:@[
        [child.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:h],
        [child.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-h],
        [child.topAnchor constraintEqualToAnchor:box.topAnchor constant:v],
        [child.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-v],
    ]];
    return box;
}

static NSView *DBSeparator(void) {
    NSBox *b = [[NSBox alloc] init];
    b.boxType = NSBoxSeparator;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

static NSString *DBSymbolForDisplay(NSDictionary *d) {
    return [[d objectForKey:@"builtin"] boolValue] ? @"laptopcomputer" : @"display";
}

@interface DBPopoverController : NSObject <NSPopoverDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) NSViewController *contentController;
@property (nonatomic, strong) NSDictionary *snap;
@property (nonatomic, copy) NSString *openPanel;
@property (nonatomic, copy) NSString *panelUUID;
@property (nonatomic) NSInteger panelIndex;
@property (nonatomic) NSInteger renamePresetIndex;
@property (nonatomic) NSInteger shortcutEditIndex;
@property (nonatomic) NSInteger shortcutKeyCode;
@property (nonatomic) NSInteger shortcutMods;
@property (nonatomic, copy) NSString *structureKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSControl *> *keyed;
@property (nonatomic, assign) BOOL rebuilding;
@property (nonatomic, strong) NSStackView *rootStack;
@property (nonatomic, strong) NSView *rootView;
@property (nonatomic, copy) NSString *qaPanel;
@property (nonatomic) BOOL qaPanelApplied;
@property (nonatomic) BOOL qaCaptured;
@property (nonatomic) BOOL qaCaptureScheduled;
@property (nonatomic) double qaShownAtMs;
@end

@interface DBPopoverController (Panels)
- (NSView *)buildRootForWidth:(CGFloat)width height:(CGFloat *)outHeight;
@end

@implementation DBPopoverController

- (instancetype)init {
    self = [super init];
    if (self) {
        _keyed = [NSMutableDictionary dictionary];
        _renamePresetIndex = -1;
        _shortcutEditIndex = -1;
        _panelIndex = -1;
        const char *qp = getenv("DM_QA_PANEL");
        _qaPanel = qp ? [NSString stringWithUTF8String:qp] : nil;
    }
    return self;
}

- (NSDictionary *)displayForUUID:(NSString *)uuid {
    for (NSDictionary *d in [self.snap objectForKey:@"displays"]) {
        if ([[d objectForKey:@"uuid"] isEqualToString:uuid ?: @""]) return d;
    }
    return nil;
}

- (NSInteger)displayIndexForUUID:(NSString *)uuid {
    NSInteger i = 0;
    for (NSDictionary *d in [self.snap objectForKey:@"displays"]) {
        if ([[d objectForKey:@"uuid"] isEqualToString:uuid ?: @""]) return i;
        i++;
    }
    return -1;
}

- (void)registerControl:(NSControl *)control key:(NSString *)key {
    if (key.length > 0) [self.keyed setObject:control forKey:key];
}

- (NSString *)computeStructureKey {
    if (!self.snap) return @"none";
    NSMutableString *k = [NSMutableString string];
    [k appendFormat:@"p=%@|u=%@|i=%ld|tab=%@|status=%d|rp=%ld|se=%ld|sk=%ld|sm=%ld|",
        self.openPanel ?: @"main", self.panelUUID ?: @"", (long)self.panelIndex,
        [self.snap objectForKey:@"tab"], [[self.snap objectForKey:@"status"] length] > 0 ? 1 : 0,
        (long)self.renamePresetIndex, (long)self.shortcutEditIndex, (long)self.shortcutKeyCode, (long)self.shortcutMods];
    for (NSDictionary *d in [self.snap objectForKey:@"displays"]) {
        [k appendFormat:@"D:%@:%d:%d:%d:%d:%d:%d:%d:%d:%d:%lu:%lu:%lu:%lu:%d:%d:%d:%d:%d:%d;",
            [d objectForKey:@"uuid"] ?: @"",
            [[d objectForKey:@"connected"] boolValue], [[d objectForKey:@"builtin"] boolValue],
            [[d objectForKey:@"force_software"] boolValue], [[d objectForKey:@"slow_timing"] boolValue],
            [[d objectForKey:@"volume_supported"] boolValue], [[d objectForKey:@"ddc_ok"] boolValue],
            [[d objectForKey:@"advanced_ok"] boolValue], [[d objectForKey:@"contrast_supported"] boolValue],
            [[d objectForKey:@"input_probed"] boolValue],
            (unsigned long)[[d objectForKey:@"modes"] count], (unsigned long)[[d objectForKey:@"fav_modes"] count],
            (unsigned long)[[d objectForKey:@"favorites"] count], (unsigned long)[[d objectForKey:@"sizes"] count],
            [[d objectForKey:@"favorite_current"] boolValue], [[d objectForKey:@"can_disconnect"] boolValue],
            [[d objectForKey:@"owned_disconnected"] boolValue],
            [[d objectForKey:@"input_current"] intValue],
            [(NSString *)[d objectForKey:@"name"] hash] != 0 ? 1 : 0, [[d objectForKey:@"error"] length] > 0 ? 1 : 0];
    }
    [k appendFormat:@"P:%lu:", (unsigned long)[[self.snap objectForKey:@"presets"] count]];
    for (NSDictionary *p in [self.snap objectForKey:@"presets"]) [k appendFormat:@"%@;", [p objectForKey:@"name"] ?: @""];
    [k appendFormat:@"S:%lu:", (unsigned long)[[self.snap objectForKey:@"schedules"] count]];
    for (NSDictionary *s in [self.snap objectForKey:@"schedules"]) [k appendFormat:@"%@:%d:%d;", [s objectForKey:@"summary"] ?: @"", [[s objectForKey:@"enabled"] boolValue], [[s objectForKey:@"missing"] boolValue]];
    [k appendFormat:@"K:%d:%d:%d:%lu:", [[self.snap objectForKey:@"shortcuts_enabled"] boolValue], [[self.snap objectForKey:@"link_enabled"] boolValue], [[self.snap objectForKey:@"link_mode"] intValue], (unsigned long)[[self.snap objectForKey:@"link_members"] count]];
    [k appendFormat:@"R:%d:%u:%d:%d:", [[self.snap objectForKey:@"resolution_active"] boolValue], [[self.snap objectForKey:@"resolution_seconds"] unsignedIntValue], [[self.snap objectForKey:@"unresolved_recovery"] boolValue], [[self.snap objectForKey:@"keep_awake_active"] boolValue]];
    [k appendFormat:@"T:%d;", [[self.snap objectForKey:@"tab"] intValue]];
    for (NSDictionary *d in [self.snap objectForKey:@"displays"]) {
        [k appendFormat:@"C:%@;", [d objectForKey:@"current_mode_label"] ?: @""];
    }
    return k;
}

- (void)applySnapshotData:(NSData *)data {
    if (!data || data.length == 0) return;
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    self.snap = (NSDictionary *)obj;
    if (self.qaPanel.length > 0 && !self.qaPanelApplied) {
        self.qaPanelApplied = YES;
        NSArray<NSString *> *bits = [self.qaPanel componentsSeparatedByString:@":"];
        NSString *kind = bits.count > 0 ? bits[0] : @"";
        if ([kind isEqualToString:@"presets"] || [kind isEqualToString:@"shortcuts"]) {
            self.openPanel = kind;
        } else if ([kind isEqualToString:@"schedule"]) {
            self.openPanel = @"schedule";
            self.panelIndex = bits.count > 1 && ![bits[1] isEqualToString:@"new"] ? [bits[1] integerValue] : -1;
        } else if (([kind isEqualToString:@"settings"] || [kind isEqualToString:@"ddc"]) && bits.count > 1) {
            NSInteger ix = [bits[1] integerValue];
            NSArray *ds = [self.snap objectForKey:@"displays"] ?: @[];
            if (ix >= 0 && ix < (NSInteger)ds.count) {
                self.openPanel = kind;
                self.panelIndex = ix;
                self.panelUUID = [ds[ix] objectForKey:@"uuid"];
            }
        }
    }
    if (!self.openPanel && self.panelUUID.length == 0) {
        // keep any open local panel; if settings/ddc refers to a vanished display, go back
        if ([self.openPanel hasPrefix:@"settings"] || [self.openPanel hasPrefix:@"ddc"]) {
            if (![self displayForUUID:self.panelUUID]) {
                self.openPanel = nil;
                self.panelUUID = nil;
            }
        }
    }
    if ([self.openPanel isEqualToString:@"schedule"]) {
        NSArray *presets = [self.snap objectForKey:@"presets"];
        if ([presets count] == 0) { self.openPanel = nil; self.panelIndex = -1; }
    }
    NSString *newKey = [self computeStructureKey];
    if (self.rootView == nil || ![newKey isEqualToString:self.structureKey ?: @""]) {
        self.structureKey = newKey;
        [self rebuild];
    } else {
        [self refreshValues];
    }
    if (!self.qaCaptured && !self.qaCaptureScheduled && getenv("DM_QA_SCREENSHOT")) {
        self.qaCaptureScheduled = YES;
        __weak DBPopoverController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            DBPopoverController *strongSelf = weakSelf;
            if (strongSelf) [strongSelf qaCaptureNow];
        });
    }
}

- (void)qaCaptureNow {
    self.qaCaptureScheduled = NO;
    const char *cpath = getenv("DM_QA_SCREENSHOT");
    if (!cpath || !self.popover.isShown) return;
    NSView *view = self.rootView;
    if (!view) return;
    [view layoutSubtreeIfNeeded];
    NSRect b = view.bounds;
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:b];
    NSData *png = nil;
    if (rep) {
        [view cacheDisplayInRect:b toBitmapImageRep:rep];
        png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    }
    if (png) [png writeToFile:[NSString stringWithUTF8String:cpath] atomically:YES];
    if (png && png.length > 0) self.qaCaptured = YES;
}

- (void)rebuild {
    if (!self.snap) return;
    if (self.rebuilding) return;
    self.rebuilding = YES;
    [self.keyed removeAllObjects];
    CGFloat width = 300.0;
    if ([self.openPanel isEqualToString:@"presets"] || [self.openPanel isEqualToString:@"shortcuts"]) width = 380.0;
    else if ([self.openPanel isEqualToString:@"settings"]) width = 360.0;
    else if ([self.openPanel isEqualToString:@"ddc"]) width = 340.0;
    else if ([self.openPanel isEqualToString:@"schedule"]) width = 290.0;
    CGFloat height = 300.0;
    NSView *root = [self buildRootForWidth:width height:&height];
    if (!root) { self.rebuilding = NO; return; }
    root.frame = NSMakeRect(0, 0, width, height);
    root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.rootView = root;
    if (!self.contentController) self.contentController = [[NSViewController alloc] init];
    self.contentController.view = root;
    self.popover.contentViewController = self.contentController;
    self.popover.contentSize = NSMakeSize(width, height);
    [root layoutSubtreeIfNeeded];
    self.structureKey = [self computeStructureKey];
    self.rebuilding = NO;
}

- (void)refreshValues {
    // Update value-bearing controls in place (used during slider drags and countdown ticks).
    for (NSString *key in self.keyed) {
        NSControl *c = self.keyed[key];
        if ([key hasPrefix:@"bright:"]) {
            NSInteger ix = [[key substringFromIndex:7] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) [(DBSlider *)c setDoubleValue:[[displays[ix] objectForKey:@"brightness"] doubleValue]];
        } else if ([key hasPrefix:@"vol:"]) {
            NSInteger ix = [[key substringFromIndex:4] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) [(DBSlider *)c setDoubleValue:[[displays[ix] objectForKey:@"volume"] doubleValue]];
        } else if ([key hasPrefix:@"contrast:"]) {
            NSInteger ix = [[key substringFromIndex:9] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) [(DBSlider *)c setDoubleValue:[[displays[ix] objectForKey:@"contrast"] doubleValue]];
        } else if ([key isEqualToString:@"awake:label"]) {
            ((NSTextField *)c).stringValue = [self.snap objectForKey:@"keep_awake_label"] ?: @"";
        } else if ([key isEqualToString:@"status:label"]) {
            ((NSTextField *)c).stringValue = [self.snap objectForKey:@"status"] ?: @"";
        } else if ([key isEqualToString:@"res:countdown"]) {
            NSString *name = [self.snap objectForKey:@"resolution_name"] ?: @"";
            unsigned int sec = [[self.snap objectForKey:@"resolution_seconds"] unsignedIntValue];
            ((NSTextField *)c).stringValue = [NSString stringWithFormat:@"%@ · Reverting in %us", name, sec];
        } else if ([key hasPrefix:@"brightpct:"]) {
            NSInteger ix = [[key substringFromIndex:10] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) ((NSTextField *)c).stringValue = [displays[ix] objectForKey:@"brightness_pct"] ?: @"";
        } else if ([key hasPrefix:@"volpct:"]) {
            NSInteger ix = [[key substringFromIndex:7] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) ((NSTextField *)c).stringValue = [displays[ix] objectForKey:@"volume_pct"] ?: @"";
        } else if ([key hasPrefix:@"contrastpct:"]) {
            NSInteger ix = [[key substringFromIndex:12] integerValue];
            NSArray *displays = [self.snap objectForKey:@"displays"];
            if (ix >= 0 && ix < (NSInteger)[displays count]) ((NSTextField *)c).stringValue = [displays[ix] objectForKey:@"contrast_pct"] ?: @"";
        }
    }
}

- (void)refreshTab:(NSSegmentedControl *)seg {
    NSInteger tab = [seg selectedSegment];
    db_queue_action(DBActTab, (int)tab, 0, 0, 0, 0.0, nil);
}

- (void)segChanged:(id)sender {
    [self refreshTab:(NSSegmentedControl *)sender];
}

- (void)togglePopover:(id)sender {
    (void)sender;
    if (self.popover.isShown) {
        [self.popover performClose:nil];
        return;
    }
    if (!self.snap) return;
    if (!self.rootView) [self rebuild];
    NSStatusBarButton *button = self.statusItem.button;
    if (!button) return;
    [self.popover showRelativeToRect:button.bounds ofView:button preferredEdge:NSMinYEdge];
    [self.popover.contentViewController.view.window makeKeyWindow];
    [NSApp activateIgnoringOtherApps:YES];
    db_queue_action_simple(DBActRefresh);
}

- (void)popoverDidClose:(NSNotification *)notification {
    (void)notification;
}

- (void)openPanelNamed:(NSString *)panel uuid:(NSString *)uuid index:(NSInteger)index {
    self.openPanel = panel;
    self.panelUUID = uuid;
    self.panelIndex = index;
    self.renamePresetIndex = -1;
    self.shortcutEditIndex = -1;
    [self rebuild];
}

- (void)backToMain:(id)sender {
    (void)sender;
    self.openPanel = nil;
    self.panelUUID = nil;
    self.panelIndex = -1;
    self.renamePresetIndex = -1;
    self.shortcutEditIndex = -1;
    [self rebuild];
}

- (void)quitApp:(id)sender {
    (void)sender;
    db_queue_action_simple(DBActQuit);
}

@end

// ---------------------------------------------------------------------------
// Display reconfiguration observers (CGDisplay + AppKit notifications)
// ---------------------------------------------------------------------------

static void dm_note_display_change(const char *source, uint32_t display, uint64_t flags) {
    (void)source;
    g_last_reconfig_display = display;
    g_last_reconfig_flags = flags;
    __sync_add_and_fetch(&g_display_change_generation, 1);
}

static void dm_display_reconfiguration_callback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)userInfo;
    dm_note_display_change("cg-reconfiguration", (uint32_t)display, (uint64_t)flags);
}

static void dm_io_link_changed(void *refcon, io_iterator_t iterator) {
    (void)refcon;
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != 0) {
        IOObjectRelease(service);
    }
    dm_note_display_change("io-display-link", 0u, 0u);
}

static void dm_install_io_link_observers(void) {
    if (g_io_observers_installed) return;
    g_io_notify_port = IONotificationPortCreate(kIOMainPortDefault);
    if (!g_io_notify_port) return;
    CFRunLoopSourceRef source = IONotificationPortGetRunLoopSource(g_io_notify_port);
    if (source) CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
    const char *classes[2] = { "AppleDCPDPTXRemotePortUFP", "AppleATCDPAltModePort" };
    const char *types[2] = { kIOFirstMatchNotification, kIOTerminatedNotification };
    for (int c = 0; c < 2; c++) {
        for (int t = 0; t < 2; t++) {
            if (g_io_notify_count >= 8) break;
            io_iterator_t iterator = 0;
            kern_return_t kr = IOServiceAddMatchingNotification(
                g_io_notify_port, types[t], IOServiceMatching(classes[c]), dm_io_link_changed, NULL, &iterator);
            if (kr == KERN_SUCCESS && iterator) {
                io_service_t service;
                while ((service = IOIteratorNext(iterator)) != 0) IOObjectRelease(service);
                g_io_notify_iters[g_io_notify_count++] = iterator;
            }
        }
    }
    g_io_observers_installed = 1;
}

static void dm_install_workspace_wake_observers(void) {
    if (g_workspace_observers) return;
    g_workspace_observers = [NSMutableArray array];
    NSNotificationCenter *center = [[NSWorkspace sharedWorkspace] notificationCenter];
    void (^add)(NSString *, void (^)(void)) = ^(NSString *name, void (^handler)(void)) {
        id token = [center addObserverForName:name object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            (void)note;
            handler();
        }];
        if (token) [g_workspace_observers addObject:token];
    };
    add(NSWorkspaceWillSleepNotification, ^{ g_session_asleep = 1; dm_note_display_change("will-sleep", 0u, 0u); });
    add(NSWorkspaceDidWakeNotification, ^{ g_session_asleep = 0; dm_note_display_change("did-wake", 0u, 0u); });
    add(NSWorkspaceScreensDidSleepNotification, ^{ dm_note_display_change("screens-sleep", 0u, 0u); });
    add(NSWorkspaceScreensDidWakeNotification, ^{ dm_note_display_change("screens-wake", 0u, 0u); });
    add(NSWorkspaceSessionDidResignActiveNotification, ^{ g_session_inactive = 1; dm_note_display_change("session-inactive", 0u, 0u); });
    add(NSWorkspaceSessionDidBecomeActiveNotification, ^{ g_session_inactive = 0; dm_note_display_change("session-active", 0u, 0u); });
}

static void dm_install_display_change_observers(void) {
    if (!g_reconfig_callback_registered) {
        CGError rc = CGDisplayRegisterReconfigurationCallback(dm_display_reconfiguration_callback, NULL);
        if (rc == kCGErrorSuccess) g_reconfig_callback_registered = 1;
    }
    if (!g_screen_params_observer) {
        g_screen_params_observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSApplicationDidChangeScreenParametersNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        dm_note_display_change("screen-parameters", 0u, 0u);
                    }];
    }
    dm_install_workspace_wake_observers();
    dm_install_io_link_observers();
}

static void dm_remove_display_change_observers(void) {
    if (g_reconfig_callback_registered) {
        CGDisplayRemoveReconfigurationCallback(dm_display_reconfiguration_callback, NULL);
        g_reconfig_callback_registered = 0;
    }
    if (g_screen_params_observer) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_screen_params_observer];
        g_screen_params_observer = nil;
    }
    if (g_workspace_observers) {
        NSNotificationCenter *center = [[NSWorkspace sharedWorkspace] notificationCenter];
        for (id token in g_workspace_observers) [center removeObserver:token];
        [g_workspace_observers removeAllObjects];
        g_workspace_observers = nil;
    }
    for (int i = 0; i < g_io_notify_count; i++) {
        if (g_io_notify_iters[i]) IOObjectRelease(g_io_notify_iters[i]);
        g_io_notify_iters[i] = 0;
    }
    g_io_notify_count = 0;
    if (g_io_notify_port) {
        IONotificationPortDestroy(g_io_notify_port);
        g_io_notify_port = NULL;
    }
    g_io_observers_installed = 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_display_observer_mask(void) {
    return (g_reconfig_callback_registered ? 1 : 0) | (g_screen_params_observer ? 2 : 0)
        | (g_workspace_observers ? 4 : 0) | (g_io_observers_installed ? 8 : 0);
}

__attribute__((visibility("default")))
int64_t display_bridge_display_change_generation(void) {
    return __sync_add_and_fetch(&g_display_change_generation, 0);
}

__attribute__((visibility("default")))
int32_t display_bridge_online_display_count(void) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(MAX_DISPLAYS, ids, &count) != kCGErrorSuccess) return -1;
    if (count > MAX_DISPLAYS) count = MAX_DISPLAYS;
    return (int32_t)count;
}

__attribute__((visibility("default")))
int32_t display_bridge_active_display_count(void) {
    CGDirectDisplayID ids[MAX_DISPLAYS];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(MAX_DISPLAYS, ids, &count) != kCGErrorSuccess) return -1;
    if (count > MAX_DISPLAYS) count = MAX_DISPLAYS;
    return (int32_t)count;
}

// ---------------------------------------------------------------------------
// UI C ABI used by Blood
// ---------------------------------------------------------------------------

static DBPopoverController *g_controller = nil;

__attribute__((visibility("default")))
int32_t display_bridge_ui_init(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        if (g_ui_ready) return 1;
        dm_install_display_change_observers();
        if (!g_activity_token) {
            g_activity_token = [[NSProcessInfo processInfo]
                beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                  reason:@"Display Mini display monitoring and built-in recovery"];
        }
        g_controller = [[DBPopoverController alloc] init];
        g_controller.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
        NSStatusBarButton *button = g_controller.statusItem.button;
        if (!button) return 0;
        NSImage *image = [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:@"Display Mini"];
        if (image) {
            image.template = YES;
            button.image = image;
        } else {
            button.title = @"DM";
        }
        button.toolTip = @"Display Mini";
        button.target = g_controller;
        button.action = @selector(togglePopover:);
        g_controller.popover = [[NSPopover alloc] init];
        g_controller.popover.behavior = NSPopoverBehaviorTransient;
        g_controller.popover.animates = NO;
        g_controller.popover.delegate = g_controller;
        // Minimal app menu so Cmd+Q works while the popover is open.
        NSMenu *mainMenu = [[NSMenu alloc] init];
        NSMenuItem *appItem = [[NSMenuItem alloc] init];
        [mainMenu addItem:appItem];
        NSMenu *appMenu = [[NSMenu alloc] init];
        NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Display Mini" action:@selector(quitApp:) keyEquivalent:@"q"];
        quitItem.target = g_controller;
        [appMenu addItem:quitItem];
        appItem.submenu = appMenu;
        [NSApp setMainMenu:mainMenu];
        [NSApp finishLaunching];
        g_ui_ready = YES;
        g_ui_finished = NO;
        return 1;
    }
}

__attribute__((visibility("default")))
int32_t display_bridge_ui_set_snapshot(const char *json, size_t len) {
    if (!json || len == 0 || !g_controller) return -1;
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:json length:len];
        [g_controller applySnapshotData:data];
        return 0;
    }
}

__attribute__((visibility("default")))
int32_t display_bridge_ui_pump(int32_t timeout_ms) {
    @autoreleasepool {
        if (g_controller && getenv("DM_QA_SCREENSHOT") && !g_controller.popover.isShown && !g_controller.qaCaptured) {
            static double qaOpenAt = 0.0;
            if (qaOpenAt == 0.0) qaOpenAt = db_now_ms();
            if (db_now_ms() - qaOpenAt > 300.0) [g_controller togglePopover:nil];
        }
        if (g_controller && !g_controller.qaCaptured && getenv("DM_QA_SCREENSHOT") && g_controller.popover.isShown && g_controller.qaShownAtMs > 0 && db_now_ms() - g_controller.qaShownAtMs > 1000.0) {
            [g_controller performSelectorOnMainThread:@selector(qaCaptureNow) withObject:nil waitUntilDone:YES];
        }
        BOOL qaMode = getenv("DM_QA_ACTIONS") != NULL || getenv("DM_QA_SCREENSHOT") != NULL;
        double deadline = db_now_ms() + (timeout_ms > 0 ? timeout_ms : 100);
        while (!g_pending_action && g_ui_ready && !g_ui_finished) {
            double remaining = deadline - db_now_ms();
            if (remaining <= 0.0) break;
            NSTimeInterval slice = qaMode ? (remaining > 20.0 ? 0.020 : remaining / 1000.0) : remaining / 1000.0;
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                 untilDate:[NSDate dateWithTimeIntervalSinceNow:slice]
                                                    inMode:NSDefaultRunLoopMode
                                                   dequeue:YES];
            if (event) {
                [NSApp sendEvent:event];
            } else if (qaMode) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, true);
            }
            if (!event && !qaMode) break;
        }
    }
    return g_pending_action ? 1 : 0;
}

__attribute__((visibility("default")))
int64_t display_bridge_ui_time_ms(void) {
    return (int64_t)db_now_ms();
}

__attribute__((visibility("default")))
int32_t display_bridge_pending_action(void) { return g_pending_action; }

__attribute__((visibility("default")))
int32_t display_bridge_pending_index(void) { return g_pending_index; }

__attribute__((visibility("default")))
int32_t display_bridge_pending_arg(void) { return g_pending_arg; }

__attribute__((visibility("default")))
int32_t display_bridge_pending_flag(void) { return g_pending_flag; }

__attribute__((visibility("default")))
int32_t display_bridge_pending_extra(void) { return g_pending_extra; }

__attribute__((visibility("default")))
double display_bridge_pending_value(void) { return g_pending_value; }

__attribute__((visibility("default")))
int32_t display_bridge_pending_text_len(void) {
    return g_pending_text ? (int32_t)g_pending_text.length : 0;
}

__attribute__((visibility("default")))
int32_t display_bridge_pending_text_byte(int32_t off) {
    if (!g_pending_text || off < 0 || off >= (int32_t)g_pending_text.length) return -1;
    return (int32_t)([g_pending_text characterAtIndex:(NSUInteger)off] & 0xff);
}

__attribute__((visibility("default")))
void display_bridge_clear_action(void) {
    g_pending_action = 0;
    g_pending_index = 0;
    g_pending_arg = 0;
    g_pending_flag = 0;
    g_pending_extra = 0;
    g_pending_value = 0.0;
    g_pending_text = nil;
}

__attribute__((visibility("default")))
void display_bridge_ui_finish(void) {
    @autoreleasepool {
        if (g_controller.popover.isShown) [g_controller.popover performClose:nil];
        if (g_controller.statusItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:g_controller.statusItem];
            g_controller.statusItem = nil;
        }
        g_ui_ready = NO;
        g_ui_finished = YES;
    }
}

@implementation DBPopoverController (Panels)

- (NSArray *)displays { return [self.snap objectForKey:@"displays"] ?: @[]; }
- (NSDictionary *)selectedDisplay {
    NSArray *ds = [self displays];
    if (ds.count == 0) return nil;
    return ds[0];
}

// ------------------------------- main --------------------------------------

- (NSView *)buildMainViewWithWidth:(CGFloat)width height:(CGFloat *)outHeight {
    CGFloat contentW = width - 16.0;
    CGFloat maxScroll = [[self.snap objectForKey:@"tab"] integerValue] == 1 ? 600.0 : 520.0;
    NSStackView *docStack = nil;
    if ([[self.snap objectForKey:@"tab"] integerValue] == 1) {
        docStack = [self buildAdvancedContentWidth:contentW];
    } else {
        docStack = [self buildDisplaysContentWidth:contentW];
    }
    [docStack.widthAnchor constraintEqualToConstant:contentW].active = YES;
    [docStack layoutSubtreeIfNeeded];
    CGFloat docH = ceil([docStack fittingSize].height);
    if (docH < 10.0) docH = 10.0;
    CGFloat scrollH = MIN(MAX(docH, 40.0), maxScroll);
    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    DBFlippedView *doc = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, contentW, docH)];
    docStack.translatesAutoresizingMaskIntoConstraints = YES;
    docStack.frame = NSMakeRect(0, 0, contentW, docH);
    [doc addSubview:docStack];
    scroll.documentView = doc;
    [scroll.heightAnchor constraintEqualToConstant:scrollH].active = YES;
    [scroll.widthAnchor constraintEqualToConstant:width].active = YES;
    NSView *scrollBox = DBInset(scroll, 8.0, 0.0);
    [scrollBox.widthAnchor constraintEqualToConstant:width].active = YES;

    NSView *tabBox = [self buildTopTabsWidth:width];

    NSStackView *bottom = [[NSStackView alloc] init];
    bottom.orientation = NSUserInterfaceLayoutOrientationVertical;
    bottom.alignment = NSLayoutAttributeLeading;
    bottom.spacing = 0;
    bottom.translatesAutoresizingMaskIntoConstraints = NO;
    [bottom.widthAnchor constraintEqualToConstant:width].active = YES;

    // Resolution keep/revert bar
    if ([[self.snap objectForKey:@"resolution_active"] boolValue]) {
        CGFloat innerW = width - 20.0;
        NSTextField *head = DBLabel(@"Keep this resolution?", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
        NSString *name = [self.snap objectForKey:@"resolution_name"] ?: @"";
        unsigned int sec = [[self.snap objectForKey:@"resolution_seconds"] unsignedIntValue];
        NSTextField *countdown = DBLabel([NSString stringWithFormat:@"%@ · Reverting in %us", name, sec], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        [self registerControl:countdown key:@"res:countdown"];
        NSButton *revert = DBTextButton(@"Revert", self, @selector(revertResolution:), NO, YES);
        NSButton *keep = DBTextButton(@"Keep", self, @selector(keepResolution:), YES, YES);
        NSStackView *btns = DBHStack(@[revert, DBSpacer(), keep], 8.0);
        [btns.widthAnchor constraintEqualToConstant:innerW].active = YES;
        NSStackView *inner = DBVStack(@[head, countdown, btns], 8.0);
        [inner.widthAnchor constraintEqualToConstant:innerW].active = YES;
        DBBoxView *banner = [[DBBoxView alloc] init];
        banner.translatesAutoresizingMaskIntoConstraints = NO;
        banner.wantsLayer = YES;
        banner.layer.backgroundColor = [[NSColor controlAccentColor] colorWithAlphaComponent:0.10].CGColor;
        [banner addSubview:inner];
        [NSLayoutConstraint activateConstraints:@[
            [banner.widthAnchor constraintEqualToConstant:width],
            [inner.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:10],
            [inner.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-10],
            [inner.topAnchor constraintEqualToAnchor:banner.topAnchor constant:8],
            [inner.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-8],
        ]];
        [bottom addArrangedSubview:banner];
    }

    // Status / message banner
    NSString *status = [self.snap objectForKey:@"status"] ?: @"";
    if (status.length > 0) {
        CGFloat innerW = width - 36.0;
        NSTextField *msg = DBWrapLabel(status, 11.0, NSFontWeightRegular, [NSColor labelColor], innerW);
        [self registerControl:msg key:@"status:label"];
        NSButton *x = DBIconButton(@"xmark.circle.fill", @"Dismiss message", self, @selector(dismissMessage:));
        x.contentTintColor = [NSColor secondaryLabelColor];
        NSStackView *row = DBHStack(@[msg, x], 6.0);
        [row.widthAnchor constraintEqualToConstant:width - 20.0].active = YES;
        DBBoxView *box = [[DBBoxView alloc] init];
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.wantsLayer = YES;
        box.layer.backgroundColor = [[NSColor systemOrangeColor] colorWithAlphaComponent:0.12].CGColor;
        [box addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [box.widthAnchor constraintEqualToConstant:width],
            [row.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:10],
            [row.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-10],
            [row.topAnchor constraintEqualToAnchor:box.topAnchor constant:8],
            [row.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-8],
        ]];
        [bottom addArrangedSubview:box];
    }

    if ([[self.snap objectForKey:@"unresolved_recovery"] boolValue]) {
        NSButton *restore = DBTextButton(@"Restore Displays", self, @selector(restoreDisplays:), NO, YES);
        [bottom addArrangedSubview:DBInset(restore, 12.0, 6.0)];
    }

    // Footer
    [bottom addArrangedSubview:DBSeparator()];
    NSButton *presetsBtn = DBIconButton(@"slider.horizontal.3", @"Brightness and volume presets", self, @selector(openPresets:));
    NSButton *shortcutsBtn = DBIconButton(@"keyboard", @"Keyboard shortcuts", self, @selector(openShortcuts:));
    NSButton *restoreBtn = DBIconButton(@"arrow.uturn.backward", @"Restore displays · ⌃⌥⌘R", self, @selector(restoreDisplays:));
    NSButton *refreshBtn = DBIconButton(@"arrow.clockwise", @"Refresh displays", self, @selector(refreshAction:));
    NSButton *quitBtn = DBIconButton(@"power", @"Quit Display Mini", self, @selector(quitApp:));
    NSTextField *brand = DBLabel(@"Display Mini", 10.0, NSFontWeightMedium, [NSColor secondaryLabelColor]);
    NSStackView *footer = DBHStack(@[brand, DBSpacer(), presetsBtn, shortcutsBtn, restoreBtn, refreshBtn, quitBtn], 10.0);
    [footer.widthAnchor constraintEqualToConstant:width - 28.0].active = YES;
    NSView *footerBox = DBInset(footer, 14.0, 9.0);
    [footerBox.widthAnchor constraintEqualToConstant:width].active = YES;
    [bottom addArrangedSubview:footerBox];

    [bottom layoutSubtreeIfNeeded];
    CGFloat bottomH = ceil([bottom fittingSize].height);

    CGFloat totalH = 44.0 + scrollH + bottomH;
    if (totalH > 730.0) totalH = 730.0;

    NSStackView *rootStack = [[NSStackView alloc] init];
    rootStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    rootStack.alignment = NSLayoutAttributeCenterX;
    rootStack.spacing = 0.0;
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    [rootStack addArrangedSubview:tabBox];
    [rootStack addArrangedSubview:scrollBox];
    [rootStack addArrangedSubview:bottom];
    self.rootStack = rootStack;
    if (self.rootView && [self.rootView isKindOfClass:[NSVisualEffectView class]]) {
        // reused below; caller adds rootStack
    }
    DBFlippedView *holder = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, totalH)];
    holder.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    rootStack.translatesAutoresizingMaskIntoConstraints = YES;
    rootStack.frame = NSMakeRect(0, 0, width, totalH);
    [holder addSubview:rootStack];
    [rootStack layoutSubtreeIfNeeded];
    *outHeight = totalH;
    return holder;
}

// helper: place a vertical stack inside a plain view (manual frame, flipped)
- (NSView *)stackHolder:(NSStackView *)stack width:(CGFloat)width height:(CGFloat)height {
    DBFlippedView *holder = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    holder.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    stack.translatesAutoresizingMaskIntoConstraints = YES;
    stack.frame = NSMakeRect(0, 0, width, height);
    [holder addSubview:stack];
    [stack layoutSubtreeIfNeeded];
    [holder layoutSubtreeIfNeeded];
    { FILE *lf = fopen("/tmp/dm-ui.log", "a"); if (lf) { fprintf(lf, "stackHolder %s frame=%.0f,%.0f %.0fx%.0f arranged=%lu fit=%.0fx%.0f\n", [self.openPanel UTF8String], stack.frame.origin.x, stack.frame.origin.y, stack.frame.size.width, stack.frame.size.height, (unsigned long)stack.arrangedSubviews.count, stack.fittingSize.width, stack.fittingSize.height); NSInteger k=0; for (NSView *v in stack.arrangedSubviews) { if (k++>3) break; fprintf(lf, "  sub%d frame=%.0f,%.0f %.0fx%.0f hidden=%d\n", (int)k, v.frame.origin.x, v.frame.origin.y, v.frame.size.width, v.frame.size.height, v.hidden?1:0); } fclose(lf); } }
    return holder;
}

- (NSView *)buildTopTabsWidth:(CGFloat)width {
    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:@[@"Displays", @"Advanced"]
                                                               trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                     target:self
                                                                     action:@selector(segChanged:)];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    seg.controlSize = NSControlSizeSmall;
    seg.selectedSegment = [[self.snap objectForKey:@"tab"] integerValue] == 1 ? 1 : 0;
    [seg.widthAnchor constraintEqualToConstant:width - 20.0].active = YES;
    NSView *inset = DBInset(seg, 10.0, 9.0);
    [inset.heightAnchor constraintEqualToConstant:42.0].active = YES;
    [inset.widthAnchor constraintEqualToConstant:width].active = YES;
    return inset;
}

- (NSStackView *)buildDisplaysContentWidth:(CGFloat)contentW {
    NSArray *displays = [self displays];
    if (displays.count == 0) {
        NSImageView *icon = DBImageView(@"display.trianglebadge.exclamationmark", 26.0, [NSColor secondaryLabelColor]);
        NSTextField *t1 = DBLabel(@"No displays available", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
        NSTextField *t2 = DBLabel(@"Connect a display, then refresh.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSButton *refresh = DBTextButton(@"Refresh Displays", self, @selector(refreshAction:), NO, YES);
        NSStackView *inner = DBVStack(@[icon, t1, t2, refresh], 10.0);
        NSView *box = DBInset(inner, 24.0, 24.0);
        NSStackView *outer = DBVStack(@[box], 0.0);
        [outer.widthAnchor constraintEqualToConstant:contentW].active = YES;
        return outer;
    }
    NSMutableArray *cards = [NSMutableArray array];
    NSInteger ix = 0;
    for (NSDictionary *d in displays) {
        [cards addObject:[self buildDisplayCard:d index:ix width:contentW]];
        ix++;
    }
    NSStackView *stack = DBVStack(cards, 10.0);
    [stack.widthAnchor constraintEqualToConstant:contentW].active = YES;
    return stack;
}

- (NSView *)buildDisplayCard:(NSDictionary *)d index:(NSInteger)ix width:(CGFloat)width {
    BOOL connected = [[d objectForKey:@"connected"] boolValue];
    BOOL builtin = [[d objectForKey:@"builtin"] boolValue];
    NSString *name = [d objectForKey:@"name"] ?: @"Display";
    NSImageView *icon = DBImageView(DBSymbolForDisplay(d), 13.0, [NSColor labelColor]);
    NSTextField *nameLabel = DBLabel(name, 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    nameLabel.toolTip = name;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    NSButton *gear = DBIconButton(@"gearshape", @"Screen name and favorite resolutions", self, @selector(openSettings:));
    gear.tag = ix;
    NSButton *connect = (NSButton *)DBSwitchButton(connected, self, @selector(connectSwitched:), nil);
    connect.tag = ix;
    connect.enabled = [[d objectForKey:@"can_disconnect"] boolValue];
    connect.toolTip = connected ? @"Disconnect or reconnect this display" : @"Reconnect this display";
    [self registerControl:connect key:[NSString stringWithFormat:@"connect:%ld", (long)ix]];
    NSStackView *head = DBHStack(@[icon, nameLabel, DBSpacer(), gear, connect], 7.0);
    [head.widthAnchor constraintEqualToConstant:width - 22.0].active = YES;
    NSView *headBox = DBInset(head, 11.0, 8.0);
    [headBox.widthAnchor constraintEqualToConstant:width].active = YES;
    // Header background strip
    NSStackView *cardStack = [[NSStackView alloc] init];
    cardStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    cardStack.alignment = NSLayoutAttributeCenterX;
    cardStack.spacing = 0.0;
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    [cardStack addArrangedSubview:headBox];

    if (connected) {
        NSMutableArray *rows = [NSMutableArray array];
        if (!builtin) {
            NSString *ddcTitle = ![[d objectForKey:@"ddc_ok"] boolValue] && ![[d objectForKey:@"native_brightness"] boolValue]
                ? @"Configure DDC…" : @"Monitor Controls…";
            NSButton *ddc = DBTextButton(ddcTitle, self, @selector(openDDC:), YES, YES);
            ddc.tag = ix;
            ddc.contentTintColor = [NSColor whiteColor];
            [ddc.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
            [rows addObject:ddc];
        }
        // Brightness row
        NSString *method = [d objectForKey:@"brightness_method"] ?: @"Native";
        NSTextField *bl = DBLabel([NSString stringWithFormat:@"Brightness (%@)", method], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSTextField *bp = DBLabel([d objectForKey:@"brightness_pct"] ?: @"", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        [self registerControl:bp key:[NSString stringWithFormat:@"brightpct:%ld", (long)ix]];
        NSStackView *btop = DBHStack(@[bl, DBSpacer(), bp], 4.0);
        [btop.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        DBSlider *bs = [[DBSlider alloc] initWithFrame:NSZeroRect];
        bs.controlKey = [NSString stringWithFormat:@"bright:%ld", (long)ix];
        bs.minValue = 0.0; bs.maxValue = 1.0;
        bs.doubleValue = [[d objectForKey:@"brightness"] doubleValue];
        bs.continuous = YES;
        bs.target = self; bs.action = @selector(brightnessChanged:);
        bs.tag = ix;
        bs.controlLabel = [NSString stringWithFormat:@"%@ brightness", name];
        [bs.heightAnchor constraintEqualToConstant:22.0].active = YES;
        [self registerControl:bs key:bs.controlKey];
        NSStackView *brow = DBHStack(@[DBImageView(@"sun.max.fill", 11.0, [NSColor secondaryLabelColor]), bs], 8.0);
        [brow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:DBVStack(@[btop, brow], 3.0)];

        if (!builtin) {
            NSTextField *vl = DBLabel(@"Volume", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            NSTextField *vp = DBLabel([d objectForKey:@"volume_pct"] ?: @"Unavailable", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            [self registerControl:vp key:[NSString stringWithFormat:@"volpct:%ld", (long)ix]];
            NSStackView *vtop = DBHStack(@[vl, DBSpacer(), vp], 4.0);
            [vtop.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
            DBSlider *vs = [[DBSlider alloc] initWithFrame:NSZeroRect];
            vs.controlKey = [NSString stringWithFormat:@"vol:%ld", (long)ix];
            vs.minValue = 0.0; vs.maxValue = 1.0;
            vs.doubleValue = [[d objectForKey:@"volume"] doubleValue];
            vs.continuous = YES;
            vs.target = self; vs.action = @selector(volumeChanged:);
            vs.tag = ix;
            vs.enabled = [[d objectForKey:@"volume_supported"] boolValue];
            vs.controlLabel = [NSString stringWithFormat:@"%@ volume", name];
            [vs.heightAnchor constraintEqualToConstant:22.0].active = YES;
            [self registerControl:vs key:vs.controlKey];
            BOOL zero = [[d objectForKey:@"volume_zero"] boolValue];
            NSString *muteSym = zero ? @"speaker.slash.fill" : @"speaker.wave.2";
            NSButton *mute = DBIconButton(muteSym, zero ? @"Restore previous volume (25% if unknown)" : @"Mute monitor speakers", self, @selector(muteToggled:));
            mute.tag = ix;
            mute.enabled = [[d objectForKey:@"can_mute"] boolValue];
            mute.contentTintColor = zero ? [NSColor controlAccentColor] : [NSColor secondaryLabelColor];
            [mute.widthAnchor constraintEqualToConstant:22].active = YES;
            [mute.heightAnchor constraintEqualToConstant:22].active = YES;
            NSStackView *vrow = DBHStack(@[DBImageView(@"speaker.wave.2.fill", 11.0, [NSColor secondaryLabelColor]), vs, mute], 8.0);
            [vrow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
            [rows addObject:DBVStack(@[vtop, vrow], 3.0)];
        }

        // Resolution row
        NSTextField *rl = DBLabel(@"Resolution", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        popup.translatesAutoresizingMaskIntoConstraints = NO;
        popup.controlSize = NSControlSizeSmall;
        popup.font = [NSFont systemFontOfSize:11.0];
        popup.bezelStyle = NSBezelStyleTexturedRounded;
        popup.target = self; popup.action = @selector(resolutionMenuSelected:);
        popup.tag = ix;
        NSMenu *menu = [[NSMenu alloc] init];
        NSArray *favModes = [d objectForKey:@"fav_modes"] ?: @[];
        if (favModes.count > 0) {
            NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:@"Favorites" action:nil keyEquivalent:@""];
            hdr.enabled = NO;
            [menu addItem:hdr];
            for (NSDictionary *fm in favModes) {
                BOOL cur = [[fm objectForKey:@"is_current"] boolValue];
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[fm objectForKey:@"label"] ?: @"" action:@selector(menuModeChosen:) keyEquivalent:@""];
                it.target = self;
                it.representedObject = @{ @"mode": [fm objectForKey:@"index"] ?: @0, @"display": @(ix) };
                NSImage *sym = [NSImage imageWithSystemSymbolName:(cur ? @"checkmark" : @"star.fill") accessibilityDescription:nil];
                it.image = sym;
                [menu addItem:it];
            }
            [menu addItem:[NSMenuItem separatorItem]];
        }
        NSArray *modes = [d objectForKey:@"modes"] ?: @[];
        for (NSDictionary *m in modes) {
            BOOL cur = [[m objectForKey:@"is_current"] boolValue];
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[m objectForKey:@"label"] ?: @"" action:@selector(menuModeChosen:) keyEquivalent:@""];
            it.target = self;
            it.representedObject = @{ @"mode": [m objectForKey:@"index"] ?: @0, @"display": @(ix) };
            if (cur) it.image = [NSImage imageWithSystemSymbolName:@"checkmark" accessibilityDescription:nil];
            [menu addItem:it];
        }
        [popup setMenu:menu];
        [popup selectItemAtIndex:0];
        // select the item matching current size for title; find an item with current mode
        NSInteger pick = 0;
        for (NSInteger mi = 0; mi < (NSInteger)menu.itemArray.count; mi++) {
            NSMenuItem *it = menu.itemArray[mi];
            if ([it.representedObject isKindOfClass:[NSDictionary class]]) {
                NSNumber *modeIx = it.representedObject[@"mode"];
                if (modeIx) {
                    NSInteger dIx = [it.representedObject[@"display"] integerValue];
                    if (dIx == ix && (NSInteger)modeIx.integerValue < (NSInteger)modes.count) {
                        NSDictionary *md = modes[modeIx.integerValue];
                        if ([[md objectForKey:@"is_current"] boolValue]) { pick = mi; break; }
                    }
                }
            }
        }
        [popup selectItemAtIndex:pick];
        if (pick >= 0 && pick < (NSInteger)menu.itemArray.count) {
            menu.itemArray[pick].title = [d objectForKey:@"current_size"] ?: menu.itemArray[pick].title;
        }
        popup.enabled = modes.count > 0;
        [popup.widthAnchor constraintEqualToConstant:170.0].active = YES;
        [popup setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView *rtop = DBHStack(@[rl, DBSpacer(), popup], 6.0);
        [rtop.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        DBSlider *rs = [[DBSlider alloc] initWithFrame:NSZeroRect];
        rs.controlKey = [NSString stringWithFormat:@"res:%ld", (long)ix];
        rs.minValue = 0.0;
        NSArray *sizes = [d objectForKey:@"sizes"] ?: @[];
        rs.maxValue = MAX(1.0, (double)sizes.count - 1.0);
        rs.doubleValue = [[d objectForKey:@"current_size_index"] doubleValue];
        rs.continuous = NO;
        rs.target = self; rs.action = @selector(resolutionSliderChanged:);
        rs.tag = ix;
        rs.enabled = sizes.count >= 2;
        rs.controlLabel = [NSString stringWithFormat:@"%@ resolution scale", name];
        [rs.heightAnchor constraintEqualToConstant:22.0].active = YES;
        [self registerControl:rs key:rs.controlKey];
        NSStackView *rrow = DBHStack(@[DBImageView(@"arrow.up.left.and.arrow.down.right.square", 11.0, [NSColor secondaryLabelColor]), rs], 8.0);
        [rrow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:DBVStack(@[rtop, rrow], 3.0)];

        NSString *err = [d objectForKey:@"error"] ?: @"";
        if (err.length > 0) {
            [rows addObject:DBWrapLabel(err, 11.0, NSFontWeightRegular, [NSColor systemOrangeColor], width - 24.0)];
        }
        NSStackView *body = DBVStack(rows, 9.0);
        NSView *bodyBox = DBInset(body, 12.0, 8.0);
        [bodyBox.widthAnchor constraintEqualToConstant:width].active = YES;
        [cardStack addArrangedSubview:bodyBox];
    } else {
        NSImageView *pi = DBImageView(@"power", 11.0, [NSColor secondaryLabelColor]);
        NSTextField *dl = DBLabel(@"Disconnected — toggle on to reconnect", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSStackView *row = DBHStack(@[pi, dl, DBSpacer()], 6.0);
        [row.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        NSView *box = DBInset(row, 12.0, 12.0);
        [box.widthAnchor constraintEqualToConstant:width].active = YES;
        [cardStack addArrangedSubview:box];
    }

    // Outer rounded card
    DBBoxView *card = [[DBBoxView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.wantsLayer = YES;
    card.layer.cornerRadius = 14.0;
    card.layer.backgroundColor = [[NSColor labelColor] colorWithAlphaComponent:0.025].CGColor;
    card.layer.masksToBounds = YES;
    [card addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [card.widthAnchor constraintEqualToConstant:width],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
    ]];
    return card;
}

- (NSStackView *)buildAdvancedContentWidth:(CGFloat)contentW {
    NSMutableArray *cards = [NSMutableArray array];
    // ---- Linked brightness ----
    NSButton *linkSwitch = (NSButton *)DBSwitchButton([[self.snap objectForKey:@"link_enabled"] boolValue], self, @selector(linkToggle:), nil);
    NSTextField *linkTitle = DBLabel(@"Link brightness", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    NSStackView *linkHead = DBHStack(@[DBImageView(@"link", 12.0, [NSColor labelColor]), linkTitle, DBSpacer(), linkSwitch], 6.0);
    [linkHead.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
    NSMutableArray *linkRows = [NSMutableArray array];
    [linkRows addObject:linkHead];
    NSTextField *applyLbl = DBLabel(@"Apply to", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    NSPopUpButton *linkMode = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    linkMode.translatesAutoresizingMaskIntoConstraints = NO;
    linkMode.controlSize = NSControlSizeSmall;
    [linkMode addItemsWithTitles:@[@"All screens", @"Selected screens"]];
    [linkMode selectItemAtIndex:[[self.snap objectForKey:@"link_mode"] integerValue] == 0 ? 0 : 1];
    linkMode.target = self; linkMode.action = @selector(linkModeChanged:);
    NSStackView *applyRow = DBHStack(@[applyLbl, DBSpacer(), linkMode], 6.0);
    [applyRow.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
    [linkRows addObject:applyRow];
    if ([[self.snap objectForKey:@"link_mode"] integerValue] != 0) {
        for (NSDictionary *m in [self.snap objectForKey:@"link_members"] ?: @[]) {
            NSString *title = [m objectForKey:@"name"] ?: @"Display";
            if ([[m objectForKey:@"offline"] boolValue]) title = [title stringByAppendingString:@" (Offline)"];
            NSButton *cb = [NSButton checkboxWithTitle:title target:self action:@selector(linkMemberToggled:)];
            cb.translatesAutoresizingMaskIntoConstraints = NO;
            cb.controlSize = NSControlSizeSmall;
            cb.font = [NSFont systemFontOfSize:11.0];
            cb.state = [[m objectForKey:@"included"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
            cb.tag = [[m objectForKey:@"index"] integerValue];
            [linkRows addObject:cb];
        }
        for (NSString *missing in [self.snap objectForKey:@"link_missing"] ?: @[]) {
            NSString *shortId = missing.length > 8 ? [missing substringToIndex:8] : missing;
            NSTextField *l = DBLabel([NSString stringWithFormat:@"Offline screen · %@", shortId], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            [linkRows addObject:l];
        }
    }
    NSString *lw = [self.snap objectForKey:@"link_warning"] ?: @"";
    if (lw.length > 0) [linkRows addObject:DBWrapLabel(lw, 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], contentW - 24.0)];
    [linkRows addObject:DBWrapLabel(@"Edits on a linked screen use the same percentage for ready participants. Presets keep their own levels.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], contentW - 24.0)];
    [cards addObject:DBCard(DBVStack(linkRows, 8.0), contentW, 14.0, 0.05)];

    // ---- Keep Awake ----
    NSMutableArray *awakeRows = [NSMutableArray array];
    NSTextField *awakeTitle = DBLabel(@"Keep Displays Awake", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    [awakeRows addObject:DBHStack(@[DBImageView(@"sun.max", 12.0, [NSColor labelColor]), awakeTitle], 6.0)];
    if ([[self.snap objectForKey:@"keep_awake_active"] boolValue]) {
        NSTextField *rem = DBLabel([self.snap objectForKey:@"keep_awake_label"] ?: @"", 11.0, NSFontWeightRegular, [NSColor labelColor]);
        [self registerControl:rem key:@"awake:label"];
        NSButton *stop = DBTextButton(@"Stop", self, @selector(keepAwakeStop:), NO, YES);
        NSStackView *row = DBHStack(@[rem, DBSpacer(), stop], 4.0);
        [row.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
        [awakeRows addObject:row];
    } else {
        NSPopUpButton *dur = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        dur.translatesAutoresizingMaskIntoConstraints = NO;
        dur.controlSize = NSControlSizeSmall;
        [dur addItemsWithTitles:@[@"15 minutes", @"30 minutes", @"60 minutes"]];
        NSInteger minutes = [[self.snap objectForKey:@"keep_awake_minutes"] integerValue];
        [dur selectItemAtIndex:minutes == 15 ? 0 : (minutes == 60 ? 2 : 1)];
        [self registerControl:dur key:@"awake:popup"];
        NSButton *start = DBTextButton(@"Start", self, @selector(keepAwakeStart:), NO, YES);
        NSStackView *row = DBHStack(@[dur, DBSpacer(), start], 4.0);
        [row.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
        [awakeRows addObject:row];
    }
    [awakeRows addObject:DBWrapLabel(@"Prevents idle display sleep. It does not override closing the lid, manual sleep or disconnected screens.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], contentW - 24.0)];
    [cards addObject:DBCard(DBVStack(awakeRows, 8.0), contentW, 14.0, 0.05)];

    // ---- Preset schedules ----
    NSMutableArray *schRows = [NSMutableArray array];
    NSButton *plus = DBIconButton(@"plus", @"Add preset schedule", self, @selector(addSchedule:));
    plus.enabled = [[self.snap objectForKey:@"presets"] count] > 0 && [[self.snap objectForKey:@"schedules"] count] < 12;
    NSStackView *schHead = DBHStack(@[DBImageView(@"calendar.badge.clock", 12.0, [NSColor labelColor]), DBLabel(@"Preset schedules", 13.0, NSFontWeightSemibold, [NSColor labelColor]), DBSpacer(), plus], 6.0);
    [schHead.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
    [schRows addObject:schHead];
    [schRows addObject:DBWrapLabel(@"Runs at local time while Display Mini is open and your Mac is awake. Missed times are skipped.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], contentW - 24.0)];
    NSArray *schedules = [self.snap objectForKey:@"schedules"] ?: @[];
    if (schedules.count == 0) {
        NSString *hint = [[self.snap objectForKey:@"presets"] count] == 0
            ? @"Save a preset in Presets to add your first schedule."
            : @"Add a schedule for a saved preset. New schedules start off.";
        [schRows addObject:DBWrapLabel(hint, 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], contentW - 24.0)];
    } else {
        for (NSDictionary *sc in schedules) {
            [schRows addObject:DBSeparator()];
            NSInteger six = [[sc objectForKey:@"index"] integerValue];
            NSSwitch *sw = [[NSSwitch alloc] init];
            sw.translatesAutoresizingMaskIntoConstraints = NO;
            sw.controlSize = NSControlSizeMini;
            sw.state = [[sc objectForKey:@"enabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
            sw.target = self; sw.action = @selector(scheduleToggled:);
            sw.tag = six;
            NSTextField *nm = DBLabel([sc objectForKey:@"preset_name"] ?: @"", 11.0, NSFontWeightSemibold, [NSColor labelColor]);
            NSTextField *sub = DBLabel([sc objectForKey:@"summary"] ?: @"", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            NSStackView *labels = DBVStack(@[nm, sub], 1.0);
            NSButton *edit = DBIconButton(@"pencil", @"Edit schedule", self, @selector(editSchedule:));
            edit.tag = six;
            NSButton *del = DBIconButton(@"trash", @"Delete schedule", self, @selector(deleteSchedule:));
            del.tag = six;
            NSStackView *row = DBHStack(@[sw, labels, DBSpacer(), edit, del], 6.0);
            [row.widthAnchor constraintEqualToConstant:contentW - 24.0].active = YES;
            [schRows addObject:row];
            if ([[sc objectForKey:@"missing"] boolValue]) {
                [schRows addObject:DBWrapLabel(@"Choose another preset or delete this schedule.", 11.0, NSFontWeightRegular, [NSColor systemOrangeColor], contentW - 24.0)];
            }
        }
    }
    [cards addObject:DBCard(DBVStack(schRows, 8.0), contentW, 14.0, 0.05)];

    // ---- Advanced display cards ----
    NSInteger ix = 0;
    for (NSDictionary *d in [self displays]) {
        [cards addObject:[self buildAdvancedDisplayCard:d index:ix width:contentW]];
        ix++;
    }
    NSStackView *stack = DBVStack(cards, 10.0);
    [stack.widthAnchor constraintEqualToConstant:contentW].active = YES;
    return stack;
}

- (NSView *)buildAdvancedDisplayCard:(NSDictionary *)d index:(NSInteger)ix width:(CGFloat)width {
    BOOL connected = [[d objectForKey:@"connected"] boolValue];
    BOOL builtin = [[d objectForKey:@"builtin"] boolValue];
    NSString *name = [d objectForKey:@"name"] ?: @"Display";
    NSMutableArray *rows = [NSMutableArray array];
    NSTextField *title = DBLabel(name, 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    NSStackView *head = DBHStack(@[DBImageView(DBSymbolForDisplay(d), 13.0, [NSColor labelColor]), title], 6.0);
    [head.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
    [rows addObject:head];
    if (!connected) {
        NSImageView *pi = DBImageView(@"power", 11.0, [NSColor secondaryLabelColor]);
        NSTextField *l = DBLabel(@"Reconnect this screen to use advanced controls.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSStackView *r = DBHStack(@[pi, l], 6.0);
        [r.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:r];
    } else {
        // Refresh rate
        NSArray *refModes = [d objectForKey:@"refresh_modes"] ?: @[];
        NSPopUpButton *refPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        refPopup.translatesAutoresizingMaskIntoConstraints = NO;
        refPopup.controlSize = NSControlSizeSmall;
        refPopup.font = [NSFont systemFontOfSize:11.0];
        NSInteger pick = 0;
        NSInteger mi = 0;
        for (NSDictionary *rm in refModes) {
            [refPopup addItemWithTitle:[rm objectForKey:@"label"] ?: @""];
            if ([[rm objectForKey:@"is_current"] boolValue]) {
                pick = mi;
                refPopup.lastItem.representedObject = @{ @"mode": [rm objectForKey:@"index"] ?: @0, @"display": @(ix) };
            } else {
                refPopup.lastItem.representedObject = @{ @"mode": [rm objectForKey:@"index"] ?: @0, @"display": @(ix) };
            }
            mi++;
        }
        [refPopup selectItemAtIndex:pick];
        if (pick >= 0 && pick < (NSInteger)refPopup.numberOfItems) {
            [[refPopup itemAtIndex:pick] setTitle:[d objectForKey:@"current_refresh_label"] ?: @""];
        }
        refPopup.target = self; refPopup.action = @selector(refreshRateChosen:);
        refPopup.enabled = refModes.count >= 2;
        [refPopup.widthAnchor constraintEqualToConstant:115.0].active = YES;
        NSTextField *rl = DBLabel(@"Refresh rate", 11.0, NSFontWeightRegular, [NSColor labelColor]);
        NSStackView *rrow = DBHStack(@[DBImageView(@"arrow.triangle.2.circlepath", 11.0, [NSColor secondaryLabelColor]), rl, DBSpacer(), refPopup], 6.0);
        [rrow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:rrow];
        NSString *sizeText = [d objectForKey:@"current_size"] ?: @"the current resolution";
        [rows addObject:DBWrapLabel([NSString stringWithFormat:@"Keeps %@. Changes revert after 15 seconds unless kept.", sizeText], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
        [rows addObject:DBSeparator()];
        if (builtin) {
            [rows addObject:DBWrapLabel(@"Contrast and input switching are controls on external monitors.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
        } else {
            BOOL adv = [[d objectForKey:@"advanced_ok"] boolValue];
            NSButton *detect = DBTextButton(adv ? @"Check Again" : @"Detect", self, @selector(detectAdvanced:), NO, YES);
            detect.tag = ix;
            detect.enabled = YES;
            NSStackView *hw = DBHStack(@[DBLabel(@"Monitor hardware", 13.0, NSFontWeightSemibold, [NSColor labelColor]), DBSpacer(), detect], 6.0);
            [hw.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
            [rows addObject:hw];
            if (adv) {
                // Contrast
                BOOL cOK = [[d objectForKey:@"contrast_supported"] boolValue];
                NSString *cpct = [d objectForKey:@"contrast_pct"] ?: @"Unavailable";
                NSTextField *cl = DBLabel(@"Contrast", 11.0, NSFontWeightRegular, [NSColor labelColor]);
                NSTextField *cv = DBLabel(cOK ? cpct : @"Unavailable", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
                [self registerControl:cv key:[NSString stringWithFormat:@"contrastpct:%ld", (long)ix]];
                NSStackView *ctop = DBHStack(@[DBImageView(@"circle.lefthalf.filled", 11.0, [NSColor secondaryLabelColor]), cl, DBSpacer(), cv], 6.0);
                [ctop.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
                [rows addObject:ctop];
                if (cOK) {
                    DBSlider *cs = [[DBSlider alloc] initWithFrame:NSZeroRect];
                    cs.controlKey = [NSString stringWithFormat:@"contrast:%ld", (long)ix];
                    cs.minValue = 0.0; cs.maxValue = 1.0;
                    cs.doubleValue = [[d objectForKey:@"contrast"] doubleValue];
                    cs.continuous = YES;
                    cs.target = self; cs.action = @selector(contrastChanged:);
                    cs.tag = ix;
                    cs.controlLabel = [NSString stringWithFormat:@"%@ contrast", name];
                    [cs.heightAnchor constraintEqualToConstant:22.0].active = YES;
                    [self registerControl:cs key:cs.controlKey];
                    NSStackView *crow = DBHStack(@[DBImageView(@"sun.max.fill", 11.0, [NSColor secondaryLabelColor]), cs], 8.0);
                    [crow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
                    [rows addObject:crow];
                }
                // Input
                NSArray *inputs = [d objectForKey:@"inputs"] ?: @[];
                NSInteger curInput = [[d objectForKey:@"input_current"] integerValue];
                NSStackView *ititle = DBHStack(@[DBImageView(@"cable.connector", 11.0, [NSColor secondaryLabelColor]), DBLabel(@"Input source", 11.0, NSFontWeightRegular, [NSColor labelColor])], 6.0);
                [ititle.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
                [rows addObject:ititle];
                if (curInput > 0) {
                    [rows addObject:DBLabel([NSString stringWithFormat:@"Current: %@", [d objectForKey:@"input_current_title"] ?: @"Unknown"], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor])];
                    NSPopUpButton *ip = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
                    ip.translatesAutoresizingMaskIntoConstraints = NO;
                    ip.controlSize = NSControlSizeSmall;
                    NSInteger ipick = 0, j = 0;
                    for (NSDictionary *inp in inputs) {
                        [ip addItemWithTitle:[inp objectForKey:@"title"] ?: @""];
                        ip.lastItem.representedObject = [inp objectForKey:@"code"] ?: @0;
                        if ([[inp objectForKey:@"is_current"] boolValue]) ipick = j;
                        j++;
                    }
                    [ip selectItemAtIndex:ipick];
                    [self registerControl:ip key:[NSString stringWithFormat:@"input:%ld", (long)ix]];
                    NSButton *switchBtn = DBTextButton(@"Switch…", self, @selector(confirmSwitchInput:), NO, YES);
                    switchBtn.tag = ix;
                    NSStackView *irow = DBHStack(@[ip, switchBtn], 6.0);
                    [irow.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
                    [rows addObject:irow];
                    [rows addObject:DBWrapLabel(@"Common inputs, not detected ports. Use the monitor’s buttons to return to the Mac.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
                } else {
                    [rows addObject:DBWrapLabel(@"Input source was not detected on this connection.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
                }
                if (!cOK || curInput <= 0) {
                    [rows addObject:DBWrapLabel(@"Check DDC/CI in the monitor menu. Try Slow timing in Monitor Controls or a direct cable connection.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
                }
            } else {
                [rows addObject:DBWrapLabel(@"Detect contrast and input support for this connection. This reads the monitor without changing its settings.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
            }
        }
    }
    return DBCard(DBVStack(rows, 8.0), width, 14.0, 0.04);
}

// ------------------------------ subpanels ----------------------------------

- (NSView *)panelHeaderWithTitle:(NSString *)title symbol:(NSString *)symbol width:(CGFloat)width {
    NSButton *back = DBIconButton(@"chevron.left", @"Back", self, @selector(backToMain:));
    back.contentTintColor = [NSColor labelColor];
    NSTextField *l = DBLabel(title, 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    NSStackView *row = DBHStack(@[back, DBImageView(symbol, 12.0, [NSColor labelColor]), l, DBSpacer()], 4.0);
    [row.widthAnchor constraintEqualToConstant:width - 32.0].active = YES;
    return DBInset(row, 16.0, 12.0);
}

- (NSView *)buildPresetsPanelWidth:(CGFloat)width height:(CGFloat *)outHeight {
    CGFloat W = width;
    NSTextField *desc = DBWrapLabel(@"Save brightness and monitor volume for your connected screens.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0);
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    nameField.translatesAutoresizingMaskIntoConstraints = NO;
    nameField.placeholderString = @"Preset name";
    nameField.controlSize = NSControlSizeSmall;
    nameField.font = [NSFont systemFontOfSize:11.0];
    nameField.target = self; nameField.action = @selector(savePreset:);
    [nameField.widthAnchor constraintGreaterThanOrEqualToConstant:180.0].active = YES;
    [self registerControl:nameField key:@"preset:new"];
    NSButton *save = DBTextButton(@"Save Current", self, @selector(savePreset:), YES, YES);
    save.enabled = [self displays].count > 0;
    NSStackView *form = DBHStack(@[nameField, save], 8.0);
    [form.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    NSMutableArray *docRows = [NSMutableArray array];
    [docRows addObject:desc];
    [docRows addObject:form];
    if ([self displays].count == 0) {
        [docRows addObject:DBWrapLabel(@"Connect a screen and wait for its controls to finish before saving or applying.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    }
    [docRows addObject:DBSeparator()];
    NSArray *presets = [self.snap objectForKey:@"presets"] ?: @[];
    if (presets.count == 0) {
        NSTextField *t = DBLabel(@"Your first preset", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
        NSTextField *s = DBWrapLabel(@"Adjust your displays, then save a name like Work or Evening.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 80.0);
        NSStackView *empty = DBVStack(@[DBImageView(@"sun.max", 22.0, [NSColor controlAccentColor]), t, s], 8.0);
        [docRows addObject:DBInset(empty, 30.0, 24.0)];
    } else {
        NSInteger i = 0;
        for (NSDictionary *p in presets) {
            [docRows addObject:[self buildPresetRow:p index:i width:W - 36.0]];
            i++;
        }
    }
    [docRows addObject:DBWrapLabel(@"Missing screens are skipped. Resolution and connection stay as they are.", 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    NSStackView *docStack = DBVStack(docRows, 10.0);
    [docStack.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [docStack layoutSubtreeIfNeeded];
    CGFloat docH = ceil([docStack fittingSize].height);
    CGFloat scrollH = MAX(100.0, 440.0 - 54.0 - 24.0);
    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    DBFlippedView *doc = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, W - 36.0, MAX(docH, scrollH))];
    docStack.translatesAutoresizingMaskIntoConstraints = YES;
    docStack.frame = NSMakeRect(0, 0, W - 36.0, docH);
    [doc addSubview:docStack];
    scroll.documentView = doc;
    [scroll.heightAnchor constraintEqualToConstant:scrollH].active = YES;
    [scroll.widthAnchor constraintEqualToConstant:W - 32.0].active = YES;
    NSArray *parts = @[[self panelHeaderWithTitle:@"Display presets" symbol:@"slider.horizontal.3" width:W], DBInset(scroll, 16.0, 0.0)];
    NSStackView *root = DBVStack(parts, 4.0);
    [root.widthAnchor constraintEqualToConstant:W].active = YES;
    *outHeight = 440.0;
    return [self stackHolder:root width:W height:440.0];
}

- (NSView *)buildPresetRow:(NSDictionary *)p index:(NSInteger)ix width:(CGFloat)width {
    NSMutableArray *rows = [NSMutableArray array];
    if (self.renamePresetIndex == ix) {
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSZeroRect];
        field.translatesAutoresizingMaskIntoConstraints = NO;
        field.controlSize = NSControlSizeSmall;
        field.font = [NSFont systemFontOfSize:11.0];
        field.stringValue = [p objectForKey:@"name"] ?: @"";
        [field.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [self registerControl:field key:@"preset:rename"];
        [rows addObject:field];
        NSButton *cancel = DBTextButton(@"Cancel", self, @selector(cancelRenamePreset:), NO, YES);
        NSButton *save = DBTextButton(@"Save Name", self, @selector(commitRenamePreset:), YES, YES);
        save.tag = ix;
        NSStackView *btns = DBHStack(@[cancel, DBSpacer(), save], 6.0);
        [btns.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:btns];
    } else {
        NSTextField *nm = DBLabel([p objectForKey:@"name"] ?: @"", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
        NSString *hint = [p objectForKey:@"key_hint"] ?: @"";
        NSMutableArray *headItems = [NSMutableArray arrayWithObjects:nm, DBSpacer(), nil];
        if (hint.length > 0) [headItems addObject:DBLabel(hint, 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor])];
        NSStackView *head = DBHStack(headItems, 4.0);
        [head.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:head];
        for (NSString *line in [p objectForKey:@"lines"] ?: @[]) {
            [rows addObject:DBWrapLabel(line, 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 24.0)];
        }
        NSButton *apply = DBTextButton(@"Apply", self, @selector(applyPreset:), NO, YES);
        apply.tag = ix;
        apply.enabled = [self displays].count > 0;
        NSButton *rename = DBIconButton(@"pencil", @"Rename preset", self, @selector(startRenamePreset:));
        rename.tag = ix;
        NSButton *del = DBIconButton(@"trash", @"Delete preset", self, @selector(deletePreset:));
        del.tag = ix;
        NSStackView *btns = DBHStack(@[apply, DBSpacer(), rename, del], 2.0);
        [btns.widthAnchor constraintEqualToConstant:width - 24.0].active = YES;
        [rows addObject:btns];
    }
    return DBCard(DBVStack(rows, 7.0), width, 10.0, 0.045);
}

- (NSView *)buildShortcutsPanelWidth:(CGFloat)width height:(CGFloat *)outHeight {
    CGFloat W = width;
    *outHeight = 520.0;
    NSArray *shortcuts = [self.snap objectForKey:@"shortcuts"] ?: @[];
    NSMutableArray *rows = [NSMutableArray array];
    if (self.shortcutEditIndex >= 0 && self.shortcutEditIndex < (NSInteger)shortcuts.count) {
        NSDictionary *sc = shortcuts[self.shortcutEditIndex];
        [rows addObject:DBLabel([sc objectForKey:@"title"] ?: @"", 15.0, NSFontWeightSemibold, [NSColor labelColor])];
        NSString *preview = @"";
        if (self.shortcutMods & 1) preview = [preview stringByAppendingString:@"⌃"];
        if (self.shortcutMods & 2) preview = [preview stringByAppendingString:@"⌥"];
        if (self.shortcutMods & 4) preview = [preview stringByAppendingString:@"⇧"];
        if (self.shortcutMods & 8) preview = [preview stringByAppendingString:@"⌘"];
        NSArray *choices = [self.snap objectForKey:@"key_choices"] ?: @[];
        NSString *keyLabel = @"?";
        for (NSDictionary *kc in choices) {
            if ([[kc objectForKey:@"code"] integerValue] == self.shortcutKeyCode) { keyLabel = [kc objectForKey:@"label"] ?: @"?"; break; }
        }
        preview = [preview stringByAppendingString:keyLabel];
        NSTextField *big = DBLabel(preview, 24.0, NSFontWeightMedium, [NSColor labelColor]);
        big.alignment = NSTextAlignmentCenter;
        [rows addObject:big];
        // Key popup
        NSPopUpButton *keyPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        keyPopup.translatesAutoresizingMaskIntoConstraints = NO;
        keyPopup.controlSize = NSControlSizeSmall;
        NSInteger pick = 0, i = 0;
        for (NSDictionary *kc in choices) {
            [keyPopup addItemWithTitle:[kc objectForKey:@"label"] ?: @"?"];
            keyPopup.lastItem.representedObject = [kc objectForKey:@"code"] ?: @0;
            if ([[kc objectForKey:@"code"] integerValue] == self.shortcutKeyCode) pick = i;
            i++;
        }
        [keyPopup selectItemAtIndex:pick];
        keyPopup.target = self; keyPopup.action = @selector(shortcutKeyChanged:);
        [self registerControl:keyPopup key:@"shortcut:key"];
        NSTextField *kl = DBLabel(@"Key", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSStackView *krow = DBHStack(@[kl, DBSpacer(), keyPopup], 6.0);
        [krow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
        [rows addObject:krow];
        // Modifier checkboxes
        NSButton *c = [NSButton checkboxWithTitle:@"⌃ Control" target:self action:@selector(shortcutModChanged:)];
        c.tag = 1; c.controlSize = NSControlSizeSmall; c.state = (self.shortcutMods & 1) ? NSControlStateValueOn : NSControlStateValueOff;
        NSButton *o = [NSButton checkboxWithTitle:@"⌥ Option" target:self action:@selector(shortcutModChanged:)];
        o.tag = 2; o.controlSize = NSControlSizeSmall; o.state = (self.shortcutMods & 2) ? NSControlStateValueOn : NSControlStateValueOff;
        NSButton *sh = [NSButton checkboxWithTitle:@"⇧ Shift" target:self action:@selector(shortcutModChanged:)];
        sh.tag = 4; sh.controlSize = NSControlSizeSmall; sh.state = (self.shortcutMods & 4) ? NSControlStateValueOn : NSControlStateValueOff;
        NSButton *cmd = [NSButton checkboxWithTitle:@"⌘ Command" target:self action:@selector(shortcutModChanged:)];
        cmd.tag = 8; cmd.controlSize = NSControlSizeSmall; cmd.state = (self.shortcutMods & 8) ? NSControlStateValueOn : NSControlStateValueOff;
        NSStackView *mods1 = DBHStack(@[c, o], 16.0);
        NSStackView *mods2 = DBHStack(@[sh, cmd], 16.0);
        [rows addObject:mods1];
        [rows addObject:mods2];
        [rows addObject:DBWrapLabel(@"Include Control or Command. Key labels use US keyboard positions; function keys may also need Fn on your keyboard.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
        NSButton *def = DBTextButton(@"Default", self, @selector(shortcutUseDefault:), NO, YES);
        def.tag = self.shortcutEditIndex;
        NSButton *cancel = DBTextButton(@"Cancel", self, @selector(shortcutCancelEdit:), NO, YES);
        NSButton *save = DBTextButton(@"Save", self, @selector(shortcutSaveEdit:), YES, YES);
        save.tag = self.shortcutEditIndex;
        NSStackView *btns = DBHStack(@[def, DBSpacer(), cancel, save], 6.0);
        [btns.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
        [rows addObject:btns];
    } else {
        NSTextField *title = DBLabel(@"Keyboard shortcuts", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
        NSStackView *head = DBHStack(@[DBImageView(@"keyboard", 12.0, [NSColor labelColor]), title], 6.0);
        [rows addObject:head];
        NSSwitch *en = [[NSSwitch alloc] init];
        en.translatesAutoresizingMaskIntoConstraints = NO;
        en.controlSize = NSControlSizeSmall;
        en.state = [[self.snap objectForKey:@"shortcuts_enabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        en.target = self; en.action = @selector(toggleShortcutsEnabled:);
        NSStackView *enRow = DBHStack(@[DBLabel(@"Enable everyday shortcuts", 11.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), en], 6.0);
        [enRow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
        [rows addObject:enRow];
        [rows addObject:DBWrapLabel(@"Point at a screen to adjust brightness or monitor volume by 5%. Click a key combination to change it.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
        NSMutableArray *scRows = [NSMutableArray array];
        for (NSDictionary *sc in shortcuts) {
            NSTextField *l = DBLabel([sc objectForKey:@"title"] ?: @"", 11.0, NSFontWeightRegular, [NSColor labelColor]);
            NSButton *btn = DBTextButton([sc objectForKey:@"keys"] ?: @"", self, @selector(startEditShortcut:), NO, YES);
            btn.tag = [[sc objectForKey:@"index"] integerValue];
            btn.font = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightRegular];
            NSStackView *r = DBHStack(@[l, DBSpacer(), btn], 4.0);
            [r.widthAnchor constraintEqualToConstant:W - 60.0].active = YES;
            [scRows addObject:r];
        }
        NSView *scCard = DBCard(DBVStack(scRows, 8.0), W - 36.0, 10.0, 0.045);
        [rows addObject:scCard];
        [rows addObject:DBWrapLabel(@"Preset keys follow the saved list order. Volume and mute require monitor DDC support.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
        [rows addObject:DBWrapLabel(@"Restore stays enabled when everyday shortcuts are off. ⌃⌥⌘R is always reserved as a recovery fallback.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
        NSButton *reset = DBTextButton(@"Reset All to Defaults", self, @selector(resetShortcuts:), NO, YES);
        [rows addObject:reset];
    }
    NSStackView *body = DBVStack(rows, 12.0);
    [body.widthAnchor constraintEqualToConstant:W].active = YES;
    NSArray *parts = @[[self panelHeaderWithTitle:@"Keyboard shortcuts" symbol:@"keyboard" width:W], DBInset(body, 18.0, 4.0)];
    NSStackView *root = DBVStack(parts, 4.0);
    [root.widthAnchor constraintEqualToConstant:W].active = YES;
    return [self stackHolder:root width:W height:520.0];
}

- (NSView *)buildSettingsPanelWidth:(CGFloat)width height:(CGFloat *)outHeight panelDisplay:(NSDictionary *)d {
    CGFloat W = width;
    *outHeight = 560.0;
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:DBLabel(@"Display settings", 13.0, NSFontWeightSemibold, [NSColor labelColor])];
    [rows addObject:DBWrapLabel([d objectForKey:@"system_name"] ?: @"", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    [rows addObject:DBLabel(@"Display name", 13.0, NSFontWeightSemibold, [NSColor labelColor])];
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    nameField.translatesAutoresizingMaskIntoConstraints = NO;
    nameField.controlSize = NSControlSizeSmall;
    nameField.font = [NSFont systemFontOfSize:12.0];
    nameField.placeholderString = [d objectForKey:@"system_name"] ?: @"Display name";
    nameField.stringValue = [d objectForKey:@"name"] ?: @"";
    nameField.target = self; nameField.action = @selector(saveDisplayName:);
    [nameField.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [self registerControl:nameField key:@"settings:name"];
    [rows addObject:nameField];
    NSButton *useSys = DBTextButton(@"Use System Name", self, @selector(useSystemName:), NO, YES);
    NSButton *saveName = DBTextButton(@"Save Name", self, @selector(saveDisplayName:), YES, YES);
    NSStackView *nameBtns = DBHStack(@[useSys, DBSpacer(), saveName], 6.0);
    [nameBtns.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:nameBtns];
    [rows addObject:DBSeparator()];
    NSInteger favCount = [[d objectForKey:@"favorites"] count];
    NSTextField *favTitle = DBLabel(@"Favorite resolutions", 13.0, NSFontWeightSemibold, [NSColor labelColor]);
    NSTextField *favCountLbl = DBLabel([NSString stringWithFormat:@"%ld/32", (long)favCount], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    NSStackView *favHead = DBHStack(@[favTitle, DBSpacer(), favCountLbl], 4.0);
    [favHead.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:favHead];
    NSInteger di = [self displayIndexForUUID:[d objectForKey:@"uuid"] ?: @""];
    if ([[d objectForKey:@"connected"] boolValue] && [[d objectForKey:@"modes"] count] > 0) {
        BOOL curFav = [[d objectForKey:@"favorite_current"] boolValue];
        NSButton *toggleCur = DBTextButton(curFav ? @"Unstar Current Resolution" : @"Star Current Resolution", self, @selector(toggleFavoriteCurrent:), NO, YES);
        toggleCur.tag = di;
        [rows addObject:toggleCur];
    }
    // Saved favorites
    NSArray *favs = [d objectForKey:@"favorites"] ?: @[];
    NSMutableArray *favRows = [NSMutableArray array];
    if (favs.count == 0) {
        [favRows addObject:DBWrapLabel(@"Star the resolutions you use most. They appear at the top of this screen’s resolution menu.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 72.0)];
    } else {
        NSInteger fi = 0;
        for (NSDictionary *f in favs) {
            NSString *detail = [f objectForKey:@"detail"] ?: @"";
            if (![[f objectForKey:@"available"] boolValue]) detail = [detail stringByAppendingString:@" · Unavailable"];
            NSTextField *t = DBLabel([f objectForKey:@"title"] ?: @"", 12.0, NSFontWeightRegular, [NSColor labelColor]);
            NSTextField *dd = DBLabel(detail, 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            NSStackView *tv = DBVStack(@[t, dd], 2.0);
            NSButton *star = DBIconButton(@"star.fill", @"Remove favorite", self, @selector(removeSavedFavorite:));
            star.tag = fi;
            star.contentTintColor = [NSColor controlAccentColor];
            NSStackView *r = DBHStack(@[tv, DBSpacer(), star], 8.0);
            [r.widthAnchor constraintEqualToConstant:W - 72.0].active = YES;
            [favRows addObject:r];
            fi++;
        }
    }
    NSView *favBox = DBCard(DBVStack(favRows, 8.0), W - 40.0, 10.0, 0.045);
    [rows addObject:DBInset(favBox, 2.0, 2.0)];
    [rows addObject:DBLabel(@"Available resolutions", 13.0, NSFontWeightSemibold, [NSColor labelColor])];
    NSArray *avail = [d objectForKey:@"all_resolutions"] ?: @[];
    if (avail.count == 0) {
        NSString *msg = [[d objectForKey:@"connected"] boolValue] ? @"No resolutions are available. Refresh the display and try again." : @"Reconnect this screen to see its available resolutions.";
        [rows addObject:DBWrapLabel(msg, 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    } else {
        NSInteger mi = 0;
        for (NSDictionary *f in avail) {
            NSTextField *t = DBLabel([f objectForKey:@"title"] ?: @"", 12.0, NSFontWeightRegular, [NSColor labelColor]);
            NSTextField *dd = DBLabel([f objectForKey:@"detail"] ?: @"", 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
            NSStackView *tv = DBVStack(@[t, dd], 2.0);
            BOOL starred = [[f objectForKey:@"is_favorite"] boolValue];
            BOOL can = [[f objectForKey:@"mode_index"] isKindOfClass:[NSNumber class]] && [[f objectForKey:@"available"] boolValue];
            NSButton *star = DBIconButton(starred ? @"star.fill" : @"star", starred ? @"Remove favorite" : @"Add favorite", self, @selector(toggleAvailableFavorite:));
            star.tag = mi;
            star.enabled = can;
            star.contentTintColor = starred ? [NSColor controlAccentColor] : [NSColor secondaryLabelColor];
            NSStackView *r = DBHStack(@[tv, DBSpacer(), star], 8.0);
            [r.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
            [rows addObject:r];
            mi++;
        }
    }
    [rows addObject:DBWrapLabel(@"Starring saves a shortcut, without changing resolution. Selecting a favorite still asks you to Keep or Revert.", 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    NSStackView *docStack = DBVStack(rows, 10.0);
    [docStack.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [docStack layoutSubtreeIfNeeded];
    CGFloat docH = ceil([docStack fittingSize].height);
    CGFloat scrollH = 560.0 - 54.0 - 20.0;
    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    DBFlippedView *doc = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, W - 36.0, MAX(docH, scrollH))];
    docStack.translatesAutoresizingMaskIntoConstraints = YES;
    docStack.frame = NSMakeRect(0, 0, W - 36.0, docH);
    [doc addSubview:docStack];
    scroll.documentView = doc;
    [scroll.heightAnchor constraintEqualToConstant:scrollH].active = YES;
    [scroll.widthAnchor constraintEqualToConstant:W].active = YES;
    NSArray *parts = @[[self panelHeaderWithTitle:@"Display settings" symbol:@"display" width:W], DBInset(scroll, 18.0, 0.0)];
    NSStackView *root = DBVStack(parts, 4.0);
    [root.widthAnchor constraintEqualToConstant:W].active = YES;
    return [self stackHolder:root width:W height:560.0];
}

- (NSView *)buildDDCPanelWidth:(CGFloat)width height:(CGFloat *)outHeight panelDisplay:(NSDictionary *)d {
    CGFloat W = width;
    *outHeight = 590.0;
    NSInteger di = [self displayIndexForUUID:[d objectForKey:@"uuid"] ?: @""];
    NSMutableArray *rows = [NSMutableArray array];
    NSStackView *nameRow = DBHStack(@[DBImageView(@"display", 12.0, [NSColor labelColor]), DBLabel([d objectForKey:@"name"] ?: @"", 13.0, NSFontWeightSemibold, [NSColor labelColor])], 6.0);
    [rows addObject:nameRow];
    [rows addObject:DBLabel(@"Monitor controls", 20.0, NSFontWeightSemibold, [NSColor labelColor])];
    [rows addObject:DBWrapLabel(@"DDC/CI lets this app adjust your monitor’s own brightness and speakers.", 12.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 60.0)];
    NSString *bm = [d objectForKey:@"brightness_mode_label"] ?: @"";
    NSStackView *bmRow = DBHStack(@[DBLabel(@"Brightness", 12.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), DBLabel(bm, 12.0, NSFontWeightRegular, [NSColor secondaryLabelColor])], 4.0);
    [bmRow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:bmRow];
    NSString *volText = [[d objectForKey:@"volume_supported"] boolValue] ? @"Supported" : @"Unavailable";
    NSStackView *vRow = DBHStack(@[DBLabel(@"Volume", 12.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), DBLabel(volText, 12.0, NSFontWeightRegular, [NSColor secondaryLabelColor])], 4.0);
    [vRow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:vRow];
    [rows addObject:DBSeparator()];
    BOOL canCfg = [[d objectForKey:@"ddc_ok"] boolValue];
    NSSwitch *swOnly = [[NSSwitch alloc] init];
    swOnly.translatesAutoresizingMaskIntoConstraints = NO;
    swOnly.controlSize = NSControlSizeSmall;
    swOnly.state = [[d objectForKey:@"force_software"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    swOnly.target = self; swOnly.action = @selector(forceSoftwareSwitched:);
    swOnly.tag = di;
    swOnly.enabled = YES;
    NSStackView *swRow = DBHStack(@[DBLabel(@"Use software brightness only", 12.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), swOnly], 4.0);
    [swRow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:swRow];
    NSSegmentedControl *timing = [NSSegmentedControl segmentedControlWithLabels:@[@"Standard", @"Slow"]
                                                                  trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                        target:self
                                                                        action:@selector(timingChanged:)];
    timing.translatesAutoresizingMaskIntoConstraints = NO;
    timing.controlSize = NSControlSizeSmall;
    timing.selectedSegment = [[d objectForKey:@"slow_timing"] boolValue] ? 1 : 0;
    timing.tag = di;
    timing.enabled = YES;
    [timing.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:timing];
    [rows addObject:DBWrapLabel(@"Slow waits longer for the monitor to reply. Changing timing checks the connection without changing monitor settings.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    [rows addObject:DBSeparator()];
    [rows addObject:DBLabel(@"Connection diagnostics", 13.0, NSFontWeightSemibold, [NSColor labelColor])];
    NSString *last = [d objectForKey:@"last_ddc_check"] ?: @"";
    if (last.length > 0) {
        [rows addObject:DBLabel([NSString stringWithFormat:@"Last checked %@", last], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor])];
    }
    if ([[d objectForKey:@"ddc_ok"] boolValue]) {
        [rows addObject:DBLabel([d objectForKey:@"ddc_transport_title"] ?: @"", 12.0, NSFontWeightMedium, [NSColor labelColor])];
        [rows addObject:DBLabel([NSString stringWithFormat:@"%d matching services · %d ms response wait", [[d objectForKey:@"ddc_services"] intValue], [[d objectForKey:@"ddc_delay"] intValue]], 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor])];
        [rows addObject:[self probeCardWithTitle:@"Brightness" ok:[[d objectForKey:@"ddc_b_ok"] boolValue]
                                           title:[[d objectForKey:@"ddc_b_title"] stringByAppendingFormat:@" · %@", [d objectForKey:@"ddc_b_summary"] ?: @""]
                                        guidance:[d objectForKey:@"ddc_b_guidance"] ?: @"" width:W - 36.0]];
        [rows addObject:[self probeCardWithTitle:@"Volume" ok:[[d objectForKey:@"ddc_v_ok"] boolValue]
                                           title:[[d objectForKey:@"ddc_v_title"] stringByAppendingFormat:@" · %@", [d objectForKey:@"ddc_v_summary"] ?: @""]
                                        guidance:[d objectForKey:@"ddc_v_guidance"] ?: @"" width:W - 36.0]];
    } else {
        [rows addObject:DBWrapLabel(@"Run Detect Again to inspect this connection.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    }
    [rows addObject:DBWrapLabel(@"DDC/CI may need enabling in the monitor menu. Some picture modes lock controls, and docks or adapters can block DDC. Try a direct connection. Software dimming works without DDC.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    NSStackView *docStack = DBVStack(rows, 10.0);
    [docStack.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [docStack layoutSubtreeIfNeeded];
    CGFloat docH = ceil([docStack fittingSize].height);
    CGFloat scrollH = 590.0 - 54.0 - 64.0;
    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    DBFlippedView *doc = [[DBFlippedView alloc] initWithFrame:NSMakeRect(0, 0, W - 36.0, MAX(docH, scrollH))];
    docStack.translatesAutoresizingMaskIntoConstraints = YES;
    docStack.frame = NSMakeRect(0, 0, W - 36.0, docH);
    [doc addSubview:docStack];
    scroll.documentView = doc;
    [scroll.heightAnchor constraintEqualToConstant:scrollH].active = YES;
    [scroll.widthAnchor constraintEqualToConstant:W].active = YES;
    // Bottom fixed actions
    NSButton *detect = DBTextButton(@"Detect Again", self, @selector(detectDDCPanel:), YES, YES);
    detect.tag = di;
    detect.enabled = YES;
    NSButton *copy = DBTextButton(@"Copy Report", self, @selector(copyReport:), NO, YES);
    copy.tag = di;
    copy.enabled = YES;
    NSStackView *btns = DBHStack(@[detect, DBSpacer(), copy], 6.0);
    [btns.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    NSStackView *bottom = DBVStack(@[DBSeparator(), btns, DBWrapLabel(@"The report omits serial numbers and display identifiers. Nothing is uploaded.", 10.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)], 8.0);
    [bottom.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    NSArray *parts = @[[self panelHeaderWithTitle:@"Monitor controls" symbol:@"display.2" width:W], DBInset(scroll, 18.0, 0.0), DBInset(bottom, 18.0, 8.0)];
    NSStackView *root = DBVStack(parts, 4.0);
    [root.widthAnchor constraintEqualToConstant:W].active = YES;
    return [self stackHolder:root width:W height:590.0];
}

- (NSView *)probeCardWithTitle:(NSString *)title ok:(BOOL)ok title:(NSString *)detail guidance:(NSString *)guidance width:(CGFloat)width {
    NSColor *tone = ok ? [NSColor systemGreenColor] : [NSColor secondaryLabelColor];
    NSStackView *head = DBHStack(@[DBImageView(ok ? @"checkmark.circle.fill" : @"info.circle", 11.0, tone), DBLabel(title, 12.0, NSFontWeightSemibold, tone)], 5.0);
    NSMutableArray *rows = [NSMutableArray arrayWithObjects:head, DBWrapLabel(detail, 11.0, NSFontWeightRegular, [NSColor labelColor], width - 20.0), nil];
    if (guidance.length > 0) [rows addObject:DBWrapLabel(guidance, 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], width - 20.0)];
    return DBCard(DBVStack(rows, 4.0), width, 8.0, 0.04);
}

- (NSView *)buildSchedulePanelWidth:(CGFloat)width height:(CGFloat *)outHeight {
    CGFloat W = width;
    *outHeight = 310.0;
    NSArray *presets = [self.snap objectForKey:@"presets"] ?: @[];
    NSDictionary *editing = nil;
    if (self.panelIndex >= 0 && self.panelIndex < (NSInteger)[[self.snap objectForKey:@"schedules"] count]) {
        editing = [self.snap objectForKey:@"schedules"][self.panelIndex];
    }
    NSMutableArray *rows = [NSMutableArray array];
    NSPopUpButton *presetPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    presetPopup.translatesAutoresizingMaskIntoConstraints = NO;
    presetPopup.controlSize = NSControlSizeSmall;
    NSInteger pick = 0, i = 0;
    for (NSDictionary *p in presets) {
        [presetPopup addItemWithTitle:[p objectForKey:@"name"] ?: @""];
        if (editing && editing[@"preset_index"] && [editing[@"preset_index"] integerValue] == i) pick = i;
        i++;
    }
    [presetPopup selectItemAtIndex:pick];
    [self registerControl:presetPopup key:@"sched:preset"];
    NSStackView *prow = DBHStack(@[DBLabel(@"Preset", 11.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), presetPopup], 6.0);
    [prow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:prow];
    NSTextField *hourField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    hourField.translatesAutoresizingMaskIntoConstraints = NO;
    hourField.controlSize = NSControlSizeSmall;
    hourField.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    hourField.alignment = NSTextAlignmentCenter;
    hourField.stringValue = [NSString stringWithFormat:@"%02ld", (long)(editing ? [[editing objectForKey:@"hour"] integerValue] : 18)];
    [hourField.widthAnchor constraintEqualToConstant:48.0].active = YES;
    [self registerControl:hourField key:@"sched:hour"];
    NSTextField *minField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    minField.translatesAutoresizingMaskIntoConstraints = NO;
    minField.controlSize = NSControlSizeSmall;
    minField.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    minField.alignment = NSTextAlignmentCenter;
    minField.stringValue = [NSString stringWithFormat:@"%02ld", (long)(editing ? [[editing objectForKey:@"minute"] integerValue] : 0)];
    [minField.widthAnchor constraintEqualToConstant:48.0].active = YES;
    [self registerControl:minField key:@"sched:min"];
    NSTextField *colon = DBLabel(@":", 12.0, NSFontWeightRegular, [NSColor labelColor]);
    NSStackView *trow = DBHStack(@[DBLabel(@"Local time", 11.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), hourField, colon, minField], 4.0);
    [trow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:trow];
    NSPopUpButton *recPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    recPopup.translatesAutoresizingMaskIntoConstraints = NO;
    recPopup.controlSize = NSControlSizeSmall;
    [recPopup addItemsWithTitles:@[@"Every day", @"Weekdays", @"Weekends"]];
    [recPopup selectItemAtIndex:editing ? [[editing objectForKey:@"recurrence_index"] integerValue] : 0];
    [self registerControl:recPopup key:@"sched:rec"];
    NSStackView *rrow = DBHStack(@[DBLabel(@"Repeat", 11.0, NSFontWeightRegular, [NSColor labelColor]), DBSpacer(), recPopup], 6.0);
    [rrow.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:rrow];
    [rows addObject:DBWrapLabel(editing ? @"A schedule already handled today will run again on its next eligible day." : @"Save, then turn on the schedule when you are ready.", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor], W - 36.0)];
    NSButton *cancel = DBTextButton(@"Cancel", self, @selector(cancelScheduleEdit:), NO, YES);
    NSButton *save = DBTextButton(@"Save", self, @selector(saveScheduleEdit:), YES, YES);
    NSStackView *btns = DBHStack(@[cancel, DBSpacer(), save], 6.0);
    [btns.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    [rows addObject:btns];
    NSStackView *body = DBVStack(rows, 10.0);
    [body.widthAnchor constraintEqualToConstant:W - 36.0].active = YES;
    NSStackView *root = DBVStack(@[[self panelHeaderWithTitle:editing ? @"Edit preset schedule" : @"Add preset schedule" symbol:@"calendar.badge.clock" width:W], DBInset(body, 18.0, 4.0)], 4.0);
    [root.widthAnchor constraintEqualToConstant:W].active = YES;
    return [self stackHolder:root width:W height:310.0];
}

// ---------------------------- main root builder -----------------------------

- (NSView *)buildRootForWidth:(CGFloat)width height:(CGFloat *)outHeight {
    if (!self.openPanel) {
        *outHeight = 300.0;
        NSView *mainView = [self buildMainViewWithWidth:width height:outHeight];
        NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, width, *outHeight)];
        root.material = NSVisualEffectMaterialPopover;
        root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        root.state = NSVisualEffectStateActive;
        root.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        mainView.frame = root.bounds;
        mainView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [root addSubview:mainView];
        return root;
    }
    NSDictionary *disp = nil;
    if ([self.openPanel isEqualToString:@"settings"] || [self.openPanel isEqualToString:@"ddc"]) {
        disp = [self displayForUUID:self.panelUUID];
        if (!disp) { self.openPanel = nil; return [self buildRootForWidth:width height:outHeight]; }
    }
    CGFloat panelH = 300.0;
    NSView *panel = nil;
    if ([self.openPanel isEqualToString:@"presets"]) panel = [self buildPresetsPanelWidth:width height:&panelH];
    else if ([self.openPanel isEqualToString:@"shortcuts"]) panel = [self buildShortcutsPanelWidth:width height:&panelH];
    else if ([self.openPanel isEqualToString:@"settings"]) panel = [self buildSettingsPanelWidth:width height:&panelH panelDisplay:disp];
    else if ([self.openPanel isEqualToString:@"ddc"]) panel = [self buildDDCPanelWidth:width height:&panelH panelDisplay:disp];
    else if ([self.openPanel isEqualToString:@"schedule"]) panel = [self buildSchedulePanelWidth:width height:&panelH];
    else { self.openPanel = nil; return [self buildRootForWidth:width height:outHeight]; }
    NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, width, panelH)];
    root.material = NSVisualEffectMaterialPopover;
    root.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    root.state = NSVisualEffectStateActive;
    root.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    panel.frame = root.bounds;
    panel.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [root addSubview:panel];
    *outHeight = panelH;
    return root;
}

// ------------------------------- actions -----------------------------------

- (NSInteger)tagDisplay:(id)sender { return [(NSView *)sender tag]; }

- (void)brightnessChanged:(id)sender {
    DBSlider *s = (DBSlider *)sender;
    db_queue_action(DBActBrightness, (int)s.tag, 0, 0, 0, s.doubleValue, nil);
}
- (void)volumeChanged:(id)sender {
    DBSlider *s = (DBSlider *)sender;
    db_queue_action(DBActVolume, (int)s.tag, 0, 0, 0, s.doubleValue, nil);
}
- (void)contrastChanged:(id)sender {
    DBSlider *s = (DBSlider *)sender;
    db_queue_action(DBActContrast, (int)s.tag, 0, 0, 0, s.doubleValue, nil);
}
- (void)muteToggled:(id)sender { db_queue_action(DBActMute, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)connectSwitched:(id)sender { db_queue_action(DBActToggleConnected, (int)[sender tag], 0, 1, 0, 0, nil); }
- (void)menuModeChosen:(id)sender {
    NSMenuItem *it = (NSMenuItem *)sender;
    NSDictionary *info = it.representedObject;
    if (![info isKindOfClass:[NSDictionary class]]) return;
    db_queue_action(DBActApplyMode, [info[@"display"] intValue], [info[@"mode"] intValue], 0, 0, 0, nil);
}
- (void)resolutionMenuSelected:(id)sender { (void)sender; }
- (void)resolutionSliderChanged:(id)sender {
    DBSlider *s = (DBSlider *)sender;
    NSInteger val = (NSInteger)llround(s.doubleValue);
    db_queue_action(DBActApplySize, (int)s.tag, (int)val, 0, 0, 0, nil);
}
- (void)openSettings:(id)sender {
    NSInteger ix = [sender tag];
    NSArray *ds = [self displays];
    if (ix < 0 || ix >= (NSInteger)ds.count) return;
    NSDictionary *d = ds[ix];
    self.openPanel = @"settings";
    self.panelUUID = [d objectForKey:@"uuid"];
    self.panelIndex = ix;
    [self rebuild];
}
- (void)openDDC:(id)sender {
    NSInteger ix = [sender tag];
    NSArray *ds = [self displays];
    if (ix < 0 || ix >= (NSInteger)ds.count) return;
    NSDictionary *d = ds[ix];
    self.openPanel = @"ddc";
    self.panelUUID = [d objectForKey:@"uuid"];
    self.panelIndex = ix;
    [self rebuild];
}
- (void)openPresets:(id)sender { (void)sender; [self openPanelNamed:@"presets" uuid:nil index:-1]; }
- (void)openShortcuts:(id)sender { (void)sender; [self openPanelNamed:@"shortcuts" uuid:nil index:-1]; }
- (void)restoreDisplays:(id)sender { (void)sender; db_queue_action_simple(DBActRestoreDisplays); }
- (void)refreshAction:(id)sender { (void)sender; db_queue_action_simple(DBActRefresh); }
- (void)dismissMessage:(id)sender { (void)sender; db_queue_action_simple(DBActDismissMessage); }
- (void)keepResolution:(id)sender { (void)sender; db_queue_action_simple(DBActKeepResolution); }
- (void)revertResolution:(id)sender { (void)sender; db_queue_action_simple(DBActRevertResolution); }
- (void)linkToggle:(id)sender { (void)sender; db_queue_action_simple(DBActToggleLinkedBrightness); }
- (void)linkModeChanged:(id)sender { db_queue_action(DBActLinkMode, 0, (int)[sender indexOfSelectedItem], 0, 0, 0, nil); }
- (void)linkMemberToggled:(id)sender { db_queue_action(DBActToggleLinkMember, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)keepAwakeStart:(id)sender {
    (void)sender;
    NSPopUpButton *p = (NSPopUpButton *)[self.keyed objectForKey:@"awake:popup"];
    NSInteger idx = p ? [p indexOfSelectedItem] : 1;
    NSArray *minutes = @[@15, @30, @60];
    db_queue_action(DBActKeepAwake, 0, [minutes[MAX(0, MIN(2, idx))] intValue], 0, 0, 0, nil);
}
- (void)keepAwakeStop:(id)sender { (void)sender; db_queue_action_simple(DBActKeepAwakeStop); }
- (void)addSchedule:(id)sender { (void)sender; [self openPanelNamed:@"schedule" uuid:nil index:-1]; }
- (void)editSchedule:(id)sender { [self openPanelNamed:@"schedule" uuid:nil index:[sender tag]]; }
- (void)scheduleToggled:(id)sender { db_queue_action(DBActToggleSchedule, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)deleteSchedule:(id)sender { db_queue_action(DBActDeleteSchedule, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)detectAdvanced:(id)sender { db_queue_action(DBActDetectAdvanced, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)detectDDCPanel:(id)sender { db_queue_action(DBActDetectDDC, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)forceSoftwareSwitched:(id)sender { db_queue_action(DBActToggleForceSoftware, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)timingChanged:(id)sender {
    NSInteger tag = [sender tag];
    db_queue_action(DBActToggleSlowTiming, (int)tag, 0, 0, 0, 0, nil);
}
- (void)confirmSwitchInput:(id)sender {
    NSInteger ix = [sender tag];
    NSPopUpButton *p = (NSPopUpButton *)[self.keyed objectForKey:[NSString stringWithFormat:@"input:%ld", (long)ix]];
    if (!p || !p.selectedItem) return;
    NSInteger code = [[p.selectedItem representedObject] integerValue];
    NSArray *ds = [self displays];
    if (ix < 0 || ix >= (NSInteger)ds.count) return;
    NSDictionary *d = ds[ix];
    if ([[d objectForKey:@"input_current"] integerValue] == code) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = [NSString stringWithFormat:@"Switch %@ to %@?", [d objectForKey:@"name"] ?: @"display", [[p selectedItem] title]];
    alert.informativeText = @"The Mac’s picture may disappear from this monitor. Use the monitor’s own buttons to switch back. These are common input codes; your monitor may use different ones.";
    [alert addButtonWithTitle:@"Switch Input"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse resp = [alert runModal];
    if (resp == NSAlertFirstButtonReturn) {
        db_queue_action(DBActSwitchInput, (int)ix, (int)code, 0, 0, 0, nil);
    }
}
- (void)refreshRateChosen:(id)sender {
    NSPopUpButton *p = (NSPopUpButton *)sender;
    NSDictionary *info = p.selectedItem.representedObject;
    if (![info isKindOfClass:[NSDictionary class]]) return;
    db_queue_action(DBActApplyMode, [info[@"display"] intValue], [info[@"mode"] intValue], 0, 0, 0, nil);
}
- (void)savePreset:(id)sender {
    (void)sender;
    NSTextField *f = (NSTextField *)[self.keyed objectForKey:@"preset:new"];
    db_queue_action(DBActSavePreset, 0, 0, 0, 0, 0, f ? f.stringValue : @"");
}
- (void)applyPreset:(id)sender { db_queue_action(DBActApplyPreset, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)deletePreset:(id)sender { db_queue_action(DBActDeletePreset, (int)[sender tag], 0, 0, 0, 0, nil); }
- (void)startRenamePreset:(id)sender {
    self.renamePresetIndex = [sender tag];
    [self rebuild];
}
- (void)cancelRenamePreset:(id)sender { (void)sender; self.renamePresetIndex = -1; [self rebuild]; }
- (void)commitRenamePreset:(id)sender {
    NSTextField *f = (NSTextField *)[self.keyed objectForKey:@"preset:rename"];
    self.renamePresetIndex = -1;
    db_queue_action(DBActRenamePreset, (int)[sender tag], 0, 0, 0, 0, f ? f.stringValue : @"");
}
- (void)toggleShortcutsEnabled:(id)sender { (void)sender; db_queue_action_simple(DBActToggleShortcuts); }
- (void)startEditShortcut:(id)sender {
    NSInteger ix = [sender tag];
    NSArray *sc = [self.snap objectForKey:@"shortcuts"] ?: @[];
    if (ix < 0 || ix >= (NSInteger)sc.count) return;
    NSDictionary *s = sc[ix];
    self.shortcutEditIndex = ix;
    self.shortcutKeyCode = [[s objectForKey:@"key_code"] integerValue];
    self.shortcutMods = [[s objectForKey:@"mods"] integerValue];
    [self rebuild];
}
- (void)shortcutKeyChanged:(id)sender {
    NSPopUpButton *p = (NSPopUpButton *)sender;
    self.shortcutKeyCode = [[p.selectedItem representedObject] integerValue];
    [self rebuild];
}
- (void)shortcutModChanged:(id)sender {
    NSInteger bit = [sender tag];
    if ([sender state] == NSControlStateValueOn) self.shortcutMods |= bit;
    else self.shortcutMods &= ~bit;
    [self rebuild];
}
- (void)shortcutUseDefault:(id)sender {
    NSInteger ix = [sender tag];
    // Default bindings follow the core's key table: restore via dedicated shortcut defaults later.
    (void)ix;
    db_queue_action_simple(DBActResetShortcuts);
    self.shortcutEditIndex = -1;
    [self rebuild];
}
- (void)shortcutCancelEdit:(id)sender { (void)sender; self.shortcutEditIndex = -1; [self rebuild]; }
- (void)shortcutSaveEdit:(id)sender {
    NSInteger ix = [sender tag];
    NSInteger code = self.shortcutKeyCode;
    NSInteger mods = self.shortcutMods;
    self.shortcutEditIndex = -1;
    db_queue_action(DBActSaveShortcut, (int)ix, (int)code, (int)mods, 0, 0, nil);
}
- (void)resetShortcuts:(id)sender { (void)sender; db_queue_action_simple(DBActResetShortcuts); }
- (void)saveDisplayName:(id)sender {
    (void)sender;
    NSTextField *f = (NSTextField *)[self.keyed objectForKey:@"settings:name"];
    NSInteger ix = [self displayIndexForUUID:self.panelUUID];
    if (ix < 0) return;
    db_queue_action(DBActRenameDisplay, (int)ix, 0, 0, 0, 0, f ? f.stringValue : @"");
}
- (void)useSystemName:(id)sender {
    (void)sender;
    NSInteger ix = [self displayIndexForUUID:self.panelUUID];
    if (ix < 0) return;
    db_queue_action(DBActRenameDisplay, (int)ix, 0, 0, 0, 0, @"");
}
- (void)toggleFavoriteCurrent:(id)sender {
    db_queue_action(DBActToggleFavorite, (int)[sender tag], 0, 0, 0, 0, nil);
}
- (void)toggleAvailableFavorite:(id)sender {
    NSInteger fi = [sender tag];
    NSDictionary *d = [self displayForUUID:self.panelUUID];
    NSArray *avail = [d objectForKey:@"all_resolutions"] ?: @[];
    if (fi < 0 || fi >= (NSInteger)avail.count) return;
    NSDictionary *f = avail[fi];
    NSInteger di = [self displayIndexForUUID:self.panelUUID];
    NSInteger modeIx = [[f objectForKey:@"mode_index"] integerValue];
    BOOL starred = [[f objectForKey:@"is_favorite"] boolValue];
    db_queue_action(DBActSetFavorite, (int)di, (int)modeIx, starred ? 0 : 1, 0, 0, nil);
}
- (void)removeSavedFavorite:(id)sender {
    NSInteger fi = [sender tag];
    NSInteger di = [self displayIndexForUUID:self.panelUUID];
    db_queue_action(DBActRemoveSavedFavorite, (int)di, (int)fi, 0, 0, 0, nil);
}
- (void)copyReport:(id)sender {
    NSInteger ix = [sender tag];
    NSArray *ds = [self displays];
    if (ix < 0 || ix >= (NSInteger)ds.count) return;
    NSString *report = [ds[ix] objectForKey:@"diagnostic_report"] ?: @"";
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:report forType:NSPasteboardTypeString];
}
- (void)cancelScheduleEdit:(id)sender { (void)sender; self.openPanel = nil; self.panelIndex = -1; [self rebuild]; }
- (void)saveScheduleEdit:(id)sender {
    (void)sender;
    NSTextField *hf = (NSTextField *)[self.keyed objectForKey:@"sched:hour"];
    NSTextField *mf = (NSTextField *)[self.keyed objectForKey:@"sched:min"];
    NSPopUpButton *pp = (NSPopUpButton *)[self.keyed objectForKey:@"sched:preset"];
    NSPopUpButton *rp = (NSPopUpButton *)[self.keyed objectForKey:@"sched:rec"];
    int hour = hf ? hf.intValue : 99;
    int minute = mf ? mf.intValue : 99;
    if (hour < 0 || hour > 23) hour = 99;
    if (minute < 0 || minute > 59) minute = 99;
    int presetIdx = pp ? (int)pp.indexOfSelectedItem : 0;
    int rec = rp ? (int)rp.indexOfSelectedItem : 0;
    NSInteger editIdx = self.panelIndex;
    self.openPanel = nil;
    self.panelIndex = -1;
    db_queue_action(DBActSaveSchedule, (int)editIdx, hour, minute, presetIdx, (double)rec, nil);
}
@end

__attribute__((visibility("default")))
void display_bridge_shutdown(void) {
    dm_remove_display_change_observers();
    display_bridge_shortcut_reset();
    display_bridge_keep_awake_stop();
    hide_all_overlays();
    if (g_activity_token) {
        [[NSProcessInfo processInfo] endActivity:g_activity_token];
        g_activity_token = nil;
    }
}
