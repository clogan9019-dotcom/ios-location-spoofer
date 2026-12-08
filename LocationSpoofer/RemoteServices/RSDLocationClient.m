//
//  RSDLocationClient.m
//  LocationSpoofer / RemoteServices
//

#import "RSDLocationClient.h"
#import "RSDConnection.h"
#import "../FileLogger.h"

#import <sys/stat.h>
#import <unistd.h>

// Candidate pairing records. The first is what the user can supply without a
// jailbreak; the others exist only on a device where the app has escaped its
// sandbox and can read root-owned lockdown state.
static NSString *const kPairingCandidates[] = {
    nil,  // filled in at runtime with Documents/pairing.plist
    @"/var/root/Library/Lockdown/pair_records",
    @"/var/mobile/Library/Lockdown/pair_records",
};
static const size_t kPairingCandidateCount = sizeof(kPairingCandidates) / sizeof(kPairingCandidates[0]);

// Candidate Remote Service Discovery endpoints. remotepairingd has moved
// between releases; these are the locations worth probing, not a guarantee.
static NSString *const kRSDEndpoints[] = {
    @"/var/run/remotepairingd.sock",
    @"/var/run/remote/xpc",
    @"/var/run/lockdown/remote/xpc",
};
static const size_t kRSDEndpointCount = sizeof(kRSDEndpoints) / sizeof(kRSDEndpoints[0]);

@implementation RSDLocationClient

// ── Discovery ─────────────────────────────────────────────────────────────

+ (NSString *)documentsPairingPath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES);
    NSString *documents = [paths firstObject];
    return documents ? [documents stringByAppendingPathComponent:@"pairing.plist"] : nil;
}

/// First readable pairing record, or nil.
+ (NSString *)findPairingRecord {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *candidate = [self documentsPairingPath];
    if (candidate && [fm fileExistsAtPath:candidate]) return candidate;

    for (size_t i = 1; i < kPairingCandidateCount; i++) {
        NSString *dir = kPairingCandidates[i];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) continue;
        NSArray<NSString *> *entries =
            [fm contentsOfDirectoryAtPath:dir error:NULL] ?: @[];
        for (NSString *entry in entries) {
            if (![entry.pathExtension isEqualToString:@"plist"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:entry];
            if ([fm isReadableFileAtPath:full]) return full;
        }
    }
    return nil;
}

/// Endpoints that exist on disk right now. Logged so a support request can show
/// what this build actually saw on that device.
+ (NSArray<NSString *> *)probedEndpoints {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    for (size_t i = 0; i < kRSDEndpointCount; i++) {
        NSString *path = kRSDEndpoints[i];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDir]) continue;

        if (!isDir) {
            [found addObject:path];
            continue;
        }
        // Directory of per-connection sockets; probe one level down.
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:path error:NULL] ?: @[];
        for (NSString *entry in entries) {
            NSString *child = [path stringByAppendingPathComponent:entry];
            BOOL childIsDir = NO;
            if ([fm fileExistsAtPath:child isDirectory:&childIsDir] && !childIsDir) {
                [found addObject:child];
            } else if (childIsDir) {
                NSString *leaf = [child stringByAppendingPathComponent:@"remote"];
                if ([fm fileExistsAtPath:leaf]) [found addObject:leaf];
            }
        }
    }
    return found;
}

// ── Status ────────────────────────────────────────────────────────────────

+ (RSDStatus)statusWithExplanation:(NSString **)explanation {
    NSArray<NSString *> *endpoints = [self probedEndpoints];
    filelog_fmt("[rsd] probed %lu endpoint(s)", (unsigned long)endpoints.count);
    for (NSString *endpoint in endpoints) {
        filelog_fmt("[rsd]   found %s", endpoint.UTF8String);
    }

    NSString *pairing = [self findPairingRecord];
    filelog_fmt("[rsd] pairing record: %s", pairing ? pairing.UTF8String : "(none)");

    if (!pairing) {
        if (explanation) {
            *explanation =
                @"The self-sufficient route needs a pairing record and none was found. "
                 "Put one at Documents/pairing.plist (this app reads it read-only), or keep "
                 "using the Developer Disk Image route, which needs no pairing.";
        }
        return RSDStatusNoPairingRecord;
    }

    if (endpoints.count == 0) {
        if (explanation) {
            *explanation =
                @"A pairing record exists but no Remote Service Discovery socket is present "
                 "on this device. remotepairingd only exposes one while developer services "
                 "are active, normally started by the local tunnel.";
        }
        return RSDStatusNoEndpoint;
    }

    // Transport reachability is cheap and worth reporting precisely, because it
    // separates "wrong path" from "right path, protocol not built".
    for (NSString *endpoint in endpoints) {
        RSDConnection *connection = [[RSDConnection alloc] initWithSocketPath:endpoint];
        RSDResult result = [connection openWithTimeout:1.0];
        if (result == RSDResultOK) {
            filelog_fmt("[rsd] transport reached %s", endpoint.UTF8String);
            [connection close];
            if (explanation) {
                *explanation =
                    @"Transport to remotepairingd works, but the RPPairing handshake and the "
                     "DTX layer that invokes DVTLocationSimulationService are not implemented "
                     "in this build. See LocationSpoofer/RemoteServices/README.md for exactly "
                     "what remains. Use the Developer Disk Image route meanwhile.";
            }
            return RSDStatusEndpointReached;
        }
        [connection close];
    }

    if (explanation) {
        *explanation =
            @"Socket paths exist but none accepted a connection. remotepairingd is probably "
             "not running; the local tunnel has to be up before this route can work.";
    }
    return RSDStatusNoEndpoint;
}

// ── Location ──────────────────────────────────────────────────────────────

+ (BOOL)setLatitude:(double)latitude longitude:(double)longitude error:(NSString **)error {
    filelog_fmt("[rsd] setLatitude(%.6f, %.6f) requested", latitude, longitude);

    NSString *why = nil;
    RSDStatus status = [self statusWithExplanation:&why];

    // No success path exists yet. Reporting YES here would be exactly the kind
    // of fake success this branch exists to remove, so refuse and say why.
    switch (status) {
        case RSDStatusEndpointReached:
        case RSDStatusScaffoldOnly:
            if (error) {
                *error = [NSString stringWithFormat:
                    @"The RSD route is scaffolding only in this build: %@", why];
            }
            break;
        case RSDStatusNoPairingRecord:
        case RSDStatusNoEndpoint:
        default:
            if (error) *error = why ?: @"The RSD route is unavailable.";
            break;
    }

    filelog("[rsd] setLatitude refused: DTX layer not implemented");
    return NO;
}

+ (BOOL)clearWithError:(NSString **)error {
    if (error) {
        *error = @"The RSD route is scaffolding only in this build; there is no session to clear.";
    }
    return NO;
}

@end
