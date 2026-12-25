#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <objc/runtime.h>
#import <os/lock.h>

@interface RLIAP2Message : NSObject
@property (nonatomic, assign, readonly) uint16_t identifier;
@property (nonatomic, copy, readonly) NSData *body;
- (NSData *)encode;
@end

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static NSString *gLatestGGA = nil;
static NSString *gLatestRMC = nil;
static NSTimeInterval gLastRxUptime = 0;
static NSMutableData *gRxBuf = nil;
static nw_connection_t gActiveConn = nil;
static BOOL gProbing = NO;

static void StartPiBridge(void);

static void ScheduleRead(nw_connection_t conn) {
    nw_connection_receive(conn, 1, 4096, ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        if (content) {
            NSData *chunk = (NSData *)content;
            os_unfair_lock_lock(&gLock);
            if (!gRxBuf) gRxBuf = [NSMutableData data];
            [gRxBuf appendData:chunk];
            while (YES) {
                NSRange nl = [gRxBuf rangeOfData:[NSData dataWithBytes:"\n" length:1]
                                         options:0
                                           range:NSMakeRange(0, gRxBuf.length)];
                if (nl.location == NSNotFound) break;
                NSData *lineData = [gRxBuf subdataWithRange:NSMakeRange(0, nl.location)];
                [gRxBuf replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
                NSString *line = [[NSString alloc] initWithData:lineData encoding:NSASCIIStringEncoding];
                line = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if ([line hasPrefix:@"$GPGGA"]) {
                    gLatestGGA = [line stringByAppendingString:@"\r\n"];
                    gLastRxUptime = NSProcessInfo.processInfo.systemUptime;
                } else if ([line hasPrefix:@"$GPRMC"]) {
                    gLatestRMC = [line stringByAppendingString:@"\r\n"];
                    gLastRxUptime = NSProcessInfo.processInfo.systemUptime;
                }
            }
            os_unfair_lock_unlock(&gLock);
        }
        if (error || is_complete) {
            nw_connection_cancel(conn);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                os_unfair_lock_lock(&gLock);
                if (gActiveConn == conn) {
                    gActiveConn = nil;
                    gRxBuf = nil;
                }
                os_unfair_lock_unlock(&gLock);
                StartPiBridge();
            });
            return;
        }
        ScheduleRead(conn);
    });
}

static void ProbeHost(const char *hostStr, dispatch_queue_t q) {
    nw_endpoint_t endpoint = nw_endpoint_create_host(hostStr, "10110");
    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    nw_connection_set_queue(conn, q);

    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        if (state == nw_connection_state_ready) {
            os_unfair_lock_lock(&gLock);
            if (gActiveConn == nil) {
                gActiveConn = conn;
                gRxBuf = [NSMutableData data];
                os_unfair_lock_unlock(&gLock);
                ScheduleRead(conn);
            } else {
                os_unfair_lock_unlock(&gLock);
                nw_connection_cancel(conn);
            }
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            // Handled by sweep timer if no active connection wins
        }
    });
    nw_connection_start(conn);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), q, ^{
        os_unfair_lock_lock(&gLock);
        BOOL isWinner = (gActiveConn == conn);
        os_unfair_lock_unlock(&gLock);
        if (!isWinner) {
            nw_connection_cancel(conn);
        }
    });
}

static void StartPiBridge(void) {
    os_unfair_lock_lock(&gLock);
    if (gActiveConn != nil || gProbing) {
        os_unfair_lock_unlock(&gLock);
        return;
    }
    gProbing = YES;
    os_unfair_lock_unlock(&gLock);

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    ProbeHost("navlink.local", q);
    const char *subnet = getenv("NMEA_SUBNET_PREFIX");
    if (!subnet || !subnet[0]) {
        subnet = "192.0.2";
    }
    for (int host = 2; host <= 14; host++) {
        char ip[32];
        snprintf(ip, sizeof(ip), "%s.%d", subnet, host);
        ProbeHost(ip, q);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), q, ^{
        os_unfair_lock_lock(&gLock);
        gProbing = NO;
        BOOL connected = (gActiveConn != nil);
        os_unfair_lock_unlock(&gLock);
        if (!connected) {
            StartPiBridge();
        }
    });
}

static NSData *EncodeTextParam0(NSString *sentence) {
    NSData *utf8 = [sentence dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *nulData = [NSMutableData dataWithCapacity:utf8.length + 1];
    [nulData appendData:utf8];
    uint8_t nul = 0;
    [nulData appendBytes:&nul length:1];

    uint16_t totalSize = (uint16_t)(nulData.length + 4);
    uint8_t hdr[4] = {
        (uint8_t)(totalSize >> 8),
        (uint8_t)(totalSize & 0xFF),
        0x00, 0x00
    };
    NSMutableData *param = [NSMutableData dataWithCapacity:totalSize];
    [param appendBytes:hdr length:4];
    [param appendData:nulData];
    return param;
}

@interface NSObject (NavLinkNMEAHook)
- (NSData *)navlink_encode;
@end

@implementation NSObject (NavLinkNMEAHook)
- (NSData *)navlink_encode {
    uint16_t msgID = ((RLIAP2Message *)self).identifier;
    if (msgID == 0xFFFB) {
        NSData *origBody = ((RLIAP2Message *)self).body;
        NSString *origStr = [[NSString alloc] initWithData:origBody encoding:NSUTF8StringEncoding];
        BOOL isVoid = (origStr && ([origStr containsString:@",V,"] || [origStr containsString:@",0,00,"]));

        if (!isVoid) {
            StartPiBridge();
            os_unfair_lock_lock(&gLock);
            NSString *gga = gLatestGGA;
            NSString *rmc = gLatestRMC;
            NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - gLastRxUptime;
            os_unfair_lock_unlock(&gLock);

            if (gga && rmc && age <= 5.0) {
                NSMutableData *body = [NSMutableData data];
                if (!origStr || [origStr containsString:@"GPGGA"]) {
                    [body appendData:EncodeTextParam0(gga)];
                }
                if (!origStr || [origStr containsString:@"GPRMC"]) {
                    [body appendData:EncodeTextParam0(rmc)];
                }
                if (body.length > 0 && body.length <= UINT16_MAX - 6) {
                    uint16_t totalSize = (uint16_t)(body.length + 6);
                    uint8_t header[6] = {
                        0x40, 0x40,
                        (uint8_t)(totalSize >> 8),
                        (uint8_t)(totalSize & 0xFF),
                        0xFF, 0xFB
                    };
                    NSMutableData *out = [NSMutableData dataWithCapacity:totalSize];
                    [out appendBytes:header length:6];
                    [out appendData:body];
                    return [out copy];
                }
            }
        }
    }
    return [self navlink_encode];
}
@end

__attribute__((constructor))
static void NavLinkBootstrap(void) {
    StartPiBridge();
    Class msgCls = objc_getClass("RLIAP2Message");
    if (msgCls) {
        Method orig = class_getInstanceMethod(msgCls, @selector(encode));
        Method swiz = class_getInstanceMethod([NSObject class], @selector(navlink_encode));
        if (orig && swiz) {
            method_exchangeImplementations(orig, swiz);
        }
    }
}
