#import "bot.h"
#import <IOKit/IOReturn.h>

// Every command this tool can send to a drive is in this table, apart from REQUEST SENSE, which
// asks the bridge why the previous command was refused. All are reads. They are the commands
// USBSmart sends: ATA PASS-THROUGH (16) around IDENTIFY DEVICE and SMART reads.
typedef struct { const char *name, *file; uint8_t cdb[16]; } Entry;
static const Entry table[BPCommandCount] = {
    [BPIdentify]   = {"IDENTIFY DEVICE", "identify.bin",
                      {0x85, 0x08, 0x0e, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xec, 0}},
    [BPReadData]   = {"SMART READ DATA", "smart-data.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd0, 0, 1, 0, 0, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPThresholds] = {"SMART READ THRESHOLDS", "smart-thresholds.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd1, 0, 1, 0, 0, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPStatus]     = {"SMART RETURN STATUS", NULL,
                      {0x85, 0x06, 0x20, 0, 0xda, 0, 0, 0, 0, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPLog0]       = {"SMART READ LOG 00h (directory)", "log-00.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd5, 0, 1, 0, 0x00, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPLog1]       = {"SMART READ LOG 01h (errors)", "log-01.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd5, 0, 1, 0, 0x01, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPLog6]       = {"SMART READ LOG 06h (self-tests)", "log-06.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd5, 0, 1, 0, 0x06, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
    [BPLog9]       = {"SMART READ LOG 09h (selective)", "log-09.bin",
                      {0x85, 0x08, 0x0e, 0, 0xd5, 0, 1, 0, 0x09, 0, 0x4f, 0, 0xc2, 0, 0xb0, 0}},
};
enum { kSenseSize = 32, kCBWSize = 31, kCSWSize = 13 };
static const uint8_t requestSense[6] = {0x03, 0, 0, 0, kSenseSize, 0};

NSString *BPCommandName(BPCommand c) { return @(table[c].name); }
NSString *BPCommandFile(BPCommand c) { return table[c].file ? @(table[c].file) : nil; }
NSData *BPCommandCDB(BPCommand c) { return [NSData dataWithBytes:table[c].cdb length:16]; }
NSString *BPResultName(BPResult r) {
    return @[@"ok", @"refused by the bridge or drive", @"incomplete data", @"TIMED OUT", @"USB error", @"not allowed"][r];
}

BOOL BPAllowed(NSData *cdb) {
    if (cdb.length == 6) return memcmp(cdb.bytes, requestSense, 6) == 0;
    if (cdb.length != 16) return NO;
    for (int i = 0; i < BPCommandCount; i++) if (memcmp(cdb.bytes, table[i].cdb, 16) == 0) return YES;
    return NO;
}

NSString *BPVerdict(NSData *sense) {
    const uint8_t *s = sense.bytes;
    NSUInteger n = sense.length;
    int mid = -1, high = -1;
    if (n >= 14 && ((s[0] & 0x7f) == 0x70 || (s[0] & 0x7f) == 0x71)) {
        if (s[12] == 0x00 && s[13] == 0x1d) { mid = s[10]; high = s[11]; }
    } else if (n >= 8 && ((s[0] & 0x7f) == 0x72 || (s[0] & 0x7f) == 0x73)) {
        NSUInteger end = MIN(n, (NSUInteger)8 + s[7]);
        for (NSUInteger at = 8; at + 1 < end; at += (NSUInteger)s[at + 1] + 2) {
            if (s[at] == 0x09 && at + 12 <= end) { mid = s[at + 9]; high = s[at + 11]; break; }
        }
    }
    if (mid == 0x4f && high == 0xc2) return @"passed";
    if (mid == 0xf4 && high == 0x2c) return @"failed";
    return nil;
}

static void put32(uint8_t *p, uint32_t v) { p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24; }
static uint32_t get32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static BOOL isTimeout(IOReturn r) { return r == kIOReturnTimeout || r == (IOReturn)0xe0004051 /* kIOUSBTransactionTimeout */; }
static BOOL isStall(IOReturn r) { return r == (IOReturn)0xe0005000 /* kUSBHostReturnPipeStalled */ || r == (IOReturn)0xe000404f; }

@implementation BPSession {
    id<BPPipe> _pipe;
    NSTimeInterval _timeout;
    void (^_log)(NSString *);
    uint32_t _tag;
}

- (instancetype)initWithPipe:(id<BPPipe>)pipe timeout:(NSTimeInterval)timeout log:(void (^)(NSString *))log {
    if ((self = [super init])) { _pipe = pipe; _timeout = timeout; _log = log; }
    return self;
}

- (BPResult)failed:(IOReturn)r at:(NSString *)phase {
    _log([NSString stringWithFormat:@"    %@: %@ (0x%08x)", phase, isTimeout(r) ? @"timeout" : @"error", r]);
    return isTimeout(r) ? BPTimeout : BPTransport;
}

/// One command, one data-in phase, one status. A stall is cleared as the specification says.
- (BPResult)send:(NSData *)cdb length:(uint32_t)length data:(NSData **)out {
    *out = nil;
    if (!BPAllowed(cdb)) return BPRefused;

    NSMutableData *cbw = [NSMutableData dataWithLength:kCBWSize];
    uint8_t *w = cbw.mutableBytes;
    uint32_t tag = ++_tag;
    put32(w, 0x43425355);               // "USBC"
    put32(w + 4, tag);
    put32(w + 8, length);
    w[12] = length ? 0x80 : 0;          // data comes from the drive
    w[14] = (uint8_t)cdb.length;
    memcpy(w + 15, cdb.bytes, cdb.length);
    NSUInteger done = 0;
    IOReturn r = [_pipe bulkIn:NO data:cbw done:&done timeout:_timeout];
    if (r) return [self failed:r at:@"sending the command"];
    if (done != kCBWSize) return BPTransport;

    if (length) {
        NSMutableData *data = [NSMutableData dataWithLength:length];
        done = 0;
        r = [_pipe bulkIn:YES data:data done:&done timeout:_timeout];
        if (isStall(r)) {
            if ([_pipe clearStallIn:YES]) return BPTransport;
        } else if (r) {
            return [self failed:r at:@"reading the data"];
        }
        *out = [data subdataWithRange:NSMakeRange(0, MIN(done, (NSUInteger)length))];
    }

    NSMutableData *csw = [NSMutableData dataWithLength:kCSWSize];
    done = 0;
    r = [_pipe bulkIn:YES data:csw done:&done timeout:_timeout];
    if (isStall(r)) {
        if ([_pipe clearStallIn:YES]) return BPTransport;
        done = 0;
        r = [_pipe bulkIn:YES data:csw done:&done timeout:_timeout];
    }
    if (r) return [self failed:r at:@"reading the status"];
    const uint8_t *s = csw.bytes;
    if (done != kCSWSize || get32(s) != 0x53425355 || get32(s + 4) != tag || s[12] > 1) {
        _log(@"    the bridge's status reply was malformed");
        return BPTransport;
    }
    if (s[12] == 1) return BPCheck;
    // A residue means part of the buffer is padding, whatever the byte count says.
    return length && ((*out).length != length || get32(s + 8) != 0) ? BPShort : BPOK;
}

- (BPResult)run:(BPCommand)command page:(NSData **)page sense:(NSData **)sense {
    *page = nil; *sense = nil;
    NSData *data = nil, *senseData = nil;
    BPResult result = [self send:BPCommandCDB(command) length:command == BPStatus ? 0 : 512 data:&data];
    if (result == BPOK) *page = data;
    if (result != BPCheck) return result;
    BPResult asked = [self send:[NSData dataWithBytes:requestSense length:6] length:kSenseSize data:&senseData];
    if (asked == BPOK || asked == BPShort) *sense = senseData;
    // The bridge answered the command itself, but is not answering any more.
    else if (asked == BPTimeout || asked == BPTransport) return asked;
    return BPCheck;
}

- (BOOL)recover {
    IOReturn a = [_pipe resetBridge], b = [_pipe clearStallIn:YES], c = [_pipe clearStallIn:NO];
    _log([NSString stringWithFormat:@"    bridge reset 0x%08x, clear in 0x%08x, clear out 0x%08x", a, b, c]);
    return !a && !b && !c;
}
@end
