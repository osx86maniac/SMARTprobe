// smartprobe: read SMART data straight from a USB-SATA bridge, without macOS's disk driver.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOUSBHost/IOUSBHost.h>
#import <grp.h>
#import <pwd.h>
#import <signal.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import "bot.h"

static NSString *const kVersion = @"0.1.0";

static NSString *const kUsage =
    @"usage:\n"
    @"  smartprobe list                        USB disks and bridges, and what is mounted from them\n"
    @"  sudo smartprobe read <vid:pid> [...]   take the bridge over from macOS and read SMART data\n"
    @"\n"
    @"options for read:\n"
    @"  --wait          wait for the bridge to be plugged in, and take it over at once\n"
    @"  --timeout <s>   how long to wait for each answer (default 15, 1 to 120)\n"
    @"  --out <dir>     where to save the pages (must not exist)\n"
    @"  --yes           do not ask before taking the bridge over\n"
    @"\n"
    @"Every command sent to the drive is a read. The bridge's volumes must be ejected first.\n";

static volatile sig_atomic_t interrupted;
static void onSignal(int s) { interrupted = 1; }

static NSMutableString *journal;
static NSDate *started;
static void say(NSString *line) {
    NSString *stamped = [NSString stringWithFormat:@"%8.3f  %@\n", -started.timeIntervalSinceNow, line];
    [journal appendString:stamped];
    fputs(stamped.UTF8String, stdout);
    fflush(stdout);
}
static int fail(NSString *message) {
    fprintf(stderr, "smartprobe: %s\n", message.UTF8String);
    return 1;
}

// MARK: Registry

static id property(io_registry_entry_t e, NSString *key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(e, (__bridge CFStringRef)key, kCFAllocatorDefault, 0));
}
static int number(io_registry_entry_t e, NSString *key) {
    id value = property(e, key);
    return [value isKindOfClass:NSNumber.class] ? [value intValue] : -1;
}

static uint64_t entryID(io_registry_entry_t e) {
    uint64_t id = 0;
    IORegistryEntryGetRegistryEntryID(e, &id);
    return id;
}

/// Calls `body` for everything below `root`, registered or not. Return NO to stop. The walk starts
/// again if the registry changes under it; NO is returned if it never completes.
static BOOL walk(io_registry_entry_t root, void (^restart)(void), BOOL (^body)(io_registry_entry_t)) {
    io_iterator_t it = 0;
    if (IORegistryEntryCreateIterator(root, kIOServicePlane, kIORegistryIterateRecursively, &it)) return NO;
    BOOL complete = NO;
    for (int attempt = 0; attempt < 20 && !complete; attempt++) {
        if (restart) restart();
        IOIteratorReset(it);
        BOOL go = YES;
        io_registry_entry_t e;
        while (go && (e = IOIteratorNext(it))) { go = body(e); IOObjectRelease(e); }
        complete = !go || IOIteratorIsValid(it);
    }
    IOObjectRelease(it);
    return complete;
}

/// Mounted volumes on any disk below a USB device, APFS containers and snapshots included.
/// Nil when that could not be worked out, which callers treat as "do not touch".
static NSArray<NSString *> *mountedVolumes(io_service_t device) {
    NSMutableSet<NSString *> *disks = [NSMutableSet set];
    if (!walk(device, ^{ [disks removeAllObjects]; }, ^BOOL(io_registry_entry_t e) {
        if (IOObjectConformsTo(e, "IOMedia")) {
            id name = property(e, @"BSD Name");
            if ([name isKindOfClass:NSString.class]) [disks addObject:name];
        }
        return YES;
    })) return nil;
    struct statfs *list = NULL;
    int count = getmntinfo_r_np(&list, MNT_NOWAIT);
    if (count <= 0) return nil;
    NSMutableArray *found = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        // "/dev/disk8s2", or "com.apple...backup@/dev/disk8s2" for a snapshot.
        NSString *from = @(list[i].f_mntfromname);
        NSRange dev = [from rangeOfString:@"/dev/" options:NSBackwardsSearch];
        if (dev.location == NSNotFound) continue;
        if ([disks containsObject:[from substringFromIndex:NSMaxRange(dev)]]) [found addObject:@(list[i].f_mntonname)];
    }
    free(list);
    return found;
}

/// The protocols of a device's mass-storage interfaces: 0x50 is Bulk-Only, 0x62 is UAS.
static NSArray<NSNumber *> *storageProtocols(io_service_t device) {
    NSMutableArray *found = [NSMutableArray array];
    io_iterator_t it = 0;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &it)) return found;
    io_registry_entry_t e;
    while ((e = IOIteratorNext(it))) {
        if (IOObjectConformsTo(e, "IOUSBHostInterface") && number(e, @"bInterfaceClass") == 8)
            [found addObject:@(number(e, @"bInterfaceProtocol"))];
        IOObjectRelease(e);
    }
    IOObjectRelease(it);
    return found;
}

/// Every attached USB device, retained; the caller releases them.
static NSArray<NSNumber *> *devices(int vendor, int product) {
    NSMutableArray *found = [NSMutableArray array];
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it)) return found;
    io_service_t e;
    while ((e = IOIteratorNext(it))) {
        if (vendor < 0 || (number(e, @"idVendor") == vendor && number(e, @"idProduct") == product)) [found addObject:@(e)];
        else IOObjectRelease(e);
    }
    IOObjectRelease(it);
    return found;
}

static NSString *title(io_service_t d) {
    id name = property(d, @"USB Product Name") ?: @"USB device";
    return [NSString stringWithFormat:@"%04x:%04x  %@", number(d, @"idVendor"), number(d, @"idProduct"), name];
}

static int list(void) {
    int shown = 0;
    for (NSNumber *n in devices(-1, -1)) {
        io_service_t d = n.unsignedIntValue;
        NSArray *protocols = storageProtocols(d);
        if (protocols.count) {
            shown++;
            NSArray *mounted = mountedVolumes(d);
            printf("%s\n    %s\n    mounted: %s\n", title(d).UTF8String,
                   [protocols containsObject:@0x50] ? "Bulk-Only: can be read" :
                   [protocols containsObject:@0x62] ? "in UAS mode now: read switches it to Bulk-Only if it has that mode" : "not supported",
                   !mounted ? "unknown" : mounted.count ? [mounted componentsJoinedByString:@", "].UTF8String : "nothing");
        }
        IOObjectRelease(d);
    }
    if (!shown) printf("No USB mass-storage device found.\n");
    return 0;
}

// MARK: USB

@interface USBPipe : NSObject <BPPipe>
@property IOUSBHostDevice *device;
@property IOUSBHostInterface *interface;
@property IOUSBHostPipe *input, *output;
@property NSUInteger interfaceNumber;
@end

@implementation USBPipe
- (IOReturn)bulkIn:(BOOL)in data:(NSMutableData *)data done:(NSUInteger *)done timeout:(NSTimeInterval)timeout {
    NSError *error = nil;
    BOOL ok = [(in ? self.input : self.output) sendIORequestWithData:data bytesTransferred:done
                                                   completionTimeout:timeout error:&error];
    return ok ? kIOReturnSuccess : error ? (IOReturn)error.code : kIOReturnError;
}
- (IOReturn)clearStallIn:(BOOL)in {
    NSError *error = nil;
    return [(in ? self.input : self.output) clearStallWithError:&error] ? kIOReturnSuccess
         : error ? (IOReturn)error.code : kIOReturnError;
}
- (IOReturn)resetBridge {
    IOUSBDeviceRequest request = { .bmRequestType = 0x21, .bRequest = 0xff, .wValue = 0,
                                   .wIndex = (uint16_t)self.interfaceNumber, .wLength = 0 };
    NSError *error = nil;
    return [self.interface sendDeviceRequest:request data:nil bytesTransferred:NULL completionTimeout:5 error:&error]
         ? kIOReturnSuccess : error ? (IOReturn)error.code : kIOReturnError;
}

/// Takes the device from macOS and opens its Bulk-Only interface. Returns why it could not, or nil.
- (NSString *)open:(io_service_t)service {
    NSError *error = nil;
    IOObjectRetain(service);    // the object releases the reference it is given
    self.device = [[IOUSBHostDevice alloc] initWithIOService:service options:IOUSBHostObjectInitOptionsDeviceCapture
                                                       queue:nil error:&error interestHandler:nil];
    if (!self.device) return [NSString stringWithFormat:@"macOS would not hand the bridge over: %@", error];
    const IOUSBConfigurationDescriptor *config = self.device.configurationDescriptor;
    if (!config) config = [self.device configurationDescriptorWithIndex:0 error:&error];
    if (!config) return @"The bridge has no readable configuration.";
    // Not registered for matching, so macOS's storage driver does not come back.
    const uint8_t configuration = config->bConfigurationValue;
    // Unconfigure first. It makes the bridge drop whatever mode and transfers macOS left it with.
    if (![self.device configureWithValue:0 matchInterfaces:NO error:&error])
        say([NSString stringWithFormat:@"   could not unconfigure the bridge, carrying on: %@", error.localizedDescription]);
    usleep(100000);
    NSMutableSet *stale = [NSMutableSet set];
    io_iterator_t children = 0;
    if (!IORegistryEntryGetChildIterator(self.device.ioService, kIOServicePlane, &children)) {
        io_registry_entry_t e;
        while ((e = IOIteratorNext(children))) { [stale addObject:@(entryID(e))]; IOObjectRelease(e); }
        IOObjectRelease(children);
    }
    if (![self.device configureWithValue:configuration matchInterfaces:NO error:&error])
        return [NSString stringWithFormat:@"Could not configure the bridge: %@", error];

    // Look the mode up in the bridge's own description: macOS may leave the interface in UAS mode.
    const IOUSBInterfaceDescriptor *bulkOnly = NULL, *each = NULL;
    while ((each = IOUSBGetNextInterfaceDescriptor(config, (const IOUSBDescriptorHeader *)each))) {
        say([NSString stringWithFormat:@"   offers interface %d, setting %d: class %02x/%02x/%02x", each->bInterfaceNumber,
             each->bAlternateSetting, each->bInterfaceClass, each->bInterfaceSubClass, each->bInterfaceProtocol]);
        if (!bulkOnly && each->bInterfaceClass == 8 && each->bInterfaceSubClass == 6 && each->bInterfaceProtocol == 0x50) bulkOnly = each;
    }
    if (!bulkOnly) return @"The bridge offers no Bulk-Only SCSI interface.";
    const uint8_t wantedInterface = bulkOnly->bInterfaceNumber, wantedSetting = bulkOnly->bAlternateSetting;

    io_service_t found = 0;
    for (int attempt = 0; attempt < 100 && !found; attempt++) {
        io_iterator_t it = 0;
        if (!IORegistryEntryGetChildIterator(self.device.ioService, kIOServicePlane, &it)) {
            io_registry_entry_t e;
            while ((e = IOIteratorNext(it))) {
                if (!found && IOObjectConformsTo(e, "IOUSBHostInterface") && number(e, @"bInterfaceNumber") == wantedInterface &&
                    // One from before the change is going away; settle for it only if no other comes.
                    (attempt > 50 || ![stale containsObject:@(entryID(e))])) found = e;
                else IOObjectRelease(e);
            }
            IOObjectRelease(it);
        }
        if (!found) usleep(20000);
    }
    if (!found) return @"macOS did not publish the bridge's interface.";
    self.interfaceNumber = wantedInterface;
    self.interface = [[IOUSBHostInterface alloc] initWithIOService:found options:IOUSBHostObjectInitOptionsNone
                                                            queue:nil error:&error interestHandler:nil];
    if (!self.interface) return [NSString stringWithFormat:@"Could not open the bridge's interface: %@", error];
    if (self.interface.interfaceDescriptor->bAlternateSetting != wantedSetting) {
        say([NSString stringWithFormat:@"   switching from setting %d to %d (Bulk-Only)",
             self.interface.interfaceDescriptor->bAlternateSetting, wantedSetting]);
        if (![self.interface selectAlternateSetting:wantedSetting error:&error])
            return [NSString stringWithFormat:@"Could not switch the bridge to Bulk-Only: %@", error];
    }

    const IOUSBConfigurationDescriptor *c = self.interface.configurationDescriptor;
    const IOUSBInterfaceDescriptor *i = self.interface.interfaceDescriptor;
    if (i->bAlternateSetting != wantedSetting || i->bInterfaceProtocol != 0x50) return @"The bridge did not switch to Bulk-Only.";
    const IOUSBEndpointDescriptor *e = NULL;
    while ((e = IOUSBGetNextEndpointDescriptor(c, i, (const IOUSBDescriptorHeader *)e))) {
        if ((e->bmAttributes & 3) != 2) continue;
        IOUSBHostPipe *pipe = [self.interface copyPipeWithAddress:e->bEndpointAddress error:&error];
        if (!pipe) return [NSString stringWithFormat:@"Could not open endpoint 0x%02x: %@", e->bEndpointAddress, error];
        if (e->bEndpointAddress & 0x80) { if (!self.input) self.input = pipe; }
        else if (!self.output) self.output = pipe;
    }
    return self.input && self.output ? nil : @"The bridge has no pair of bulk endpoints.";
}

/// Restarts the USB device, as if it had been unplugged, and takes it over again.
- (NSString *)restart {
    io_service_t old = self.device.ioService;
    const uint64_t oldID = entryID(old);
    const int vendor = number(old, @"idVendor"), product = number(old, @"idProduct"), location = number(old, @"locationID");
    NSError *error = nil;
    if (![self.device resetWithError:&error]) return [NSString stringWithFormat:@"The restart failed: %@", error];
    [self close];
    for (int attempt = 0; attempt < 2000 && !interrupted; attempt++) {
        io_service_t fresh = 0;
        for (NSNumber *n in devices(vendor, product)) {
            io_service_t d = n.unsignedIntValue;
            if (!fresh && entryID(d) != oldID && number(d, @"locationID") == location) fresh = d; else IOObjectRelease(d);
        }
        if (fresh) {
            NSArray *mounted = mountedVolumes(fresh);
            NSString *problem = !mounted || mounted.count ? @"macOS got to the disk first, so it was left alone." : [self open:fresh];
            IOObjectRelease(fresh);
            return problem;
        }
        usleep(5000);
    }
    return @"The bridge did not come back after the restart.";
}

/// Gives the bridge back. macOS resets it and attaches its own drivers again.
- (void)close {
    self.input = self.output = nil;
    [self.interface destroy];
    [self.device destroy];
    self.interface = nil;
    self.device = nil;
}
@end

// MARK: Reading

static io_service_t waitForNew(int vendor, int product) {
    NSMutableSet *known = [NSMutableSet set];
    for (NSNumber *n in devices(vendor, product)) {
        uint64_t id = 0;
        IORegistryEntryGetRegistryEntryID(n.unsignedIntValue, &id);
        [known addObject:@(id)];
        IOObjectRelease(n.unsignedIntValue);
    }
    if (known.count) printf("It is plugged in now. Unplug it, then plug it back in.\n");
    else printf("Plug the bridge in now. Control-C stops.\n");
    while (!interrupted) {
        io_service_t fresh = 0;
        for (NSNumber *n in devices(vendor, product)) {
            io_service_t d = n.unsignedIntValue;
            uint64_t id = 0;
            IORegistryEntryGetRegistryEntryID(d, &id);
            if (!fresh && ![known containsObject:@(id)]) fresh = d; else IOObjectRelease(d);
        }
        if (fresh) return fresh;
        usleep(20000);
    }
    return 0;
}

/// Root is needed only to take the bridge. Everything after that runs as the person who used sudo.
static BOOL dropRoot(void) {
    if (geteuid() != 0) return YES;
    const char *uid = getenv("SUDO_UID"), *gid = getenv("SUDO_GID");
    if (!uid || !gid) return YES;       // a real root login: there is nobody to become
    uid_t u = (uid_t)strtoul(uid, NULL, 10);
    gid_t g = (gid_t)strtoul(gid, NULL, 10);
    if (u == 0) return YES;
    struct passwd *who = getpwuid(u);
    return who && !initgroups(who->pw_name, (int)g) && !setgid(g) && !setuid(u) && geteuid() == u;
}

static int readDrive(int vendor, int product, BOOL wait, BOOL yes, NSTimeInterval timeout, NSString *out) {
    if (geteuid() != 0) return fail(@"macOS lets only root take a USB device over. Run it with sudo.");
    if (!yes) {
        printf("This takes %04x:%04x away from macOS until it finishes. Its disks disappear, then come back.\n"
               "Only read commands are sent. Continue? [y/N] ", vendor, product);
        fflush(stdout);
        char answer[16] = "";
        if (!fgets(answer, sizeof answer, stdin) || (answer[0] != 'y' && answer[0] != 'Y')) return fail(@"Stopped. Nothing was changed.");
    }
    struct sigaction action = { .sa_handler = onSignal };
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);

    io_service_t service = 0;
    if (wait) {
        service = waitForNew(vendor, product);
        if (!service) return fail(@"Stopped. Nothing was changed.");
    } else {
        NSArray *all = devices(vendor, product);
        if (all.count != 1) {
            for (NSNumber *n in all) IOObjectRelease(n.unsignedIntValue);
            return fail(all.count ? @"More than one of these is attached. Leave only one plugged in." : @"No such USB device. Try: smartprobe list");
        }
        service = [all[0] unsignedIntValue];
    }
    started = [NSDate date];
    journal = [NSMutableString string];
    say([NSString stringWithFormat:@"smartprobe %@, bridge %04x:%04x, revision %04x, macOS %@", kVersion, vendor, product, number(service, @"bcdDevice"),
         NSProcessInfo.processInfo.operatingSystemVersionString]);

    NSString *refusal = nil;
    // A device that has only just appeared may not have its interfaces yet; opening it checks them.
    if (!wait && !storageProtocols(service).count) refusal = @"That USB device is not a disk or a disk bridge.";
    NSArray *mounted = mountedVolumes(service);
    if (!mounted) refusal = @"Could not tell whether a volume is mounted from it, so it was left alone.";
    else if (mounted.count) refusal = [NSString stringWithFormat:@"Eject these first: %@", [mounted componentsJoinedByString:@", "]];
    if (refusal) { IOObjectRelease(service); return fail(refusal); }

    NSMutableDictionary<NSString *, NSData *> *pages = [NSMutableDictionary dictionary];
    NSString *verdict = nil;
    USBPipe *pipe = [USBPipe new];
    NSString *problem = [pipe open:service];
    IOObjectRelease(service);
    if (problem) {
        say(problem);
    } else {
        say(@"bridge taken over; macOS's disk driver is detached");
        BPSession *transport = [[BPSession alloc] initWithPipe:pipe timeout:timeout log:^(NSString *line) { say(line); }];
        int hangs = 0;
        for (int c = 0; c < BPCommandCount && !interrupted; c++) {
            NSData *page = nil, *sense = nil;
            NSDate *before = [NSDate date];
            say([NSString stringWithFormat:@"-> %@", BPCommandName(c)]);
            BPResult result = [transport run:c page:&page sense:&sense];
            NSMutableString *line = [NSMutableString stringWithFormat:@"   %@ after %.3f s", BPResultName(result), -before.timeIntervalSinceNow];
            if (sense) {
                [line appendString:@", sense"];
                const uint8_t *s = sense.bytes;
                for (NSUInteger i = 0; i < MIN(sense.length, 22u); i++) [line appendFormat:@" %02x", s[i]];
            }
            if (c == BPStatus && (verdict = BPVerdict(sense))) [line appendFormat:@" (drive's verdict: %@)", verdict];
            say(line);
            if (page && BPCommandFile(c)) pages[BPCommandFile(c)] = page;
            if (result == BPTimeout || result == BPTransport) {
                hangs++;
                if (hangs == 2 && c == BPIdentify) {
                    say(@"   restarting the USB device and taking it over again");
                    if ((problem = [pipe restart])) { say(problem); break; }
                    c--;
                    continue;
                }
                if (hangs >= 2) { say(@"stopping: the bridge is not recovering"); break; }
                say(@"   trying a bridge reset");
                if (![transport recover]) { say(@"the reset failed: stopping"); break; }
                if (c == BPIdentify) c--;       // nothing else is useful without it
            }
        }
        if (interrupted) say(@"stopped by you");
    }
    [pipe close];
    say(@"bridge given back to macOS");

    // Files and the decoder are handled without root.
    if (!dropRoot()) return fail(@"Could not give up root, so nothing was saved.");
    umask(077);
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:NO attributes:nil error:&error])
        return fail([NSString stringWithFormat:@"Could not create %@: %@", out, error.localizedDescription]);
    if (verdict) pages[@"health.txt"] = [[verdict stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    pages[@"smartprobe-log.txt"] = [journal dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *name in pages) {
        if (![pages[name] writeToFile:[out stringByAppendingPathComponent:name] options:NSDataWritingWithoutOverwriting error:&error])
            return fail([NSString stringWithFormat:@"Could not save %@: %@", name, error.localizedDescription]);
    }
    printf("\nSaved in %s\n", out.UTF8String);
    if (!pages[@"identify.bin"]) {
        printf("The drive could not be identified. smartprobe-log.txt shows where it stopped.\n");
        return 1;
    }
    NSString *decoder = @"/Applications/USBSmart.app/Contents/MacOS/usbsmart";
    if ([NSFileManager.defaultManager isExecutableFileAtPath:decoder]) {
        printf("\n");
        fflush(stdout);
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:decoder];
        task.arguments = @[@"--decode", out];
        if ([task launchAndReturnError:&error]) [task waitUntilExit];
    } else {
        printf("Install USBSmart to decode it: usbsmart --decode %s\n", out.UTF8String);
    }
    return pages[@"smart-data.bin"] ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = 1; i < argc; i++) [args addObject:@(argv[i]) ?: @""];
        NSString *verb = args.firstObject;
        if (args.count == 1 && [verb isEqual:@"list"]) return list();
        if (args.count == 1 && [verb isEqual:@"--version"]) { printf("smartprobe %s\n", kVersion.UTF8String); return 0; }
        if (!verb || [verb isEqual:@"--help"] || [verb isEqual:@"-h"]) { fputs(kUsage.UTF8String, stdout); return verb ? 0 : 2; }
        BOOL wait = NO, yes = NO, bad = ![verb isEqual:@"read"];
        double timeout = 15;
        NSString *id = nil, *out = nil;
        for (NSUInteger i = 1; i < args.count && !bad; i++) {
            NSString *a = args[i];
            if ([a isEqual:@"--wait"]) wait = YES;
            else if ([a isEqual:@"--yes"]) yes = YES;
            else if ([a isEqual:@"--timeout"] && i + 1 < args.count) {
                NSScanner *scan = [NSScanner scannerWithString:args[++i]];
                bad = ![scan scanDouble:&timeout] || !scan.atEnd || !(timeout >= 1 && timeout <= 120);
            }
            else if ([a isEqual:@"--out"] && i + 1 < args.count) out = args[++i];
            else if (![a hasPrefix:@"-"] && !id) id = a;
            else bad = YES;
        }
        NSRange whole = id ? [id rangeOfString:@"^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$" options:NSRegularExpressionSearch] : NSMakeRange(NSNotFound, 0);
        if (bad || whole.location == NSNotFound) { fputs(kUsage.UTF8String, stderr); return 2; }
        if (!out) {
            NSDateFormatter *f = [NSDateFormatter new];
            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            f.dateFormat = @"yyyyMMdd-HHmmss";
            out = [@"smartprobe-" stringByAppendingString:[f stringFromDate:[NSDate date]]];
        }
        return readDrive((int)strtol(id.UTF8String, NULL, 16), (int)strtol(id.UTF8String + 5, NULL, 16), wait, yes, timeout, out);
    }
}
