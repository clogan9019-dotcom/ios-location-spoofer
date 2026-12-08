//
//  RSDLocationClient.h
//  LocationSpoofer / RemoteServices
//
//  High-level facade for the self-sufficient route: reach the device's own
//  developer services (remotepairingd -> com.apple.instruments.dtservicehub ->
//  DVTLocationSimulationService) with no Mac attached.
//
//  This is the route LocSim and StikDebug use, and the only one that could
//  eventually avoid the "mount a Developer Disk Image from Xcode once" step.
//  It is a large subsystem; see RemoteServices/README.md for precisely which
//  layers are built and which are not.
//
//  Contract, and it is deliberate: nothing here reports success for a step it
//  did not perform. `setLatitude:longitude:error:` returns NO whenever the DTX
//  layer is not available, rather than returning YES into a silent failure.
//

#ifndef RSDLocationClient_h
#define RSDLocationClient_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(NSInteger, RSDStatus) {
    /// No pairing record found, so there is nothing to authenticate with.
    RSDStatusNoPairingRecord = 0,
    /// A pairing record exists but no Remote Service Discovery endpoint answered.
    RSDStatusNoEndpoint      = 1,
    /// Transport reached a peer, but the RPPairing handshake is not built.
    RSDStatusEndpointReached = 2,
    /// Scaffolding only: the DTX layer that actually sets a location is not
    /// implemented. This is the truthful state of the module.
    RSDStatusScaffoldOnly    = 3,
};

#ifdef __cplusplus
}
#endif

@interface RSDLocationClient : NSObject

/// Current state of the RSD route, with a plain-language explanation of what
/// is missing. Never returns a "ready" state unless setting a location works.
+ (RSDStatus)statusWithExplanation:(NSString **)explanation;

/// Locations this build looked at, for the log and for support requests.
+ (NSArray<NSString *> *)probedEndpoints;

/// Set a simulated location through dtservicehub.
///
/// Returns NO and fills *error with the exact reason. It does not fall back to
/// anything, and it does not touch locationd directly.
+ (BOOL)setLatitude:(double)latitude longitude:(double)longitude error:(NSString **)error;

/// Clear a location previously set through this client.
+ (BOOL)clearWithError:(NSString **)error;

@end
