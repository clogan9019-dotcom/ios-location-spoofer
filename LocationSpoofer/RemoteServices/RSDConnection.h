//
//  RSDConnection.h
//  LocationSpoofer / RemoteServices
//
//  Framed transport to a Remote Service Discovery endpoint.
//
//  Everything above this layer (RPPairing, the RemoteXPC handshake, DTX, and
//  finally DVTLocationSimulationService) is built on one primitive: a stream
//  where each message is a 4-byte big-endian length followed by that many
//  bytes of payload. For control messages the payload is a binary plist; for
//  DTX it is a raw DTX frame. This class implements that primitive and nothing
//  else, so it is the part of the RSD route that can be reasoned about and
//  reused without guessing at protocol details.
//
//  See RemoteServices/README.md for what is implemented, what is not, and why
//  the DTX layer is deliberately left returning RSDResultNotImplemented rather
//  than pretending to work.
//

#ifndef RSDConnection_h
#define RSDConnection_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(NSInteger, RSDResult) {
    RSDResultOK             =  0,
    RSDResultNoEndpoint     = -1,  // nothing listening at the given address
    RSDResultTransport      = -2,  // connect/send/recv failed at the socket
    RSDResultFraming        = -3,  // frame header or body was malformed
    RSDResultTimeout        = -4,  // peer did not answer inside the deadline
    RSDResultHandshake      = -5,  // peer answered, but not as expected
    RSDResultUnauthorized   = -6,  // pairing record rejected / required
    RSDResultNotImplemented = -7,  // deliberately not built yet; see README
};

typedef NS_ENUM(NSInteger, RSDTransportKind) {
    RSDTransportKindUnix = 0,
    RSDTransportKindTCP  = 1,
};

#ifdef __cplusplus
}
#endif

@interface RSDConnection : NSObject

@property (nonatomic, readonly) RSDTransportKind transportKind;
@property (nonatomic, readonly) BOOL connected;
@property (nonatomic, copy, readonly) NSString *endpointDescription;

/// Connect over AF_UNIX to a socket path (remotepairingd's service socket).
- (instancetype)initWithSocketPath:(NSString *)path;

/// Connect over TCP, which is what the local tunnel exposes (10.7.0.1:port).
- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port;

- (RSDResult)openWithTimeout:(NSTimeInterval)timeout;
- (void)close;

/// Send one length-prefixed binary plist message.
- (RSDResult)sendMessage:(NSDictionary *)message;

/// Receive one length-prefixed binary plist message. Returns nil on failure and
/// sets *error to the precise reason.
- (NSDictionary *)receiveMessageWithTimeout:(NSTimeInterval)timeout
                                      error:(RSDResult *)error;

/// Send one length-prefixed raw frame (used for DTX payloads).
- (RSDResult)sendFrame:(NSData *)payload;

/// Receive one length-prefixed raw frame.
- (NSData *)receiveFrameWithTimeout:(NSTimeInterval)timeout
                              error:(RSDResult *)error;

/// Plain-language reason for the last failure on this connection.
- (NSString *)lastError;

/// "connect to /var/run/remote/xpc/... failed: errno 2" style description.
+ (NSString *)describeResult:(RSDResult)result;

@end
