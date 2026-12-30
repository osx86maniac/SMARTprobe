// The protocol against a simulated bridge. No hardware.
#import "bot.h"
#import <IOKit/IOReturn.h>

typedef NS_ENUM(int, Mode) { Healthy, HangData, HangStatus, StallCheck, ShortData, Residue, WrongTag, HangSense };

@interface Fake : NSObject <BPPipe>
@property Mode mode;
@property int commands, resets, clears;
@property NSMutableArray<NSData *> *sent;
@end
@implementation Fake { uint32_t _tag, _length; uint8_t _op; BOOL _dataDue, _check, _stalled; }
- (instancetype)init { if ((self = [super init])) _sent = [NSMutableArray array]; return self; }
- (IOReturn)bulkIn:(BOOL)in data:(NSMutableData *)data done:(NSUInteger *)done timeout:(NSTimeInterval)t {
    uint8_t *b = data.mutableBytes;
    if (!in) {
        NSCAssert(data.length == 31 && memcmp(b, "USBC", 4) == 0, @"CBW");
        memcpy(&_tag, b + 4, 4); memcpy(&_length, b + 8, 4);
        NSCAssert(b[12] == (_length ? 0x80 : 0), @"direction");
        _op = b[15]; self.commands++;
        [self.sent addObject:[NSData dataWithBytes:b + 15 length:b[14]]];
        _dataDue = _length > 0; _check = _op == 0x85 && (self.mode == StallCheck || self.mode == HangSense || b[17] == 0x20);
        *done = 31; return 0;
    }
    if (_dataDue) {
        _dataDue = NO;
        if (self.mode == HangData || (self.mode == HangSense && _op == 0x03)) return kIOReturnTimeout;
        if (_check) { _stalled = YES; *done = 0; return (IOReturn)0xe0005000; }
        if (_op == 0x03) { uint8_t s[32] = {0x70, 0, 1, 0, 0, 0, 0, 10, 0, 0, 0x4f, 0xc2, 0, 0x1d}; memcpy(b, s, 32); *done = 32; return 0; }
        memset(b, 0xab, data.length); *done = self.mode == ShortData ? 100 : data.length; return 0;
    }
    if (self.mode == HangStatus) return kIOReturnTimeout;
    NSCAssert(!_stalled, @"endpoint left stalled");
    NSCAssert(data.length == 13, @"CSW");
    memcpy(b, "USBS", 4); uint32_t tag = self.mode == WrongTag ? _tag + 1 : _tag; memcpy(b + 4, &tag, 4);
    uint32_t residue = self.mode == Residue ? 12 : 0; memcpy(b + 8, &residue, 4);
    b[12] = _check; *done = 13; return 0;
}
- (IOReturn)clearStallIn:(BOOL)in { self.clears++; if (in) _stalled = NO; return 0; }
- (IOReturn)resetBridge { self.resets++; return 0; }
@end

static int failures;
#define CHECK(c) do { if (!(c)) { failures++; printf("FAIL line %d: %s\n", __LINE__, #c); } } while (0)

static BPResult one(Mode m, BPCommand c, NSData **page, NSData **sense, Fake **out) {
    Fake *f = [Fake new]; f.mode = m; if (out) *out = f;
    return [[[BPSession alloc] initWithPipe:f timeout:1 log:^(NSString *l) {}] run:c page:page sense:sense];
}

int main(void) {
    @autoreleasepool {
        NSData *page, *sense; Fake *f;
        CHECK(one(Healthy, BPIdentify, &page, &sense, &f) == BPOK && page.length == 512 && !sense && f.commands == 1);
        CHECK(one(Healthy, BPStatus, &page, &sense, &f) == BPCheck && !page && [BPVerdict(sense) isEqual:@"passed"]);
        CHECK(one(HangData, BPIdentify, &page, &sense, &f) == BPTimeout && !page && f.commands == 1);
        CHECK(one(HangStatus, BPIdentify, &page, &sense, &f) == BPTimeout && !page);
        CHECK(one(StallCheck, BPReadData, &page, &sense, &f) == BPCheck && !page && sense.length == 32 && f.clears == 1);
        CHECK(one(ShortData, BPReadData, &page, &sense, &f) == BPShort && !page);
        CHECK(one(Residue, BPReadData, &page, &sense, &f) == BPShort && !page);
        CHECK(one(WrongTag, BPReadData, &page, &sense, &f) == BPTransport && !page);
        CHECK(one(HangSense, BPReadData, &page, &sense, &f) == BPTimeout && !page && !sense);

        // Only the listed commands pass, and changing any byte of one is refused.
        for (int c = 0; c < BPCommandCount; c++) {
            NSData *cdb = BPCommandCDB(c);
            CHECK(BPAllowed(cdb));
            for (int i = 0; i < 16; i++) for (int v = 0; v < 256; v++) {
                NSMutableData *m = [cdb mutableCopy]; ((uint8_t *)m.mutableBytes)[i] = (uint8_t)v;
                if (![m isEqual:cdb] && BPAllowed(m)) {
                    BOOL listed = NO;
                    for (int k = 0; k < BPCommandCount; k++) listed |= [m isEqual:BPCommandCDB(k)];
                    CHECK(listed);
                }
            }
        }
        const uint8_t write10[] = {0x2a, 0, 0, 0, 0, 0, 0, 0, 1, 0};
        CHECK(!BPAllowed([NSData dataWithBytes:write10 length:10]));

        const uint8_t bad[] = {0x72, 0, 0, 0, 0, 0, 0, 14, 0x09, 0x0c, 0, 0, 0, 0, 0, 0, 0, 0xf4, 0, 0x2c, 0, 0};
        CHECK([BPVerdict([NSData dataWithBytes:bad length:22]) isEqual:@"failed"]);
        CHECK(!BPVerdict([NSData dataWithBytes:bad length:15]) && !BPVerdict(nil));
        for (int i = 0; i < 200000; i++) {      // hostile sense data must not read out of bounds
            uint8_t s[32]; arc4random_buf(s, 32); s[0] = 0x70 + arc4random_uniform(4);
            BPVerdict([NSData dataWithBytes:s length:arc4random_uniform(33)]);
        }
        printf(failures ? "%d checks failed\n" : "all checks passed\n", failures);
        return failures != 0;
    }
}
