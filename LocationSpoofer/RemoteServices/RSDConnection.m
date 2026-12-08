//
//  RSDConnection.m
//  LocationSpoofer / RemoteServices
//

#import "RSDConnection.h"
#import "../FileLogger.h"

#include <stdarg.h>
#include <stdio.h>

#import <sys/socket.h>
#import <sys/un.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <poll.h>
#import <string.h>

static const uint32_t kRSDMaxFrame = 16u * 1024u * 1024u;  // 16 MiB ceiling

@implementation RSDConnection {
    int _fd;
    NSString *_socketPath;
    NSString *_host;
    uint16_t _port;
    NSString *_lastError;
}

- (instancetype)initWithSocketPath:(NSString *)path {
    if ((self = [super init])) {
        _fd = -1;
        _socketPath = [path copy];
    }
    return self;
}

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port {
    if ((self = [super init])) {
        _fd = -1;
        _host = [host copy];
        _port = port;
    }
    return self;
}

- (void)dealloc {
    [self close];
}

// ── Accessors ──────────────────────────────────────────────────────────────

- (RSDTransportKind)transportKind {
    return _socketPath ? RSDTransportKindUnix : RSDTransportKindTCP;
}

- (BOOL)connected {
    return _fd >= 0;
}

- (NSString *)endpointDescription {
    if (_socketPath) return _socketPath;
    return [NSString stringWithFormat:@"%@:%u", _host ?: @"?", _port];
}

- (NSString *)lastError {
    return _lastError ?: @"no error recorded";
}

+ (NSString *)describeResult:(RSDResult)result {
    switch (result) {
        case RSDResultOK:             return @"ok";
        case RSDResultNoEndpoint:     return @"no endpoint";
        case RSDResultTransport:      return @"transport failure";
        case RSDResultFraming:        return @"malformed frame";
        case RSDResultTimeout:        return @"timed out";
        case RSDResultHandshake:      return @"unexpected handshake reply";
        case RSDResultUnauthorized:   return @"pairing rejected";
        case RSDResultNotImplemented: return @"not implemented";
    }
    return @"unknown";
}

- (RSDResult)fail:(RSDResult)result format:(NSString *)format, ... {
    va_list ap;
    va_start(ap, format);
    NSString *detail = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    _lastError = detail;
    filelog_fmt("[rsd] %s -> %s", [self endpointDescription].UTF8String,
                detail.UTF8String ?: "");
    return result;
}

// ── Socket plumbing ────────────────────────────────────────────────────────

- (RSDResult)connectFD:(int)fd
                    to:(const struct sockaddr *)addr
                length:(socklen_t)addrlen
               timeout:(NSTimeInterval)timeout {
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, addr, addrlen);
    if (rc == 0) {
        fcntl(fd, F_SETFL, flags);
        return RSDResultOK;
    }
    if (errno != EINPROGRESS) {
        return [self fail:RSDResultNoEndpoint
                  format:@"connect to %@ failed: %s",
                         [self endpointDescription], strerror(errno)];
    }

    struct pollfd pfd = { .fd = fd, .events = POLLOUT };
    int pr = poll(&pfd, 1, (int)(timeout * 1000.0) + 1);
    if (pr == 0) {
        return [self fail:RSDResultTimeout
                  format:@"connect to %@ timed out after %.1fs",
                         [self endpointDescription], timeout];
    }
    if (pr < 0) {
        return [self fail:RSDResultTransport
                  format:@"poll during connect failed: %s", strerror(errno)];
    }

    int so_error = 0;
    socklen_t so_len = sizeof(so_error);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_error, &so_len) != 0 || so_error != 0) {
        return [self fail:RSDResultNoEndpoint
                  format:@"connect to %@ refused: %s",
                         [self endpointDescription], strerror(so_error ?: errno)];
    }

    fcntl(fd, F_SETFL, flags);
    return RSDResultOK;
}

- (RSDResult)openWithTimeout:(NSTimeInterval)timeout {
    if (_fd >= 0) return RSDResultOK;

    if (_socketPath) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            return [self fail:RSDResultTransport format:@"socket(): %s", strerror(errno)];
        }
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        const char *path = _socketPath.fileSystemRepresentation;
        if (!path || strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) {
            close(fd);
            return [self fail:RSDResultFraming format:@"socket path too long: %@", _socketPath];
        }
        RSDResult r = [self connectFD:fd to:(const struct sockaddr *)&addr
                               length:(socklen_t)sizeof(addr) timeout:timeout];
        if (r != RSDResultOK) { close(fd); return r; }
        _fd = fd;
        return RSDResultOK;
    }

    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    char service[8];
    snprintf(service, sizeof(service), "%u", _port);
    int gai = getaddrinfo(_host.UTF8String, service, &hints, &res);
    if (gai != 0 || !res) {
        return [self fail:RSDResultNoEndpoint
                  format:@"could not resolve %@: %s", _host, gai_strerror(gai)];
    }
    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) {
        freeaddrinfo(res);
        return [self fail:RSDResultTransport format:@"socket(): %s", strerror(errno)];
    }
    RSDResult r = [self connectFD:fd to:res->ai_addr length:(socklen_t)res->ai_addrlen
                           timeout:timeout];
    freeaddrinfo(res);
    if (r != RSDResultOK) { close(fd); return r; }
    _fd = fd;
    return RSDResultOK;
}

- (void)close {
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}

- (RSDResult)writeAll:(const void *)buffer length:(size_t)length {
    const uint8_t *bytes = (const uint8_t *)buffer;
    size_t written = 0;
    while (written < length) {
        ssize_t n = send(_fd, bytes + written, length - written, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return [self fail:RSDResultTransport
                      format:@"send() failed after %zu/%zu bytes: %s",
                             written, length, strerror(errno)];
        }
        written += (size_t)n;
    }
    return RSDResultOK;
}

- (RSDResult)readExactly:(void *)buffer length:(size_t)length timeout:(NSTimeInterval)timeout {
    uint8_t *bytes = (uint8_t *)buffer;
    size_t got = 0;
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + timeout;

    while (got < length) {
        NSTimeInterval remaining = deadline - [NSDate timeIntervalSinceReferenceDate];
        if (remaining <= 0) {
            return [self fail:RSDResultTimeout
                      format:@"read timed out after %.1fs (%zu/%zu bytes)",
                             timeout, got, length];
        }
        struct pollfd pfd = { .fd = _fd, .events = POLLIN };
        int pr = poll(&pfd, 1, (int)(remaining * 1000.0) + 1);
        if (pr == 0) {
            return [self fail:RSDResultTimeout
                      format:@"peer went quiet (%zu/%zu bytes)", got, length];
        }
        if (pr < 0) {
            if (errno == EINTR) continue;
            return [self fail:RSDResultTransport format:@"poll(): %s", strerror(errno)];
        }
        ssize_t n = recv(_fd, bytes + got, length - got, 0);
        if (n == 0) {
            return [self fail:RSDResultTransport
                      format:@"peer closed the connection after %zu/%zu bytes", got, length];
        }
        if (n < 0) {
            if (errno == EINTR) continue;
            return [self fail:RSDResultTransport format:@"recv(): %s", strerror(errno)];
        }
        got += (size_t)n;
    }
    return RSDResultOK;
}

// ── Framing ────────────────────────────────────────────────────────────────

- (RSDResult)sendFrame:(NSData *)payload {
    if (_fd < 0) {
        return [self fail:RSDResultNoEndpoint format:@"send on a closed connection"];
    }
    if (payload.length > kRSDMaxFrame) {
        return [self fail:RSDResultFraming
                  format:@"frame of %lu bytes exceeds the %u byte limit",
                         (unsigned long)payload.length, kRSDMaxFrame];
    }

    uint32_t length_be = htonl((uint32_t)payload.length);
    RSDResult r = [self writeAll:&length_be length:sizeof(length_be)];
    if (r != RSDResultOK) return r;
    if (payload.length > 0) {
        r = [self writeAll:payload.bytes length:payload.length];
        if (r != RSDResultOK) return r;
    }
    return RSDResultOK;
}

- (NSData *)receiveFrameWithTimeout:(NSTimeInterval)timeout error:(RSDResult *)error {
    if (error) *error = RSDResultOK;
    if (_fd < 0) {
        if (error) *error = [self fail:RSDResultNoEndpoint format:@"receive on a closed connection"];
        return nil;
    }

    uint32_t length_be = 0;
    RSDResult r = [self readExactly:&length_be length:sizeof(length_be) timeout:timeout];
    if (r != RSDResultOK) {
        if (error) *error = r;
        return nil;
    }

    uint32_t length = ntohl(length_be);
    if (length == 0) {
        if (error) *error = RSDResultOK;
        return [NSData data];
    }
    if (length > kRSDMaxFrame) {
        if (error) *error = [self fail:RSDResultFraming
                                format:@"declared frame length %u exceeds the %u byte limit",
                                       length, kRSDMaxFrame];
        return nil;
    }

    NSMutableData *frame = [NSMutableData dataWithLength:length];
    r = [self readExactly:frame.mutableBytes length:length timeout:timeout];
    if (r != RSDResultOK) {
        if (error) *error = r;
        return nil;
    }
    return frame;
}

- (RSDResult)sendMessage:(NSDictionary *)message {
    NSError *plistError = nil;
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:message
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&plistError];
    if (!plist) {
        return [self fail:RSDResultFraming
                  format:@"could not encode message: %@",
                         plistError.localizedDescription ?: @"unknown"];
    }
    return [self sendFrame:plist];
}

- (NSDictionary *)receiveMessageWithTimeout:(NSTimeInterval)timeout error:(RSDResult *)error {
    RSDResult frameError = RSDResultOK;
    NSData *frame = [self receiveFrameWithTimeout:timeout error:&frameError];
    if (!frame) {
        if (error) *error = frameError;
        return nil;
    }
    if (frame.length == 0) {
        if (error) *error = [self fail:RSDResultFraming format:@"empty message frame"];
        return nil;
    }

    NSError *plistError = nil;
    id object = [NSPropertyListSerialization propertyListWithData:frame
                                                          options:NSPropertyListImmutable
                                                           format:NULL
                                                            error:&plistError];
    if (![object isKindOfClass:[NSDictionary class]]) {
        if (error) *error = [self fail:RSDResultFraming
                                format:@"frame was not a plist dictionary: %@",
                                       plistError.localizedDescription ?: @"wrong type"];
        return nil;
    }
    if (error) *error = RSDResultOK;
    return (NSDictionary *)object;
}

@end
