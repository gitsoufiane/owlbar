#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <sys/mount.h>
#include <sys/sysctl.h>

// Field order must match `Raw` in main.blood.
typedef struct {
    uint64_t cpu_busy, cpu_total;
    uint64_t mem_anon, mem_purgeable, mem_wired, mem_compressed, page_size, mem_total;
    uint64_t disk_free, disk_blocks;
    int64_t gpu;
} BloodStatsRaw;

static NSStatusItem *item;
static mach_port_t host;
static uint64_t mem_total;
static natural_t last_ticks[CPU_STATE_MAX];

void blood_stats_init(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        NSMenu *menu = [NSMenu new];
        [menu addItemWithTitle:@"Quit Blood Stats" action:@selector(terminate:) keyEquivalent:@"q"];
        item.menu = menu;

        host = mach_host_self();
        size_t len = sizeof mem_total;
        if (sysctlbyname("hw.memsize", &mem_total, &len, NULL, 0) != 0) mem_total = 0;
    }
}

// Undocumented IOKit key, readable without root. -1 when it is missing.
static int64_t gpu_percent(void) {
    static io_service_t gpu;
    if (!gpu) gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    if (!gpu) return -1;
    NSDictionary *stats = CFBridgingRelease(IORegistryEntryCreateCFProperty(gpu, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0));
    NSNumber *use = stats[@"Device Utilization %"];
    return use ? use.longLongValue : -1;
}

// A field group stays 0 when its system call fails.
void blood_stats_sample(BloodStatsRaw *out) {
    @autoreleasepool {
        *out = (BloodStatsRaw){0};

        host_cpu_load_info_data_t cpu;
        mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count) == KERN_SUCCESS) {
            for (int i = 0; i < CPU_STATE_MAX; i++) {
                natural_t delta = cpu.cpu_ticks[i] - last_ticks[i];
                last_ticks[i] = cpu.cpu_ticks[i];
                out->cpu_total += delta;
                if (i != CPU_STATE_IDLE) out->cpu_busy += delta;
            }
        }

        vm_statistics64_data_t vm;
        count = HOST_VM_INFO64_COUNT;
        if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
            out->mem_anon = vm.internal_page_count;
            out->mem_purgeable = vm.purgeable_count;
            out->mem_wired = vm.wire_count;
            out->mem_compressed = vm.compressor_page_count;
            out->page_size = vm_kernel_page_size;
            out->mem_total = mem_total;
        }

        struct statfs fs;
        if (statfs("/System/Volumes/Data", &fs) == 0) {
            out->disk_free = fs.f_bavail;
            out->disk_blocks = fs.f_blocks;
        }

        out->gpu = gpu_percent();
    }
}

static void draw_centered(NSString *s, NSDictionary *attrs, CGFloat x, CGFloat y, CGFloat width) {
    CGFloat text = [s sizeWithAttributes:attrs].width;
    [s drawAtPoint:NSMakePoint(x + (width - text) / 2, y) withAttributes:attrs];
}

// `text` is "NAME value" pairs split by two spaces; each pair becomes a two-line column.
static NSImage *columns(NSString *text) {
    NSArray<NSString *> *fields = [text componentsSeparatedByString:@"  "];
    const CGFloat width = 30, height = 22;
    NSImage *image = [NSImage imageWithSize:NSMakeSize(width * fields.count, height) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        NSDictionary *label = @{NSFontAttributeName: [NSFont systemFontOfSize:8 weight:NSFontWeightMedium],
                                NSForegroundColorAttributeName: [NSColor colorWithWhite:0 alpha:0.65]};
        NSDictionary *value = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightSemibold],
                                NSForegroundColorAttributeName: NSColor.blackColor};
        for (NSUInteger i = 0; i < fields.count; i++) {
            NSArray<NSString *> *pair = [fields[i] componentsSeparatedByString:@" "];
            draw_centered(pair.firstObject.uppercaseString, label, i * width, 12, width);
            draw_centered(pair.lastObject, value, i * width, 0, width);
        }
        return YES;
    }];
    // A template image follows the menu bar's light or dark colour.
    image.template = YES;
    return image;
}

void blood_stats_set_text(const char *utf8, size_t len) {
    static NSString *shown;
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (!s || [s isEqualToString:shown]) return;
        shown = s;
        item.button.image = columns(s);
        item.button.accessibilityLabel = s;
        item.button.toolTip = s;
    }
}

// Handles menu and system events until the time is over, so no second thread is needed.
void blood_stats_pump(double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    for (;;) {
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
            if (!event) return;
            [NSApp sendEvent:event];
        }
    }
}
