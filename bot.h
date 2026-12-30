// SCSI over USB Bulk-Only Transport, limited to the read-only commands in bot.m.
#import <Foundation/Foundation.h>

typedef NS_ENUM(int, BPResult) {
    BPOK = 0,          // the command completed with good status
    BPCheck,           // the bridge or drive refused it (check condition); see sense
    BPShort,           // completed, but with less data than asked for
    BPTimeout,         // no answer in time
    BPTransport,       // USB error or a malformed reply
    BPRefused,         // not on the list of allowed commands; nothing was sent
};

typedef NS_ENUM(int, BPCommand) {
    BPIdentify, BPReadData, BPThresholds, BPStatus, BPLog0, BPLog1, BPLog6, BPLog9, BPCommandCount
};

/// The USB operations the protocol needs. The tests replace them with a simulated bridge.
@protocol BPPipe
/// One bulk transfer. `done` is the byte count. Returns 0 or an IOReturn.
- (IOReturn)bulkIn:(BOOL)in data:(NSMutableData *)data done:(NSUInteger *)done timeout:(NSTimeInterval)timeout;
- (IOReturn)clearStallIn:(BOOL)in;
/// Bulk-Only Mass Storage Reset.
- (IOReturn)resetBridge;
@end

@interface BPSession : NSObject
- (instancetype)initWithPipe:(id<BPPipe>)pipe timeout:(NSTimeInterval)timeout log:(void (^)(NSString *))log;
/// Runs one command. `page` gets its 512 bytes, or nil. `sense` gets the sense data, or nil.
- (BPResult)run:(BPCommand)command page:(NSData **)page sense:(NSData **)sense;
/// Bridge reset plus clearing both endpoints. NO if any step failed.
- (BOOL)recover;
@end

NSString *BPCommandName(BPCommand command);
NSString *BPCommandFile(BPCommand command);
NSString *BPResultName(BPResult result);
NSData *BPCommandCDB(BPCommand command);
BOOL BPAllowed(NSData *cdb);
/// @"passed", @"failed" or nil, from the registers SMART RETURN STATUS leaves in the sense data.
NSString *BPVerdict(NSData *sense);
