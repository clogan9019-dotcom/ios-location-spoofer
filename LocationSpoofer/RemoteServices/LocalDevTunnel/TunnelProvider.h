//
//  TunnelProvider.h
//  LocalDevTunnel (NetworkExtension target)
//
//  A packet tunnel that exists for one reason: to give the app a TCP path to
//  10.7.0.1, so it can speak to the device's own remotepairingd without a Mac
//  and without the lockdownd socket. This is the shape LocSim and StikDebug use.
//
//  THIS FILE IS NOT COMPILED BY THE APP TARGET. It belongs in a separate
//  app-extension target, which has to be created in Xcode because it needs its
//  own Info.plist NSExtension dictionary, its own entitlements, an app group and
//  the com.apple.developer.networking.networkextension entitlement. See
//  RemoteServices/README.md, "Wiring the extension target", for the exact steps
//  and for why it is left undone here.
//

#ifndef LocalDevTunnelProvider_h
#define LocalDevTunnelProvider_h

#import <NetworkExtension/NetworkExtension.h>

@interface LocalDevTunnelProvider : NEPacketTunnelProvider
@end

#endif /* LocalDevTunnelProvider_h */
