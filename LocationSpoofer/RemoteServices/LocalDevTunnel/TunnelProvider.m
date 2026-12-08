//
//  TunnelProvider.m
//  LocalDevTunnel (NetworkExtension target)
//
//  Not part of the app target — see TunnelProvider.h and the module README.
//

#import "TunnelProvider.h"

// The bridge address. 10.7.0.1 is the conventional loopback-to-self address
// used by this family of tools; nothing on the real network uses it, and the
// tunnel routes only this single host so ordinary traffic is untouched.
static NSString *const kBridgeIPv4Address = @"10.7.0.1";
static NSString *const kLocalIPv4Address  = @"10.7.0.2";
static NSString *const kBridgeIPv6Address = @"fd00:7::1";
static NSString *const kLocalIPv6Address  = @"fd00:7::2";

@implementation LocalDevTunnelProvider

- (void)startTunnelWithOptions:(NSDictionary<NSString *, NSObject *> *)options
             completionHandler:(void (^)(NSError *_Nullable))completionHandler {

    NEPacketTunnelNetworkSettings *settings = [self bridgeSettings];

    __weak typeof(self) weakSelf = self;
    [self setTunnelNetworkSettings:settings completionHandler:^(NSError *error) {
        if (error) {
            completionHandler(error);
            return;
        }
        [weakSelf startPacketPumpWithCompletionHandler:completionHandler];
    }];
}

- (void)stopTunnelWithReason:(NEProviderStopReason)reason
           completionHandler:(void (^)(void))completionHandler {
    // Nothing to tear down beyond the packet flow, which the system closes.
    completionHandler();
}

/// Routes exactly one host into the tunnel. Everything else stays on the
/// device's normal path, so enabling this does not capture the user's traffic.
- (NEPacketTunnelNetworkSettings *)bridgeSettings {
    NEPacketTunnelNetworkSettings *settings =
        [[NEPacketTunnelNetworkSettings alloc] initWithTunnelRemoteAddress:kBridgeIPv4Address];

    NEIPv4Settings *ipv4 = [[NEIPv4Settings alloc]
        initWithAddresses:@[kLocalIPv4Address]
              subnetMasks:@[@"255.255.255.255"]];
    ipv4.includedRoutes = @[[NEIPv4Route routeWithNetworkAddress:kBridgeIPv4Address
                                                      subnetMask:@"255.255.255.255"]];
    settings.IPv4Settings = ipv4;

    NEIPv6Settings *ipv6 = [[NEIPv6Settings alloc]
        initWithAddresses:@[kLocalIPv6Address]
     networkPrefixLengths:@[@128]];
    ipv6.includedRoutes = @[[NEIPv6Route routeWithNetworkAddress:kBridgeIPv6Address
                                             networkPrefixLength:@128]];
    settings.IPv6Settings = ipv6;

    settings.MTU = @1500;
    return settings;
}

/// The packet pump is where this route stops being scaffolding.
///
/// A TCP connection from the app to 10.7.0.1:<port> arrives here as raw IP
/// packets. Turning those into the byte stream that remotepairingd expects
/// needs a userland TCP implementation: handshake, sequence/ack bookkeeping,
/// retransmission, windowing, teardown. StikDebug ships one; this project does
/// not have one yet, and writing a half-correct one would corrupt the stream in
/// ways that are far harder to debug than a clean refusal.
///
/// So the tunnel refuses to run instead of silently blackholing the connection.
- (void)startPacketPumpWithCompletionHandler:(void (^)(NSError *_Nullable))completionHandler {
    NSError *notBuilt = [NSError errorWithDomain:@"LocalDevTunnel"
                                            code:1
                                        userInfo:@{
        NSLocalizedDescriptionKey:
            @"The local development tunnel is configured but its userland TCP stack is not "
             "implemented in this build, so it cannot carry the RSD connection yet. "
             "See LocationSpoofer/RemoteServices/README.md."
    }];
    completionHandler(notBuilt);
}

@end
