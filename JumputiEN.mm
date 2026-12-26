#import <Foundation/Foundation.h>
#include <string>
#include <vector>
#include <algorithm>
#include <mutex>
#include <atomic>
#include <time.h>
#include <netdb.h>
#include <sys/socket.h>
#include <poll.h>
#include <sys/select.h>
#include <unordered_map>
#include <unordered_set>
#include <zlib.h>
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <execinfo.h>
#import <pthread.h>
#import <signal.h>
#import <unistd.h>
#include <dlfcn.h>
#include <sys/utsname.h>
#import "fishhook_mini.h"
#include "auto_team_filters_v5.cpp"
#include "auto_team_mono.h"
#include "auto_team_settings_v5.h"

static NSString *const kTargetOrigin = @"https://play.jumputien.com";
static NSString *gAccessToken = nil;
static NSString *gSdkToken = nil;
static int64_t gLocalPlayerId = 0;
static std::string gLocalPlayerName;
static void JLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

static BOOL RtPvpEnabled(void) {
#if defined(NO_RT_PVP)
    return NO;
#else
    static BOOL sEnabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"JumputiRtPvpEnabled"];
        sEnabled = [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
    });
    return sEnabled;
#endif
}

static NSString *RtPvpServerOrigin(void) {
#if defined(NO_RT_PVP)
    return kTargetOrigin;
#else
    NSString *ov = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiRtPvpServerUrl"];
    if (ov.length > 8 && ([ov hasPrefix:@"http://"] || [ov hasPrefix:@"https://"])) {
        while ([ov hasSuffix:@"/"]) ov = [ov substringToIndex:ov.length - 1];
        return ov;
    }
    id pl = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"JumputiRtPvpServerOrigin"];
    if ([pl isKindOfClass:[NSString class]] && [(NSString *)pl length] > 8) {
        NSString *s = (NSString *)pl;
        while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
        return s;
    }
    return @"http://127.0.0.1:18465";
#endif
}

static NSString *EffectiveGameOrigin(void) {
    return RtPvpEnabled() ? RtPvpServerOrigin() : kTargetOrigin;
}

static NSString *EffectiveGameHost(void) {
    NSURL *u = [NSURL URLWithString:EffectiveGameOrigin()];
    return u.host.length > 0 ? u.host.lowercaseString : @"play.jumputien.com";
}

static NSString *IosVersionCodeString(void) {
    static NSString *sCode = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id v = NSBundle.mainBundle.infoDictionary[@"JumputiVersionCode"];
        NSInteger n = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 1;
        if (n < 1) n = 1;
        sCode = [NSString stringWithFormat:@"%ld", (long)n];
    });
    return sCode;
}

static NSString *IosClientHeaderValue(void) {
    return [@"iOS/" stringByAppendingString:IosVersionCodeString()];
}

static void ShowForcedUpdateDialog(NSString *verLabel);

static std::atomic<BOOL> gForceKillTriggered{false};
static std::atomic<BOOL> gForceKillBaselineSet{false};
static std::atomic<int64_t> gForceKillBaselineEpoch{0};
static std::atomic<BOOL> gForceKillMonitorStarted{false};
static NSTimer *gForceKillTimer = nil;

static void TriggerForceKillAlert(NSString *msg) {
    bool expected = false;
    if (!gForceKillTriggered.compare_exchange_strong(expected, true)) return;
    BOOL isJa = [NSBundle.mainBundle.infoDictionary[@"JumputiLang"] isEqualToString:@"ja"];
    NSString *finalMsg = (msg.length > 0)
        ? msg
        : (isJa ? @"サーバーからサインアウトされました。アプリを再起動してください。"
                : @"You were signed out by the server. Please reopen the app.");
    JLog(@"FORCE_KILL triggering remote exit msg=%@", finalMsg);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gForceKillTimer) {
            [gForceKillTimer invalidate];
            gForceKillTimer = nil;
        }
        __block void (^presentFn)(int) = nil;
        presentFn = ^(int tries) {
            UIViewController *vc = nil;
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in ((UIWindowScene *)s).windows) {
                        if (w.rootViewController && !w.hidden) { vc = w.rootViewController; break; }
                    }
                    if (vc) break;
                }
            }
            while (vc.presentedViewController) vc = vc.presentedViewController;
            if (!vc && tries < 10) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    presentFn(tries + 1);
                });
                return;
            }
            if (vc) {
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:(isJa ? @"サインアウト" : @"Signed Out")
                                                                            message:finalMsg
                                                                     preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                    (void)a;
                    exit(0);
                }]];
                [vc presentViewController:ac animated:YES completion:nil];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                exit(0);
            });
        };
        presentFn(0);
    });
}

static void CheckForceKillFromResponse(NSURLResponse *resp, NSData *data) {
    if (gForceKillTriggered.load()) return;
    NSString *msg = nil;
    BOOL killHit = NO;
    if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
        NSString *hdrVal = [hr valueForHTTPHeaderField:@"X-Jumputi-Force-Kill"];
        if (hdrVal && ([hdrVal isEqualToString:@"1"] || [hdrVal.lowercaseString isEqualToString:@"true"])) {
            killHit = YES;
        }
        NSString *hdrMsg = [hr valueForHTTPHeaderField:@"X-Jumputi-Force-Kill-Message"];
        if (hdrMsg.length > 0) msg = hdrMsg;
    }
    if (data.length > 0 && data.length < 65536) {
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t i = 0;
        while (i < data.length && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r' || bytes[i] == '\n')) i++;
        if (i < data.length && bytes[i] == '{') {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *d = (NSDictionary *)obj;
                id fk = d[@"force_kill"];
                if ([fk isKindOfClass:[NSNumber class]] && [(NSNumber *)fk boolValue]) {
                    killHit = YES;
                }
                if ([d[@"force_kill_message"] isKindOfClass:[NSString class]] && [d[@"force_kill_message"] length] > 0) {
                    msg = d[@"force_kill_message"];
                }
            }
        }
    }
    if (killHit) TriggerForceKillAlert(msg);
}

static void PollClientStatusForForceKill(void) {
    if (gForceKillTriggered.load()) return;
    NSString *urlStr = [EffectiveGameOrigin() stringByAppendingString:@"/online/client/status"];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 5.0;
    cfg.timeoutIntervalForResource = 8.0;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:5.0];
    [req setValue:IosClientHeaderValue() forHTTPHeaderField:@"X-Jumputi-Client"];
    [req setValue:IosVersionCodeString() forHTTPHeaderField:@"X-Jumputi-App-Version"];
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    [[sess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        [sess finishTasksAndInvalidate];
        if (err || !data || ![resp isKindOfClass:[NSHTTPURLResponse class]]) return;
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
        if (hr.statusCode != 200) return;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) return;
        NSDictionary *d = (NSDictionary *)obj;
        id epochObj = d[@"force_kill_epoch"];
        if (![epochObj respondsToSelector:@selector(longLongValue)]) return;
        int64_t remoteEpoch = [epochObj longLongValue];
        NSString *msg = ([d[@"force_kill_message"] isKindOfClass:[NSString class]] && [d[@"force_kill_message"] length] > 0)
            ? d[@"force_kill_message"] : nil;
        if (!gForceKillBaselineSet.load()) {
            gForceKillBaselineEpoch.store(remoteEpoch);
            gForceKillBaselineSet.store(true);
            JLog(@"FORCE_KILL baseline epoch=%lld", (long long)remoteEpoch);
            return;
        }
        if (remoteEpoch > gForceKillBaselineEpoch.load()) {
            TriggerForceKillAlert(msg);
            return;
        }
        CheckForceKillFromResponse(resp, data);
    }] resume];
}

static void ScheduleForceKillTimer(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gForceKillTriggered.load()) return;
        if (gForceKillTimer) {
            [gForceKillTimer invalidate];
            gForceKillTimer = nil;
        }
        gForceKillTimer = [NSTimer scheduledTimerWithTimeInterval:45.0 repeats:YES block:^(NSTimer *t) {
            (void)t;
            PollClientStatusForForceKill();
        }];
    });
}

static void StartForceKillMonitor(void) {
    bool expected = false;
    if (!gForceKillMonitorStarted.compare_exchange_strong(expected, true)) return;
    PollClientStatusForForceKill();
    ScheduleForceKillTimer();
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        (void)n;
        if (gForceKillTimer) {
            [gForceKillTimer invalidate];
            gForceKillTimer = nil;
        }
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        (void)n;
        PollClientStatusForForceKill();
        ScheduleForceKillTimer();
    }];
}

static void HandleUpgradeRequiredIfNeeded(NSInteger statusCode, NSData *data) {
    if (statusCode != 426) return;
    NSString *verLabel = nil;
    if (data.length > 0) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)obj;
            if ([d[@"required_version_name"] isKindOfClass:[NSString class]] && [d[@"required_version_name"] length] > 0) {
                verLabel = d[@"required_version_name"];
            } else if ([d[@"version_name"] isKindOfClass:[NSString class]] && [d[@"version_name"] length] > 0) {
                verLabel = d[@"version_name"];
            } else if ([d[@"required_version"] respondsToSelector:@selector(integerValue)]) {
                verLabel = [NSString stringWithFormat:@"v%ld", (long)[d[@"required_version"] integerValue]];
            } else if ([d[@"min_version"] respondsToSelector:@selector(integerValue)]) {
                verLabel = [NSString stringWithFormat:@"v%ld", (long)[d[@"min_version"] integerValue]];
            } else if ([d[@"version_code"] respondsToSelector:@selector(integerValue)]) {
                verLabel = [NSString stringWithFormat:@"v%ld", (long)[d[@"version_code"] integerValue]];
            }
        }
    }
    if (verLabel.length == 0) {
        BOOL isJa = [NSBundle.mainBundle.infoDictionary[@"JumputiLang"] isEqualToString:@"ja"];
        verLabel = isJa ? @"最新版" : @"latest";
    }
    JLog(@"UPGRADE_REQUIRED 426 ver=%@", verLabel);
    ShowForcedUpdateDialog(verLabel);
}

static NSString *GetSavedSdkToken(void) {
    if (gSdkToken.length > 0) return gSdkToken;
    NSString *s = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiSdkToken"];
    if (s.length > 0) gSdkToken = [s copy];
    return gSdkToken;
}

static void SaveSdkToken(NSString *tok) {
    if (!tok || tok.length < 8) return;
    BOOL changed = (!gSdkToken || ![gSdkToken isEqualToString:tok]);
    gSdkToken = [tok copy];
    [[NSUserDefaults standardUserDefaults] setObject:gSdkToken forKey:@"JumputiSdkToken"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (changed) JLog(@"SDK_TOK_SAVED len=%lu", (unsigned long)gSdkToken.length);
}

static NSDictionary *OnlinePostJsonSync(NSString *path, NSDictionary *body, NSString *sdkCred, NSInteger *outStatus) {
    NSString *urlStr = [EffectiveGameOrigin() stringByAppendingString:path];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { if (outStatus) *outStatus = 0; return nil; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10.0];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:IosVersionCodeString() forHTTPHeaderField:@"X-Jumputi-App-Version"];
    [req setValue:IosClientHeaderValue() forHTTPHeaderField:@"X-Jumputi-Client"];
    [req setValue:@"1" forHTTPHeaderField:@"X-Jumputi-Internal"];
    NSString *did = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiOnlineDeviceId"];
    NSString *dtok = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiOnlineDeviceToken"];
    if (did.length > 0) [req setValue:did forHTTPHeaderField:@"X-Jumputi-Device-Id"];
    if (dtok.length > 0) [req setValue:dtok forHTTPHeaderField:@"X-Jumputi-Device-Token"];
    if (sdkCred.length > 0) [req setValue:sdkCred forHTTPHeaderField:@"X-Jumputi-SDK-Credential"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:(body ?: @{}) options:0 error:nil];

    static NSURLSession *sOnlineSess = nil;
    static dispatch_once_t sOnlineOnce;
    dispatch_once(&sOnlineOnce, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        sOnlineSess = [NSURLSession sessionWithConfiguration:cfg];
    });
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger status = 0;
    __block NSDictionary *resObj = nil;
    [[sOnlineSess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) status = ((NSHTTPURLResponse *)resp).statusCode;
        if (status == 426) HandleUpgradeRequiredIfNeeded(status, data);
        CheckForceKillFromResponse(resp, data);
        if (data.length > 0) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) resObj = obj;
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 11 * NSEC_PER_SEC));
    if (outStatus) *outStatus = status;
    return resObj;
}

static BOOL EnsureDeviceBootstrappedSync(void) {
    if (RtPvpEnabled() && [EffectiveGameOrigin() hasPrefix:@"http://"]) return NO;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *did = [ud stringForKey:@"JumputiOnlineDeviceId"];
    NSString *dtok = [ud stringForKey:@"JumputiOnlineDeviceToken"];
    if (did.length > 0 && dtok.length > 0) return YES;
    NSString *sdk = GetSavedSdkToken();
    if (sdk.length == 0) return NO;
    NSInteger st = 0;
    NSString *label = UIDevice.currentDevice.name ?: @"iPhone";
    NSDictionary *res = OnlinePostJsonSync(@"/online/device/bootstrap", @{@"device_label": label}, sdk, &st);
    if (st == 200 && [res[@"device_id"] isKindOfClass:[NSString class]] && [res[@"device_token"] isKindOfClass:[NSString class]]) {
        [ud setObject:res[@"device_id"] forKey:@"JumputiOnlineDeviceId"];
        [ud setObject:res[@"device_token"] forKey:@"JumputiOnlineDeviceToken"];
        [ud synchronize];
        JLog(@"ONLINE_BOOTSTRAP ok device_id=%@", res[@"device_id"]);
        return YES;
    }
    JLog(@"ONLINE_BOOTSTRAP fail status=%ld", (long)st);
    return NO;
}

static NSString *gPrewarmedLaunchGrant = nil;
static CFAbsoluteTime gPrewarmedLaunchGrantTs = 0;

static NSString *ReserveLaunchGrantSync(void) {
    if (RtPvpEnabled() && [EffectiveGameOrigin() hasPrefix:@"http://"]) return nil;
    @synchronized (kTargetOrigin) {
        if (gPrewarmedLaunchGrant.length > 0 && (CFAbsoluteTimeGetCurrent() - gPrewarmedLaunchGrantTs) < 60.0) {
            NSString *cached = gPrewarmedLaunchGrant;
            gPrewarmedLaunchGrant = nil;
            gPrewarmedLaunchGrantTs = 0;
            return cached;
        }
    }
    if (!EnsureDeviceBootstrappedSync()) return nil;
    NSInteger st = 0;
    NSDictionary *res = OnlinePostJsonSync(@"/online/session/reserve", @{}, nil, &st);
    if (st == 200 && [res[@"launch_grant"] isKindOfClass:[NSString class]]) {
        return res[@"launch_grant"];
    }
    if (st == 409) {
        NSInteger stPf = 0;
        NSDictionary *pf = OnlinePostJsonSync(@"/online/session/preflight", @{}, nil, &stPf);
        NSString *tok = [pf[@"takeover_token"] isKindOfClass:[NSString class]] ? pf[@"takeover_token"] : nil;
        if (tok.length > 0) {
            NSInteger st2 = 0;
            NSDictionary *res2 = OnlinePostJsonSync(@"/online/session/takeover", @{@"takeover_token": tok, @"abandon_battle": @YES}, nil, &st2);
            if (st2 == 200 && [res2[@"launch_grant"] isKindOfClass:[NSString class]]) {
                return res2[@"launch_grant"];
            }
        }
    }
    return nil;
}

static void PrewarmLaunchGrantAsync(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @synchronized (kTargetOrigin) {
            if (gPrewarmedLaunchGrant.length > 0 && (CFAbsoluteTimeGetCurrent() - gPrewarmedLaunchGrantTs) < 60.0) return;
        }
        NSString *g = ReserveLaunchGrantSync();
        if (g.length > 0) {
            @synchronized (kTargetOrigin) {
                gPrewarmedLaunchGrant = g;
                gPrewarmedLaunchGrantTs = CFAbsoluteTimeGetCurrent();
            }
        }
    });
}

static void ClearLocalOnlineSaveCaches(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *dirs = [NSMutableArray new];
    NSArray *libs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    if (libs.count > 0) [dirs addObject:[libs[0] stringByAppendingPathComponent:@"YDS"]];
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) [dirs addObject:docs[0]];
    for (NSString *dir in dirs) {
        for (NSString *base in @[@"yds_usr.db", @"yds_tmp.db", @"Urtharbrunnr.db", @"Mimisbrunnr.db"]) {
            for (NSString *suf in @[@"", @"-wal", @"-shm", @"-journal"]) {
                NSString *p = [dir stringByAppendingPathComponent:[base stringByAppendingString:suf]];
                if ([fm fileExistsAtPath:p]) [fm removeItemAtPath:p error:nil];
            }
        }
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    for (NSString *k in @[@"CRBV", @"CRBV_R", @"PVP_CYCLE_STASHED_DATA",
                          @"70dbaf73c15096c5963fb6117d37b29d975499e56633d9722a19d44f1ae8e2b",
                          @"0ec2cef3b9d146773484ecee6c7c103dc70c48ec37cd182e0a086b7fb1de69b"]) {
        [ud removeObjectForKey:k];
    }
    [ud synchronize];
    JLog(@"ONLINE_CACHE_CLEARED");
}

static void CaptureAccessTokenFromString(NSString *s) {
    if (!s || s.length < 20) return;
    NSRange r = [s rangeOfString:@"\"access_token\":\""];
    if (r.location != NSNotFound) {
        NSUInteger start = NSMaxRange(r);
        NSRange end = [s rangeOfString:@"\"" options:0 range:NSMakeRange(start, s.length - start)];
        if (end.location != NSNotFound && end.location > start) {
            NSString *tok = [s substringWithRange:NSMakeRange(start, end.location - start)];
            if (tok.length >= 8 && ![tok isEqualToString:@"null"]) {
                gAccessToken = [tok copy];
            }
        }
    }
    NSRange rl = [s rangeOfString:@"\"line_token\":\""];
    if (rl.location != NSNotFound) {
        NSUInteger start = NSMaxRange(rl);
        NSRange end = [s rangeOfString:@"\"" options:0 range:NSMakeRange(start, s.length - start)];
        if (end.location != NSNotFound && end.location > start) {
            NSString *lt = [s substringWithRange:NSMakeRange(start, end.location - start)];
            if (lt.length >= 8 && ![lt isEqualToString:@"null"]) {
                SaveSdkToken(lt);
            }
        }
    }
}
static NSMutableArray<NSString *> *gLogLines = nil;
static NSMutableArray<NSString *> *gErrorLines = nil;
static NSString *gLastCrashSnapshot = nil;
static dispatch_queue_t gLogQueue = nil;
static UIWindow *gLogWindow = nil;
static CFAbsoluteTime gLogStartTs = 0;

static BOOL IsDiagnosticErrorLine(NSString *msg) {
    if (!msg || msg.length == 0) return NO;
    NSString *u = msg.uppercaseString;
    static NSArray<NSString *> *kErrTokens = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kErrTokens = @[
            @"ERROR", @"FAIL", @"CRASH", @"EXCEPTION", @"BLOCKED ",
            @"DESYNC", @"MISMATCH", @"TIMEOUT", @"TIMED OUT",
            @"NO SUCH TABLE", @"SIGSEGV", @"SIGABRT", @"SIGBUS", @"SIGILL", @"SIGTRAP",
            @"HTTP 4", @"HTTP 5", @"STATUS=4", @"STATUS=5", @"CODE=4", @"CODE=5",
            @"EXC_BAD_ACCESS", @"PANIC", @"MISSING ", @"CORRUPT", @"ABORT"
        ];
    });
    for (NSString *tok in kErrTokens) {
        if ([u containsString:tok]) return YES;
    }
    return NO;
}

static void JLog(NSString *fmt, ...) {
    if (gLogStartTs == 0) gLogStartTs = CFAbsoluteTimeGetCurrent();
    double elapsed = CFAbsoluteTimeGetCurrent() - gLogStartTs;
    va_list args;
    va_start(args, fmt);
    NSString *raw = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *msg = [NSString stringWithFormat:@"[+%6.3fs] %@", elapsed, raw];
    NSLog(@"[JumputiEN] %@", msg);

    if (!gLogQueue) return;
    if ([msg containsString:@"no such table:"] || [msg containsString:@"Download Error URL1:0/"]) {
        static NSMutableSet<NSString *> *sSeenNelo = nil;
        @synchronized (kTargetOrigin) {
            if (!sSeenNelo) sSeenNelo = [NSMutableSet new];
            if ([sSeenNelo containsObject:msg] || sSeenNelo.count >= 40) return;
            [sSeenNelo addObject:msg];
        }
    }
    BOOL isErr = IsDiagnosticErrorLine(raw);
    dispatch_async(gLogQueue, ^{
        if (!gLogLines) gLogLines = [NSMutableArray array];
        if (!gErrorLines) gErrorLines = [NSMutableArray array];
        [gLogLines addObject:msg];
        if (gLogLines.count > 2000) {
            [gLogLines removeObjectAtIndex:0];
        }
        if (isErr) {
            [gErrorLines addObject:msg];
            if (gErrorLines.count > 120) {
                [gErrorLines removeObjectAtIndex:0];
            }
        }
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (paths.count > 0) {
            NSString *logPath = [paths[0] stringByAppendingPathComponent:@"jumputi_http.log"];
            static BOOL sRotatedPrev = NO;
            static CFAbsoluteTime sLastFlush = 0;
            if (!sRotatedPrev) {
                sRotatedPrev = YES;
                NSFileManager *fm = [NSFileManager defaultManager];
                if ([fm fileExistsAtPath:logPath]) {
                    NSString *prevPath = [paths[0] stringByAppendingPathComponent:@"jumputi_http_prev.log"];
                    [fm removeItemAtPath:prevPath error:nil];
                    [fm moveItemAtPath:logPath toPath:prevPath error:nil];
                }
            }
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (isErr || sLastFlush == 0 || (now - sLastFlush) >= 0.25 || gLogLines.count <= 20) {
                sLastFlush = now;
                NSString *joined = [gLogLines componentsJoinedByString:@"\n"];
                [joined writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
        }
    });
}

static BOOL ShouldSkipThirdPartyHost(NSString *host) {
    if (!host || host.length == 0) return YES;
    NSString *h = host.lowercaseString;
    if ([h containsString:@"apple.com"] || [h containsString:@"icloud.com"]) return YES;
    if ([h containsString:@"facebook.com"] || [h containsString:@"fbcdn.net"]) return YES;
    if ([h containsString:@"adjust.com"] || [h containsString:@"adjust.net"] || [h containsString:@"adjust.world"]) return YES;
    if ([h containsString:@"reproio.com"]) return YES;
    return NO;
}

static BOOL ShouldSkipHost(NSString *host) {
    if (!host || host.length == 0) return YES;
    NSString *h = host.lowercaseString;
    if ([h isEqualToString:@"play.jumputien.com"] || [h isEqualToString:@"jumputien.com"] || [h isEqualToString:EffectiveGameHost()]) return YES;
    return ShouldSkipThirdPartyHost(host);
}

static BOOL NeedsGameApiPrefix(NSString *path) {
    if (!path || path.length == 0 || [path isEqualToString:@"/"]) return NO;
    NSArray<NSString *> *excluded = @[
        @"/v2_0_2/", @"/v3.2/", @"/v1/", @"/v2/",
        @"/auth/v3", @"/assets/", @"/jp/", @"/_store",
        @"/tracking/", @"/promotion-channel/", @"/terms", @"/billing",
        @"/online/", @"/phone/"
    ];
    for (NSString *p in excluded) {
        if ([path hasPrefix:p]) return NO;
    }
    return YES;
}

static NSURL *RewriteURL(NSURL *url) {
    if (!url) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return url;
    NSString *host = url.host;
    NSString *h = host.lowercaseString;
    BOOL isTargetHost = [h isEqualToString:@"play.jumputien.com"] || [h isEqualToString:EffectiveGameHost()];
    BOOL isCdnHost = [h isEqualToString:@"jumputien.com"];
    if (!isTargetHost && !isCdnHost && ShouldSkipHost(host)) return url;

    NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (!comp) return url;

    NSString *path = comp.path ?: @"";
    BOOL isAssetPath = [path containsString:@"/gdmt_resource/"] || [path hasPrefix:@"/resources/jp/"] || [path hasPrefix:@"/cdn/"];
    if (!isCdnHost && !isAssetPath) {
        NSURLComponents *target = [NSURLComponents componentsWithString:EffectiveGameOrigin()];
        comp.scheme = target.scheme;
        comp.host = target.host;
        comp.port = target.port;
    }
    if ([path containsString:@"/gdmt_resource/"] || [path hasPrefix:@"/resources/jp/"]) {
        comp.scheme = @"https";
        comp.host = @"jumputien.com";
        comp.port = nil;
        path = [path stringByReplacingOccurrencesOfString:@"/cdn/assets/gdmt_resource/0/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/cdn/assets/gdmt_resource/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/jp/files/assets/gdmt_resource/0/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/jp/files/assets/gdmt_resource/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/assets/gdmt_resource/0/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/assets/gdmt_resource/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/resources/jp/40361/unpacked/0/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/resources/jp/40361/unpacked/" withString:@"/cdn/assets/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/jp/files/assets/" withString:@"/cdn/assets/"];
        path = [path stringByReplacingOccurrencesOfString:@"/gdmt_resource/0/" withString:@"/40361/"];
        path = [path stringByReplacingOccurrencesOfString:@"/gdmt_resource/" withString:@"/40361/"];
        comp.path = path;
    } else if ([path isEqualToString:@"/v3.2/config/LGYDSG/ios"]) {
        comp.path = @"/v3.2/config/LGYDS/android";
    } else if ([path isEqualToString:@"/v1/LGYDSG/ios"]) {
        comp.path = @"/v1/LGYDS/android";
    } else if (isTargetHost && NeedsGameApiPrefix(path)) {
        comp.path = [@"/v2_0_2" stringByAppendingString:([path hasPrefix:@"/"] ? path : [@"/" stringByAppendingString:path])];
    } else if (!isTargetHost && !isCdnHost && NeedsGameApiPrefix(path)) {
        comp.path = [@"/v2_0_2" stringByAppendingString:([path hasPrefix:@"/"] ? path : [@"/" stringByAppendingString:path])];
    }

    NSURL *rewritten = comp.URL ?: url;
    if (![rewritten isEqual:url]) {
        JLog(@"REWRITE %@ -> %@", url.absoluteString, rewritten.absoluteString);
    }
    return rewritten;
}

static NSString *SigningKeyForIndex(NSString *idx);

static NSString *ResignRequestEnvelopeKey(NSString *body) {
    NSRange idxKey = [body rangeOfString:@"\"index\":\""];
    NSRange keyField = [body rangeOfString:@"\"key\":\""];
    NSRange valMarker = [body rangeOfString:@",\"value\":"];
    if (idxKey.location == NSNotFound || keyField.location == NSNotFound ||
        valMarker.location == NSNotFound || ![body hasSuffix:@"}"]) {
        return body;
    }
    NSUInteger idxStart = NSMaxRange(idxKey);
    NSRange idxEnd = [body rangeOfString:@"\"" options:0 range:NSMakeRange(idxStart, body.length - idxStart)];
    if (idxEnd.location == NSNotFound) return body;
    NSString *idx = [body substringWithRange:NSMakeRange(idxStart, idxEnd.location - idxStart)];
    NSString *secret = SigningKeyForIndex(idx);
    if (!secret) return body;

    NSUInteger kStart = NSMaxRange(keyField);
    NSRange kEnd = [body rangeOfString:@"\"" options:0 range:NSMakeRange(kStart, body.length - kStart)];
    if (kEnd.location == NSNotFound) return body;

    NSUInteger pStart = NSMaxRange(valMarker);
    if (body.length - 1 <= pStart) return body;
    NSString *payload = [body substringWithRange:NSMakeRange(pStart, body.length - 1 - pStart)];
    payload = [payload stringByReplacingOccurrencesOfString:@"<" withString:@"\\u003C"];
    payload = [payload stringByReplacingOccurrencesOfString:@">" withString:@"\\u003E"];

    NSData *secData = [secret dataUsingEncoding:NSUTF8StringEncoding];
    NSData *msgData = [payload dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, secData.bytes, secData.length, msgData.bytes, msgData.length, mac);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", mac[i]];
    }
    return [body stringByReplacingCharactersInRange:NSMakeRange(kStart, kEnd.location - kStart) withString:hex];
}

static NSInteger gLastBattleDeckNo = 0;
static NSInteger gLastBattleQuestId = 0;
static NSInteger gLastBattleStageId = 0;
static BOOL gBattleResultActive = NO;

static NSInteger ExtractJsonIntField(NSString *s, NSString *key) {
    if (!s || !key) return -1;
    NSString *pat = [NSString stringWithFormat:@"\"%@\":", key];
    NSRange r = [s rangeOfString:pat];
    if (r.location == NSNotFound) return -1;
    return (NSInteger)strtol(s.UTF8String + NSMaxRange(r), NULL, 10);
}

static NSURLRequest *RewriteRequest(NSURLRequest *req) {
    if (!req || !req.URL) return req;
    NSURL *orig = req.URL;
    NSURL *rewritten = RewriteURL(orig);
    BOOL urlChanged = ![rewritten isEqual:orig];
    NSString *finalUrl = rewritten.absoluteString ?: @"";
    BOOL isTargetHost = [rewritten.host.lowercaseString isEqualToString:@"play.jumputien.com"] || [rewritten.host.lowercaseString isEqualToString:EffectiveGameHost()];
    BOOL isGamePost = [req.HTTPMethod isEqualToString:@"POST"] &&
                      isTargetHost &&
                      [rewritten.path hasPrefix:@"/v2_0_2/"];
    BOOL isOnlineOrGame = isTargetHost && ([rewritten.path hasPrefix:@"/online/"] || isGamePost);
    BOOL needsOpId = isGamePost && ![req valueForHTTPHeaderField:@"X-Jumputi-Operation-Id"];
    BOOL needsAppVer = isOnlineOrGame && ![req valueForHTTPHeaderField:@"X-Jumputi-App-Version"];
    BOOL needsClientHdr = isOnlineOrGame && ![req valueForHTTPHeaderField:@"X-Jumputi-Client"];

    NSData *newBody = nil;
    if (isGamePost && req.HTTPBody.length > 0) {
        NSString *bodyStr = [[NSString alloc] initWithData:req.HTTPBody encoding:NSUTF8StringEncoding];
        CaptureAccessTokenFromString(bodyStr);
        NSString *patchedStr = bodyStr;
        BOOL bodyModified = NO;
        if (patchedStr && [finalUrl containsString:@"/unit/edit_deck"]) {
            gBattleResultActive = NO;
        }
        if (patchedStr && ([finalUrl containsString:@"/quest/solo/scan"] || [finalUrl containsString:@"/quest/solo/crack"])) {
            NSRange dr = [patchedStr rangeOfString:@"\"deck_no\":"];
            if (dr.location != NSNotFound) {
                const char *numStart = patchedStr.UTF8String + NSMaxRange(dr);
                char *numEnd = NULL;
                long dno = strtol(numStart, &numEnd, 10);
                NSInteger qid = ExtractJsonIntField(patchedStr, @"quest_id");
                NSInteger sid = ExtractJsonIntField(patchedStr, @"stage_id");
                if (dno >= 1 && dno < 50) {
                    BOOL isNextOrRetry = gBattleResultActive && gLastBattleDeckNo >= 1 && gLastBattleDeckNo < 50 &&
                                         qid > 0 && qid == gLastBattleQuestId &&
                                         (sid == gLastBattleStageId || sid == gLastBattleStageId + 1);
                    if (isNextOrRetry && dno != gLastBattleDeckNo) {
                        NSUInteger numLen = (NSUInteger)(numEnd - numStart);
                        patchedStr = [patchedStr stringByReplacingCharactersInRange:NSMakeRange(NSMaxRange(dr), numLen)
                                                                       withString:[NSString stringWithFormat:@"%ld", (long)gLastBattleDeckNo]];
                        bodyModified = YES;
                        JLog(@"NEXT_STAGE_DECK_FIX %ld -> %ld (q=%ld s=%ld)", dno, (long)gLastBattleDeckNo, (long)qid, (long)sid);
                        dno = (long)gLastBattleDeckNo;
                    } else if ([finalUrl containsString:@"/quest/solo/crack"]) {
                        gLastBattleDeckNo = dno;
                        gLastBattleQuestId = qid;
                        gLastBattleStageId = sid;
                    }
                    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
                    *(int32_t *)((uintptr_t)0x102a31890 + (uintptr_t)slide) = (int32_t)dno;
                }
                if ([finalUrl containsString:@"/quest/solo/crack"]) {
                    gLastBattleDeckNo = (dno >= 1 && dno < 50) ? dno : gLastBattleDeckNo;
                    if (qid > 0) gLastBattleQuestId = qid;
                    if (sid > 0) gLastBattleStageId = sid;
                    gBattleResultActive = NO;
                }
            }
        }
        if ([finalUrl containsString:@"/quest/solo/"] && patchedStr && [patchedStr containsString:@"\"mission_auto_play\""]) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@",\"mission_auto_play\":\"[^\"]*\"" options:0 error:nil];
            NSString *stripped = [re stringByReplacingMatchesInString:patchedStr options:0 range:NSMakeRange(0, patchedStr.length) withTemplate:@""];
            if (![stripped isEqualToString:patchedStr]) {
                patchedStr = stripped;
                bodyModified = YES;
            }
        }
        if (bodyModified && patchedStr) {
            patchedStr = ResignRequestEnvelopeKey(patchedStr);
            newBody = [patchedStr dataUsingEncoding:NSUTF8StringEncoding];
            JLog(@"PATCHED_REQ %@ (%lu -> %lu bytes)", finalUrl, (unsigned long)req.HTTPBody.length, (unsigned long)newBody.length);
        }
    }

    if (isGamePost && req.HTTPBody.length > 0 &&
        ([finalUrl containsString:@"/quest/solo/"] || [finalUrl containsString:@"/pvp/"] || ([finalUrl containsString:@"/gacha/"] && ![finalUrl containsString:@"/gacha/list"]))) {
        NSData *logData = newBody ?: req.HTTPBody;
        NSString *bodyStr = [[NSString alloc] initWithData:logData encoding:NSUTF8StringEncoding];
        if (bodyStr.length > 2000) bodyStr = [bodyStr substringToIndex:2000];
        JLog(@"REQ_BODY %@ -> %@", finalUrl, bodyStr ?: @"<non-utf8>");
    }

    if (!urlChanged && !needsOpId && !needsAppVer && !needsClientHdr && !newBody) {
        if (!ShouldSkipHost(orig.host) || [orig.host.lowercaseString containsString:@"jumputien.com"]) {
            JLog(@"PASS %@ %@", req.HTTPMethod ?: @"GET", orig.absoluteString);
        }
        return req;
    }
    NSMutableURLRequest *mut = [req mutableCopy];
    if (urlChanged) mut.URL = rewritten;
    if (newBody) {
        mut.HTTPBody = newBody;
        [mut setValue:[NSString stringWithFormat:@"%lu", (unsigned long)newBody.length] forHTTPHeaderField:@"Content-Length"];
    }
    if (needsOpId) {
        NSString *opId = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
        [mut setValue:opId forHTTPHeaderField:@"X-Jumputi-Operation-Id"];
    }
    if (needsAppVer) {
        [mut setValue:IosVersionCodeString() forHTTPHeaderField:@"X-Jumputi-App-Version"];
    }
    if (needsClientHdr) {
        [mut setValue:IosClientHeaderValue() forHTTPHeaderField:@"X-Jumputi-Client"];
    }
    if (isGamePost && ![req valueForHTTPHeaderField:@"X-Jumputi-Internal"] &&
        ([rewritten.path isEqualToString:@"/v2_0_2/auth/login"] || [rewritten.path isEqualToString:@"/v2_0_2/auth/verify_user"])) {
        if (EnsureDeviceBootstrappedSync()) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSString *did = [ud stringForKey:@"JumputiOnlineDeviceId"];
            NSString *dtok = [ud stringForKey:@"JumputiOnlineDeviceToken"];
            if (did.length > 0) [mut setValue:did forHTTPHeaderField:@"X-Jumputi-Device-Id"];
            if (dtok.length > 0) [mut setValue:dtok forHTTPHeaderField:@"X-Jumputi-Device-Token"];
            if ([rewritten.path isEqualToString:@"/v2_0_2/auth/login"]) {
                NSString *grant = ReserveLaunchGrantSync();
                if (grant.length > 0) [mut setValue:grant forHTTPHeaderField:@"X-Jumputi-Launch-Grant"];
            }
        }
    }
    return mut;
}

// --- NSURLSession swizzles ---
static IMP orig_dataTaskWithRequest = NULL;
static IMP orig_dataTaskWithRequestCompletion = NULL;
static IMP orig_dataTaskWithURL = NULL;
static IMP orig_dataTaskWithURLCompletion = NULL;
static IMP orig_downloadTaskWithRequest = NULL;
static IMP orig_downloadTaskWithRequestCompletion = NULL;
static IMP orig_downloadTaskWithURL = NULL;
static IMP orig_downloadTaskWithURLCompletion = NULL;

static NSString *SigningKeyForIndex(NSString *idx) {
    static NSDictionary<NSString *, NSString *> *keys = nil;
    if (!keys) {
        keys = @{
            @"A1": @"Brynhildr", @"A2": @"Sculd", @"A3": @"Gunnr", @"A4": @"Hildr",
            @"B1": @"Gondur", @"B2": @"Hrist", @"B3": @"Mist", @"B4": @"Reginleif",
            @"C1": @"Hervor", @"C2": @"Alvitr", @"C3": @"Ortlinde", @"C4": @"Waltraute",
            @"D1": @"Schwertleite", @"D2": @"Helmwige", @"D3": @"Siegrune", @"D4": @"Grimgerde"
        };
    }
    return keys[idx];
}

static NSString *ResignEnvelopeKey(NSString *body) {
    NSRange idxKey = [body rangeOfString:@"\"index\":\""];
    NSRange keyField = [body rangeOfString:@"\"key\":\""];
    NSRange valMarker = [body rangeOfString:@",\"value\":"];
    NSRange trlMarker = [body rangeOfString:@",\"resource_update_required\":"];
    if (idxKey.location == NSNotFound || keyField.location == NSNotFound ||
        valMarker.location == NSNotFound || trlMarker.location == NSNotFound) {
        return body;
    }
    NSUInteger idxStart = NSMaxRange(idxKey);
    NSRange idxEnd = [body rangeOfString:@"\"" options:0 range:NSMakeRange(idxStart, body.length - idxStart)];
    if (idxEnd.location == NSNotFound) return body;
    NSString *idx = [body substringWithRange:NSMakeRange(idxStart, idxEnd.location - idxStart)];
    NSString *secret = SigningKeyForIndex(idx);
    if (!secret) return body;

    NSUInteger kStart = NSMaxRange(keyField);
    NSRange kEnd = [body rangeOfString:@"\"" options:0 range:NSMakeRange(kStart, body.length - kStart)];
    if (kEnd.location == NSNotFound) return body;

    NSUInteger pStart = NSMaxRange(valMarker);
    if (trlMarker.location <= pStart) return body;
    NSString *payload = [body substringWithRange:NSMakeRange(pStart, trlMarker.location - pStart)];
    payload = [payload stringByReplacingOccurrencesOfString:@"<" withString:@"\\u003C"];
    payload = [payload stringByReplacingOccurrencesOfString:@">" withString:@"\\u003E"];

    NSData *secData = [secret dataUsingEncoding:NSUTF8StringEncoding];
    NSData *msgData = [payload dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, secData.bytes, secData.length, msgData.bytes, msgData.length, mac);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", mac[i]];
    }
    return [body stringByReplacingCharactersInRange:NSMakeRange(kStart, kEnd.location - kStart) withString:hex];
}

static id PatchGachaObj(id obj) {
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
        for (id item in (NSArray *)obj) {
            [arr addObject:PatchGachaObj(item)];
        }
        return arr;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)obj count] + 2];
        for (id k in (NSDictionary *)obj) {
            d[k] = PatchGachaObj(((NSDictionary *)obj)[k]);
        }
        if (d[@"gacha_id"] && !d[@"gacha_tag_ids"]) {
            d[@"gacha_tag_ids"] = @[];
        }
        if (d[@"gacha_id"] && !d[@"must_display"]) {
            d[@"must_display"] = @NO;
        }
        return d;
    }
    return obj;
}

static void *gMstAttachedDb = NULL;
static void SyncSelector18005FromResponse(NSString *urlStr, NSString *body);

static NSString *const kSelector18005DefaultCsv =
    @"3,5,7,9,11,13,19,25,27,81,83,85,87,89,91,141,151,201,271,273,275,279,281,321,323,331,341,353,381,"
     "1001,1003,1005,1007,1011,1015,1017,1025,1027,1083,1085,1091,1093,1095,1101,1105,1133,1151,1161,1221,1231,1241,1243,1251,1261,1281,1283,1351,1353,1361,1371,1373,1381,1391,1401,1411,1451,1461,1481,1531,1541,1551,1601,1613,1617,1619,1633,1671,1681,1691,"
     "2001,2003,2005,2007,2011,2091,2093,2121,2131,2141,2151,2201,3001,4001,4003,4011,4013,4023,4051,4053,4061,4121,5001,5041,6001,7001,7003,7011,7061,7071,7091,7111,7121,8001,8003,8011,8101,8141,9001,"
     "10001,10011,10031,11001,11011,12001,12011,13001,14001,14003,14011,15001,15011,16001,17001,17011,18001,19001,19011,20001,20003,20061,21001,21003,21011,22001,22011,22041,23001,23003,23011,23061,23071,23081,23101,23131,"
     "24001,24005,24011,24013,24023,24071,24101,25001,25003,25005,25011,25013,25043,25061,25081,26001,26011,26013,26053,26061,26063,26065,26081,26101,27001,27011,27053,27091,27093,27111,27113,27123,27131,28001,28003,28011,28013,28023,28041,28063,28081,28083,28091,28103,"
     "29001,29003,29011,29015,29017,29041,29043,30001,30011,30071,31001,31003,31005,31011,31013,31063,31071,31101,31105,31121,31131,31153,31161,31231,31243,31281,31291,31331,31371,31391,31401,31411,31461,31471,31481,"
     "32001,32011,32071,32081,32101,32111,32131,32141,32171,32191,32193,32221,33001,33005,33011,33031,34001,34011,34041,35001,35011,36001,36003,36005,36009,36011,36013,36071,36075,36081,36083,36151,36171,"
     "37001,37003,37005,37007,37011,37013,37015,37063,37081,37083,37091,37111,37121,37181,37191,37231,38001,38003,38005,38009,38011,38015,38025,38071,38075,38091,38093,38101,38111,38115,38117,38211,38221,38223,38231,38291,"
     "39001,39003,39061,39101,40001,40003,40031,40051,40081,40101,40171,40181,41001,41003,41005,41007,41051,41053,41061,41091,41093,41101,41111,41161,41181,41185,41195,41201,41211,41241,41251,41261,41291,41301,42001,"
     "43001,43003,43005,43007,43015,43019,43023,43025,43031,43033,43051,43061,43063,43073,43081,43083,43091,43093,43095,43121,43131,43163,43165,43171,43173,43181,43211,43231,43233,43243,43251,43253,43293,43301,43331,43371,43441,45001,46021,46041,"
     "47001,47003,47005,47015,47023,47025,47027,47033,47071,47073,47081,47085,47089,47101,47111,47131,47133,47141,47151,47221,47223,47251,47275,47277,47281,47283,47291,47311,47321,47331,47341,47401,47461,47463,47471,47491,47501,"
     "48001,48003,48041,48071,49001,50001,50023,50031,50071,50081,50091,50121,50131,50171,50181,50191,50201,51001,51021,52001,52011,52031,53001,53003,53011,53023,53031,53051,54001,54003,54021,54031,54091,55001,55021,55031,55041,55051,55121,56001,56011,56021,56031,56041,57001,57003,57041,57071,58001,58011,59001,60001,60011,"
     "61001,61003,61005,61007,61033,61041,62001,62003,62011,62013,62051,62071,62081,62091,62131,63001,63003,63005,63013,63021,63033,63051,63053,63061,63063,63067,63081,63083,63151,63171,64001,64031,64041,64063,64081,65001,65013,65031,65061,66001,66031,66051,66071,66111,"
     "67001,67003,67005,67011,67013,67041,67043,67071,67081,67083,67091,67141,67161,67171,67211,67241,67251,67261,67321,67331,68001,69001,69003,70001,71001,72001,74001,74031,75001,75011,76001,76011,76031,76041,76051,77001,77021,78001,80001,83001,84001,85001,91001,91021,93001,95001,96001,97001,97011,98001,98021,98041,98051,98071,99001,"
     "100001,100021,100031,100041,101001,101003,101021,101041,101043,101051,101063,101081,101085,101093,101101,101103,101121,101123,101131,101133,101141,101143,101181,101231,101241,101243,101245,101271,101301,101341,101371,"
     "102001,102003,102011,102021,102061,102071,102121,102131,102151,102161,102171,103001,104001,104003,104031,104041,104051,105001,105003,105021,105041,105061,106001,106031,106041,106071,108001,109001,109011,109013,109021,109031,109041,110001,110003,110031,110041,110051,112011,112031,112041,112051,"
     "115001,116001,117001,118001,118021,119001,120001,121001,123001,124001,125001,126001,127001,129001,130001,130011,130021,130031,131001,301021,301051,301071,301101,301121,"
     "800001,800011,800021,800031,800041,800051,800061,800071,800081,800091,800111,800121,800131,800141,800151,800161,800171,800181,800191,800201,800211,800221,800241,800251,800261,800271,800281,801011,801021,801041,801051,801061";

static NSString *PatchGachaListBody(NSString *body) {
    NSRange valMarker = [body rangeOfString:@",\"value\":"];
    NSRange trlMarker = [body rangeOfString:@",\"resource_update_required\":"];
    if (valMarker.location == NSNotFound || trlMarker.location == NSNotFound || trlMarker.location <= NSMaxRange(valMarker)) {
        return body;
    }
    NSUInteger pStart = NSMaxRange(valMarker);
    NSString *payload = [body substringWithRange:NSMakeRange(pStart, trlMarker.location - pStart)];
    id parsed = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (!parsed) return body;
    id patchedObj = PatchGachaObj(parsed);
    NSData *newPayloadData = [NSJSONSerialization dataWithJSONObject:patchedObj options:0 error:nil];
    if (!newPayloadData) return body;
    NSString *newPayload = [[NSString alloc] initWithData:newPayloadData encoding:NSUTF8StringEncoding];
    if (!newPayload) return body;
    NSString *updated = [body stringByReplacingCharactersInRange:NSMakeRange(pStart, trlMarker.location - pStart) withString:newPayload];
    return ResignEnvelopeKey(updated);
}

static void SyncSelector18005FromResponse(NSString *urlStr, NSString *body) {
    if (!body) return;
    NSRange valMarker = [body rangeOfString:@",\"value\":"];
    NSRange trlMarker = [body rangeOfString:@",\"resource_update_required\":"];
    if (valMarker.location == NSNotFound || trlMarker.location == NSNotFound || trlMarker.location <= NSMaxRange(valMarker)) return;
    NSUInteger pStart = NSMaxRange(valMarker);
    NSString *payload = [body substringWithRange:NSMakeRange(pStart, trlMarker.location - pStart)];
    NSDictionary *val = [NSJSONSerialization JSONObjectWithData:[payload dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![val isKindOfClass:[NSDictionary class]]) return;
    if (![val[@"private_selection_pool"] boolValue]) return;
    NSDictionary *rare5 = val[@"rare5"];
    NSArray *objs = [rare5 isKindOfClass:[NSDictionary class]] ? rare5[@"objects"] : nil;
    if (![objs isKindOfClass:[NSArray class]] || objs.count < 200) return;
    NSMutableArray<NSString *> *idStrs = [NSMutableArray arrayWithCapacity:objs.count];
    for (id item in objs) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *t = item[@"type"];
        if (t && ![t isEqualToString:@"character"]) continue;
        NSInteger cid = [item[@"id"] respondsToSelector:@selector(integerValue)] ? [item[@"id"] integerValue] : 0;
        if (cid > 0) [idStrs addObject:[NSString stringWithFormat:@"%ld", (long)cid]];
    }
    if (idStrs.count < 200) return;
    NSString *csv = [idStrs componentsJoinedByString:@","];
    NSString *prev = [NSUserDefaults.standardUserDefaults stringForKey:@"JumputiSelector18005Ids"];
    if ([prev isEqualToString:csv]) return;
    [NSUserDefaults.standardUserDefaults setObject:csv forKey:@"JumputiSelector18005Ids"];
    JLog(@"SELECTOR_18005_CACHED %lu IDs from %@", (unsigned long)idStrs.count, urlStr);
    void *db = gMstAttachedDb;
    if (!db) return;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    typedef int (*prep_fn)(void *, const char *, int, void **, const char **);
    typedef int (*step_fn)(void *);
    typedef int (*fin_fn)(void *);
    prep_fn p_prep = (prep_fn)((uintptr_t)0x100347c6c + (uintptr_t)slide);
    step_fn p_step = (step_fn)((uintptr_t)0x100342a94 + (uintptr_t)slide);
    fin_fn p_fin = (fin_fn)((uintptr_t)0x10034108c + (uintptr_t)slide);
    auto execSql = ^int(const char *q) {
        void *st = NULL;
        int pr = p_prep(db, q, -1, &st, NULL);
        if (pr == 0 && st) { int sr = p_step(st); p_fin(st); return sr; }
        return pr;
    };
    execSql("BEGIN");
    execSql("DELETE FROM mst.select_gacha_characters WHERE gacha_id = 18005");
    for (NSUInteger i = 0; i < idStrs.count; i += 80) {
        NSMutableString *ins = [NSMutableString stringWithString:@"INSERT OR IGNORE INTO mst.select_gacha_characters (gacha_id, character_id) VALUES "];
        NSUInteger end = MIN(i + 80, idStrs.count);
        for (NSUInteger j = i; j < end; j++) {
            if (j > i) [ins appendString:@","];
            [ins appendFormat:@"(18005,%@)", idStrs[j]];
        }
        execSql(ins.UTF8String);
    }
    execSql("COMMIT");
    JLog(@"SELECTOR_18005_LIVE_SYNC updated mst.select_gacha_characters (%lu rows)", (unsigned long)idStrs.count);
}

static void ClearStaleResumeStashOnStatusZero(void) {
    void (^work)(void) = ^{
        intptr_t slide = _dyld_get_image_vmaddr_slide(0);
        void **instPtr = (void **)((uintptr_t)0x10277cfb8 + (uintptr_t)slide);
        void *mgr = *instPtr;
        int rcDel = -1;
        if (mgr) {
            void *db = *(void **)((uintptr_t)mgr + 0x28);
            if (db) {
                typedef int (*prep_fn)(void *, const char *, int, void **, const char **);
                typedef int (*step_fn)(void *);
                typedef int (*fin_fn)(void *);
                prep_fn p_prep = (prep_fn)((uintptr_t)0x100347c6c + (uintptr_t)slide);
                step_fn p_step = (step_fn)((uintptr_t)0x100342a94 + (uintptr_t)slide);
                fin_fn p_fin = (fin_fn)((uintptr_t)0x10034108c + (uintptr_t)slide);
                void *stmt = NULL;
                if (p_prep(db, "DELETE FROM usr.temporary_store", -1, &stmt, NULL) == 0 && stmt) {
                    rcDel = p_step(stmt);
                    p_fin(stmt);
                }
            }
        }
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        for (NSString *k in @[@"CRBV", @"CRBV_R", @"PVP_CYCLE_STASHED_DATA",
                              @"70dbaf73c15096c5963fb6117d37b29d975499e56633d9722a19d44f1ae8e2b",
                              @"0ec2cef3b9d146773484ecee6c7c103dc70c48ec37cd182e0a086b7fb1de69b"]) {
            [ud removeObjectForKey:k];
        }
        [ud synchronize];
        JLog(@"STALE_RESUME_CLEARED rcDel=%d", rcDel);
    };
    if ([NSThread isMainThread]) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}

static NSString *ReplaceLegacyOriginPort(NSString *body, NSString *origin, NSString *authority) {
    if (!body) return nil;
    NSString *out = body;
    if (origin.length > 0) {
        NSRegularExpression *rxUrl = [NSRegularExpression regularExpressionWithPattern:@"https?://(?:\\d{1,3}\\.){3}\\d{1,3}:18467" options:0 error:nil];
        if (rxUrl) {
            out = [rxUrl stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:[NSRegularExpression escapedTemplateForString:origin]];
        }
    }
    if (authority.length > 0) {
        NSRegularExpression *rxHost = [NSRegularExpression regularExpressionWithPattern:@"(?:\\d{1,3}\\.){3}\\d{1,3}:18467" options:0 error:nil];
        if (rxHost) {
            out = [rxHost stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:[NSRegularExpression escapedTemplateForString:authority]];
        }
    }
    return out;
}

static void MaybeShowAutoAssetsPrompt(void);
static NSData *PatchResponseData(NSString *urlStr, NSData *data) {
    if (!data || data.length == 0) return data;
    if ([urlStr containsString:@"/auth/v3.5/authorization"] || [urlStr containsString:@"/auth/v3.6/authentication"]) {
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"userToken"] isKindOfClass:[NSString class]]) {
            SaveSdkToken(obj[@"userToken"]);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                EnsureDeviceBootstrappedSync();
            });
        }
    }
    if ([urlStr containsString:@"/v3.2/config/"] || [urlStr containsString:@"/v1/LGYDS/"]) {
        NSString *origin = EffectiveGameOrigin();
        NSURLComponents *origComp = [NSURLComponents componentsWithString:origin];
        NSString *authority = (origComp.port != nil)
            ? [NSString stringWithFormat:@"%@:%@", origComp.host ?: @"play.jumputien.com", origComp.port]
            : (origComp.host ?: @"play.jumputien.com");

        if ([urlStr containsString:@"/v3.2/config/"]) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
            if ([obj isKindOfClass:[NSMutableDictionary class]]) {
                NSMutableDictionary *dict = (NSMutableDictionary *)obj;
                if ([dict[@"data"] isKindOfClass:[NSMutableDictionary class]]) {
                    dict[@"data"][@"domain"] = authority;
                }
                if ([dict[@"domains"] isKindOfClass:[NSMutableDictionary class]]) {
                    NSMutableDictionary *doms = dict[@"domains"];
                    for (NSString *k in [doms allKeys]) doms[k] = authority;
                }
                NSMutableDictionary *ctx = [dict[@"contextUrls"] isKindOfClass:[NSMutableDictionary class]]
                    ? dict[@"contextUrls"] : [NSMutableDictionary new];
                ctx[@"billingGWServerIP"] = [origin stringByAppendingString:@"/billing"];
                ctx[@"gameServerIP"] = origin;
                ctx[@"cdnServerIP"] = @"https://jumputien.com/cdn/assets";
                ctx[@"httpsServerIP"] = origin;
                ctx[@"termsURL"] = [origin stringByAppendingString:@"/terms"];
                ctx[@"guestAuthServerIP"] = origin;
                dict[@"contextUrls"] = ctx;
                dict[@"allowedProviders"] = [@{
                    @"GUEST": @{},
                    @"LINE": @{@"permissions": @[@"trident.user.key", @"profile", @"friends", @"timeline.post", @"message.write"]},
                    @"GENERIC": @{},
                    @"APPLE": @{},
                    @"FACEBOOK": @{}
                } mutableCopy];
                dict[@"allowedServices"] = [@[
                    @"GRAPH", @"NOTICE", @"TERMVIEW", @"BILLING", @"SOCIAL",
                    @"OPENCHAT", @"NELO", @"PUSH", @"TRACKIT", @"MARKETINGAD",
                    @"PROMOTION", @"INSIGHTS"
                ] mutableCopy];
                NSData *patched = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil] ?: data;
                JLog(@"JSON_PATCHED %@ (%lu -> %lu bytes origin=%@)", urlStr, (unsigned long)data.length, (unsigned long)patched.length, origin);
                return patched;
            }
        }
        NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (body) {
            body = ReplaceLegacyOriginPort(body, origin, authority);
            if (RtPvpEnabled() && ![origin isEqualToString:@"https://play.jumputien.com"]) {
                body = [body stringByReplacingOccurrencesOfString:@"https://play.jumputien.com" withString:origin];
                body = [body stringByReplacingOccurrencesOfString:@"play.jumputien.com" withString:authority];
            }
            NSData *patched = [body dataUsingEncoding:NSUTF8StringEncoding] ?: data;
            JLog(@"JSON_PATCHED %@ (%lu -> %lu bytes origin=%@)", urlStr, (unsigned long)data.length, (unsigned long)patched.length, origin);
            return patched;
        }
    } else if ([urlStr containsString:@"/auth/login"] || [urlStr containsString:@"/player/status"]) {
        NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (data.length > 0) {
            id rootObj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([rootObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *rootDict = (NSDictionary *)rootObj;
                NSDictionary *valDict = [rootDict[@"value"] isKindOfClass:[NSDictionary class]] ? rootDict[@"value"] : rootDict;
                int64_t parsedPid = 0;
                NSString *parsedName = nil;
                if ([urlStr containsString:@"/auth/login"]) {
                    if ([valDict[@"player_id"] respondsToSelector:@selector(longLongValue)]) {
                        parsedPid = [valDict[@"player_id"] longLongValue];
                    } else if ([rootDict[@"player_id"] respondsToSelector:@selector(longLongValue)]) {
                        parsedPid = [rootDict[@"player_id"] longLongValue];
                    }
                } else {
                    NSDictionary *ps = [valDict[@"player_status"] isKindOfClass:[NSDictionary class]] ? valDict[@"player_status"] : nil;
                    NSDictionary *st = [ps[@"status"] isKindOfClass:[NSDictionary class]] ? ps[@"status"] : nil;
                    if ([st[@"id"] respondsToSelector:@selector(longLongValue)]) {
                        parsedPid = [st[@"id"] longLongValue];
                    } else if ([ps[@"id"] respondsToSelector:@selector(longLongValue)]) {
                        parsedPid = [ps[@"id"] longLongValue];
                    } else if ([ps[@"friend_code"] respondsToSelector:@selector(longLongValue)]) {
                        parsedPid = [ps[@"friend_code"] longLongValue];
                    }
                    if ([st[@"name"] isKindOfClass:[NSString class]]) parsedName = st[@"name"];
                    else if ([valDict[@"player_name"] isKindOfClass:[NSString class]]) parsedName = valDict[@"player_name"];
                }
                if (parsedPid > 0 && parsedPid < 1900000000LL) {
                    gLocalPlayerId = parsedPid;
                    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)parsedPid forKey:@"JumputiRtLastPid"];
                }
                if (parsedName.length > 0 && parsedName.UTF8String) {
                    gLocalPlayerName = parsedName.UTF8String;
                }
            }
        }
        if ([urlStr containsString:@"/player/status"] && body) {
            BOOL hasTx = [body containsString:@"quest_transaction"] || [body containsString:@"unfinished"] || [body containsString:@"battle_recovery"];
            NSInteger cq = ExtractJsonIntField(body, @"current_quest_id");
            NSInteger cs = ExtractJsonIntField(body, @"current_stage_id");
            JLog(@"STATUS_FLAGS hasTx=%d cq=%ld cs=%ld pid=%lld len=%lu", hasTx ? 1 : 0, (long)cq, (long)cs, gLocalPlayerId, (unsigned long)body.length);
            if (cq == 0 && cs == 0 && [body containsString:@"\"current_quest_id\":"]) {
                ClearStaleResumeStashOnStatusZero();
            }
            MaybeShowAutoAssetsPrompt();
        }
        if (body && [body containsString:@"\"hyper_dimension_battle\":{"] && ![body containsString:@"\"friendship_powers\""]) {
            body = [body stringByReplacingOccurrencesOfString:@"\"hyper_dimension_battle\":{" withString:@"\"hyper_dimension_battle\":{\"friendship_powers\":[],"];
            body = ResignEnvelopeKey(body);
            NSData *patched = [body dataUsingEncoding:NSUTF8StringEncoding] ?: data;
            JLog(@"LOGIN_PATCHED %@ (%lu -> %lu bytes)", urlStr, (unsigned long)data.length, (unsigned long)patched.length);
            return patched;
        }
    } else if ([urlStr containsString:@"/auth/version"]) {
        NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (body) {
            body = ReplaceLegacyOriginPort(body, EffectiveGameOrigin(), nil);
            if (![body containsString:@"\"package_url\":"]) {
                body = [body stringByReplacingOccurrencesOfString:@",\"value\":{" withString:@",\"value\":{\"package_url\":\"https://jumputien.com/cdn/assets/40361\","];
            }
            body = ResignEnvelopeKey(body);
            NSData *patched = [body dataUsingEncoding:NSUTF8StringEncoding] ?: data;
            JLog(@"AUTHVER_PATCHED %@ (%lu -> %lu bytes)", urlStr, (unsigned long)data.length, (unsigned long)patched.length);
            return patched;
        }
    } else if ([urlStr containsString:@"/gacha/"]) {
        NSString *body = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (body) {
            body = PatchGachaListBody(body);
            if ([urlStr containsString:@"/gacha/character_list"]) {
                SyncSelector18005FromResponse(urlStr, body);
            }
            if ([body containsString:@"\"code\":2003"] && ([body containsString:@"GACHA_UNIT_LIMIT"] || [body containsString:@"UNIT_FOLDER_FULL"])) {
                body = [body stringByReplacingOccurrencesOfString:@"\"code\":2003" withString:@"\"code\":3903"];
                body = ResignEnvelopeKey(body);
                JLog(@"GACHA_BOX_FULL_PATCHED 2003->3903 on %@", urlStr);
            }
            NSData *patched = [body dataUsingEncoding:NSUTF8StringEncoding] ?: data;
            JLog(@"GACHA_PATCHED %@ (%lu -> %lu bytes)", urlStr, (unsigned long)data.length, (unsigned long)patched.length);
            return patched;
        }
    }
    return data;
}

// --- Dynamic delegate hooking for NSURLSessionDataDelegate & NSURLConnectionDataDelegate ---
static NSString *const gHookLock = @"JumputiHookLock";
static NSMutableSet<NSString *> *gHookedSessionDelegates = nil;
static NSMutableSet<NSString *> *gHookedConnDelegates = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigImps = nil;
static NSMutableDictionary<NSValue *, NSMutableData *> *gConnBuffers = nil;

static void SaveOrigIMP(Class cls, SEL sel, IMP imp) {
    if (!gOrigImps) gOrigImps = [NSMutableDictionary new];
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
    gOrigImps[key] = [NSValue valueWithPointer:(const void *)imp];
}

static IMP GetOrigIMP(id self, SEL sel) {
    Class cls = [self class];
    while (cls) {
        NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
        NSValue *v = gOrigImps[key];
        if (v) return (IMP)[v pointerValue];
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static void hook_sessDidReceiveResponse(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *task, NSURLResponse *resp, void (^completionHandler)(NSURLSessionResponseDisposition)) {
    NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
    JLog(@"SESS_RESP %ld %@", (long)code, task.currentRequest.URL.absoluteString ?: @"?");
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSURLResponse *, id))orig)(self, _cmd, session, task, resp, completionHandler);
    } else if (completionHandler) {
        completionHandler(NSURLSessionResponseAllow);
    }
}

static void hook_sessDidReceiveData(id self, SEL _cmd, NSURLSession *session, NSURLSessionDataTask *task, NSData *data) {
    NSString *urlStr = task.currentRequest.URL.absoluteString ?: @"?";
    NSData *outData = PatchResponseData(urlStr, data);
    JLog(@"SESS_DATA %@ (%lu bytes)", urlStr, (unsigned long)outData.length);
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, NSURLSession *, NSURLSessionDataTask *, NSData *))orig)(self, _cmd, session, task, outData);
    }
}

static void hook_sessDidComplete(id self, SEL _cmd, NSURLSession *session, NSURLSessionTask *task, NSError *err) {
    if (err) {
        JLog(@"SESS_ERR %@ err=%@", task.currentRequest.URL.absoluteString ?: @"?", err.localizedDescription);
    }
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, NSURLSession *, NSURLSessionTask *, NSError *))orig)(self, _cmd, session, task, err);
    }
}

static void HookSessionDelegate(id delegate) {
    if (!delegate) return;
    Class cls = [delegate class];
    NSString *clsName = NSStringFromClass(cls);
    @synchronized (gHookLock) {
        if (!gHookedSessionDelegates) gHookedSessionDelegates = [NSMutableSet new];
        if ([gHookedSessionDelegates containsObject:clsName]) return;
        [gHookedSessionDelegates addObject:clsName];
        SEL sResp = @selector(URLSession:dataTask:didReceiveResponse:completionHandler:);
        Method mResp = class_getInstanceMethod(cls, sResp);
        if (mResp) SaveOrigIMP(cls, sResp, method_setImplementation(mResp, (IMP)hook_sessDidReceiveResponse));
        SEL sData = @selector(URLSession:dataTask:didReceiveData:);
        Method mData = class_getInstanceMethod(cls, sData);
        if (mData) SaveOrigIMP(cls, sData, method_setImplementation(mData, (IMP)hook_sessDidReceiveData));
        SEL sComp = @selector(URLSession:task:didCompleteWithError:);
        Method mComp = class_getInstanceMethod(cls, sComp);
        if (mComp) SaveOrigIMP(cls, sComp, method_setImplementation(mComp, (IMP)hook_sessDidComplete));
    }
}

static BOOL ShouldBufferConnURL(NSString *urlStr) {
    return urlStr && ([urlStr containsString:@"/auth/login"] || [urlStr containsString:@"/player/status"] || [urlStr containsString:@"/gacha/"] || [urlStr containsString:@"/auth/version"] || [urlStr containsString:@"/giftbox/receive_gift"] || [urlStr containsString:@"/quest/solo/"]);
}

static void hook_connDidReceiveResponse(id self, SEL _cmd, NSURLConnection *conn, NSURLResponse *resp) {
    NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
    NSString *urlStr = conn.currentRequest.URL.absoluteString ?: @"?";
    JLog(@"CONN_RESP %ld %@", (long)code, urlStr);
    if (code == 426) HandleUpgradeRequiredIfNeeded(code, nil);
    CheckForceKillFromResponse(resp, nil);
    if (ShouldBufferConnURL(urlStr)) {
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)conn];
        @synchronized (gHookLock) {
            if (!gConnBuffers) gConnBuffers = [NSMutableDictionary new];
            gConnBuffers[key] = [NSMutableData new];
        }
    }
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL, NSURLConnection *, NSURLResponse *))orig)(self, _cmd, conn, resp);
}

static void hook_connDidReceiveData(id self, SEL _cmd, NSURLConnection *conn, NSData *data) {
    NSString *urlStr = conn.currentRequest.URL.absoluteString ?: @"?";
    if (ShouldBufferConnURL(urlStr)) {
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)conn];
        NSMutableData *buf = nil;
        @synchronized (gHookLock) { buf = gConnBuffers[key]; }
        if (buf) {
            [buf appendData:data];
            return;
        }
    }
    NSData *outData = PatchResponseData(urlStr, data);
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL, NSURLConnection *, NSData *))orig)(self, _cmd, conn, outData);
}

static dispatch_semaphore_t gMasterDbSem = nil;
static UIButton *gLogButton = nil;
static const unsigned long long kMasterDbFallbackSize = 265408512ULL;

static void ClearTwKeyFlag(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    volatile uint16_t *flagsPtr = (volatile uint16_t *)((uintptr_t)0x1027505ac + (uintptr_t)slide);
    uint16_t cur = *flagsPtr;
    if ((cur & 0x3e00) == 0x200) {
        *flagsPtr = (uint16_t)(cur & ~0x3e00);
        JLog(@"CLEARED TW DB key flag (0x%x -> 0x%x)", cur, *flagsPtr);
    }
}

static void SetLogButtonTitle(NSString *title) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *t = [title isEqualToString:@"LOG"] ? @"Menu" : title;
        if (gLogButton) [gLogButton setTitle:t forState:UIControlStateNormal];
    });
}

static NSSet<NSString *> *gCdnAssetPaths = nil;
static NSMutableSet<NSString *> *gFailedAssetPaths = nil;
static NSMutableSet<NSString *> *gActiveComicIds = nil;
static NSString *gCdnCacheDir = nil;
static NSURLSession *gAssetSession = nil;
static NSString *const gAssetLock = @"JumputiAssetLock";
static std::mutex gPathCacheMutex;
static std::unordered_map<std::string, std::string> gFullPathResolvedCache;
static std::unordered_set<std::string> gFullPathMissCache;
static std::unordered_set<std::string> gExistTrueCache;
static std::unordered_set<std::string> gExistFalseCache;

static void ClearAssetNegativeCaches(void) {
    std::lock_guard<std::mutex> lk(gPathCacheMutex);
    gFullPathMissCache.clear();
    gExistFalseCache.clear();
}

static inline bool FastFileExists(NSString *p) {
    if (!p || p.length == 0) return false;
    const char *utf8 = p.UTF8String;
    return utf8 && access(utf8, F_OK) == 0;
}

static NSString *Md5HexForFile(NSString *path) {
    if (!path) return nil;
    FILE *fp = fopen(path.UTF8String, "rb");
    if (!fp) return nil;
    CC_MD5_CTX ctx;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_Init(&ctx);
    uint8_t buf[65536];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        CC_MD5_Update(&ctx, buf, (CC_LONG)n);
    }
    fclose(fp);
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5_Final(digest, &ctx);
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static void SyncCustomBgmTracksOtaAsync(NSArray<NSString *> *destDirs) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *manifestUrlStr = @"https://jumputien.com/cdn/bgm/bgm_manifest.json";
        NSURL *manifestUrl = [NSURL URLWithString:manifestUrlStr];
        if (!manifestUrl) return;
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.timeoutIntervalForRequest = 6.0;
        cfg.timeoutIntervalForResource = 15.0;
        NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];

        dispatch_semaphore_t mSem = dispatch_semaphore_create(0);
        __block NSData *mData = nil;
        __block NSInteger mStatus = 0;
        __block NSError *mErr = nil;
        NSMutableURLRequest *mReq = [NSMutableURLRequest requestWithURL:manifestUrl cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
        [[sess dataTaskWithRequest:mReq completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if ([resp isKindOfClass:[NSHTTPURLResponse class]]) mStatus = ((NSHTTPURLResponse *)resp).statusCode;
            mData = data;
            mErr = err;
            dispatch_semaphore_signal(mSem);
        }] resume];
        dispatch_semaphore_wait(mSem, dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_SEC));

        if (mErr || mStatus != 200 || mData.length == 0) {
            JLog(@"BGM_OTA offline/fallback status=%ld err=%@", (long)mStatus, mErr.localizedDescription ?: @"none");
            [sess finishTasksAndInvalidate];
            return;
        }
        id obj = [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
            JLog(@"BGM_OTA invalid manifest json");
            [sess finishTasksAndInvalidate];
            return;
        }
        NSDictionary *manifest = (NSDictionary *)obj;
        NSString *version = [manifest[@"version"] isKindOfClass:[NSString class]] ? manifest[@"version"] : @"";
        NSString *baseUrl = [manifest[@"base_url"] isKindOfClass:[NSString class]] ? manifest[@"base_url"] : @"https://jumputien.com/cdn/bgm";
        while ([baseUrl hasSuffix:@"/"]) baseUrl = [baseUrl substringToIndex:baseUrl.length - 1];
        NSArray *tracks = [manifest[@"tracks"] isKindOfClass:[NSArray class]] ? manifest[@"tracks"] : nil;
        if (!tracks || tracks.count == 0) {
            JLog(@"BGM_OTA empty tracks list version=%@", version);
            [sess finishTasksAndInvalidate];
            return;
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSDictionary *oldMap = [ud dictionaryForKey:@"JumputiOtaBgmMd5Map"];
        NSMutableDictionary *newMap = oldMap ? [oldMap mutableCopy] : [NSMutableDictionary new];

        NSURLSessionConfiguration *dlCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        dlCfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        dlCfg.timeoutIntervalForRequest = 10.0;
        dlCfg.timeoutIntervalForResource = 30.0;
        NSURLSession *dlSess = [NSURLSession sessionWithConfiguration:dlCfg];

        NSInteger updated = 0, upToDate = 0, failed = 0;
        for (id item in tracks) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *tr = (NSDictionary *)item;
            NSString *fn = [tr[@"filename"] isKindOfClass:[NSString class]] ? tr[@"filename"] : nil;
            if (fn.length == 0 || [fn containsString:@"/"]) continue;
            NSString *trUrlStr = ([tr[@"url"] isKindOfClass:[NSString class]] && [tr[@"url"] length] > 8)
                ? tr[@"url"] : [NSString stringWithFormat:@"%@/%@", baseUrl, fn];
            unsigned long long expBytes = [tr[@"bytes"] respondsToSelector:@selector(unsignedLongLongValue)]
                ? [tr[@"bytes"] unsignedLongLongValue] : 0;
            NSString *expMd5 = [tr[@"md5"] isKindOfClass:[NSString class]] ? [tr[@"md5"] lowercaseString] : @"";

            NSString *storedMd5 = [newMap[fn] isKindOfClass:[NSString class]] ? [newMap[fn] lowercaseString] : @"";
            BOOL allValid = (expMd5.length > 0 && [storedMd5 isEqualToString:expMd5]);
            if (allValid) {
                for (NSString *dir in destDirs) {
                    NSString *dst = [dir stringByAppendingPathComponent:fn];
                    NSDictionary *da = [fm attributesOfItemAtPath:dst error:nil];
                    unsigned long long dsz = [da[NSFileSize] unsignedLongLongValue];
                    if ((expBytes > 0 && dsz != expBytes) || dsz == 0) {
                        allValid = NO;
                        break;
                    }
                }
            }
            if (allValid) {
                upToDate++;
                continue;
            }

            NSURL *trUrl = [NSURL URLWithString:trUrlStr];
            if (!trUrl) { failed++; continue; }
            dispatch_semaphore_t dSem = dispatch_semaphore_create(0);
            __block NSString *tmpFilePath = nil;
            __block NSInteger dStatus = 0;
            __block NSError *dErr = nil;
            NSMutableURLRequest *dReq = [NSMutableURLRequest requestWithURL:trUrl cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10.0];
            [[dlSess downloadTaskWithRequest:dReq completionHandler:^(NSURL *location, NSURLResponse *resp, NSError *err) {
                if ([resp isKindOfClass:[NSHTTPURLResponse class]]) dStatus = ((NSHTTPURLResponse *)resp).statusCode;
                dErr = err;
                if (!err && dStatus == 200 && location) {
                    NSString *staging = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"bgm_ota_%@_%u.tmp", fn, arc4random()]];
                    [[NSFileManager defaultManager] removeItemAtPath:staging error:nil];
                    if ([[NSFileManager defaultManager] copyItemAtPath:location.path toPath:staging error:nil]) {
                        tmpFilePath = staging;
                    }
                }
                dispatch_semaphore_signal(dSem);
            }] resume];
            dispatch_semaphore_wait(dSem, dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_SEC));

            if (!tmpFilePath) {
                JLog(@"BGM_OTA dl_failed %@ status=%ld err=%@", fn, (long)dStatus, dErr.localizedDescription ?: @"none");
                failed++;
                continue;
            }
            NSDictionary *ta = [fm attributesOfItemAtPath:tmpFilePath error:nil];
            unsigned long long gotBytes = [ta[NSFileSize] unsignedLongLongValue];
            NSString *gotMd5 = Md5HexForFile(tmpFilePath) ?: @"";
            if ((expBytes > 0 && gotBytes != expBytes) || (expMd5.length == 32 && ![gotMd5 isEqualToString:expMd5])) {
                JLog(@"BGM_OTA verify_failed %@ got_bytes=%llu exp_bytes=%llu got_md5=%@ exp_md5=%@", fn, gotBytes, expBytes, gotMd5, expMd5);
                [fm removeItemAtPath:tmpFilePath error:nil];
                failed++;
                continue;
            }

            BOOL replacedAll = YES;
            for (NSString *dir in destDirs) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *dst = [dir stringByAppendingPathComponent:fn];
                NSString *dstTmp = [dir stringByAppendingPathComponent:[fn stringByAppendingString:@".ota_tmp"]];
                [fm removeItemAtPath:dstTmp error:nil];
                if ([fm copyItemAtPath:tmpFilePath toPath:dstTmp error:nil]) {
                    if (rename(dstTmp.UTF8String, dst.UTF8String) != 0) {
                        [fm removeItemAtPath:dst error:nil];
                        if (![fm moveItemAtPath:dstTmp toPath:dst error:nil]) {
                            replacedAll = NO;
                        }
                    }
                } else {
                    replacedAll = NO;
                }
            }
            [fm removeItemAtPath:tmpFilePath error:nil];
            if (replacedAll) {
                if (expMd5.length > 0) newMap[fn] = expMd5;
                else if (gotMd5.length > 0) newMap[fn] = gotMd5;
                updated++;
                JLog(@"BGM_OTA updated %@ (%llu bytes md5=%@)", fn, gotBytes, gotMd5);
            } else {
                JLog(@"BGM_OTA replace_failed %@", fn);
                failed++;
            }
        }
        [ud setObject:newMap forKey:@"JumputiOtaBgmMd5Map"];
        if (version.length > 0) [ud setObject:version forKey:@"JumputiOtaBgmVersion"];
        [ud synchronize];
        [dlSess finishTasksAndInvalidate];
        [sess finishTasksAndInvalidate];
        JLog(@"BGM_OTA done version=%@ updated=%ld up_to_date=%ld failed=%ld", version, (long)updated, (long)upToDate, (long)failed);
    });
}

static void SyncCustomBgmTracks(void) {
    NSString *resBgmDir = [[NSBundle mainBundle].resourcePath stringByAppendingPathComponent:@"BGM"];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSMutableArray<NSString *> *destDirs = [NSMutableArray new];
    NSArray *libPaths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    if (libPaths.count > 0) {
        NSString *yds = [libPaths[0] stringByAppendingPathComponent:@"YDS"];
        [destDirs addObject:[yds stringByAppendingPathComponent:@"_assets_/BGM"]];
        [destDirs addObject:[yds stringByAppendingPathComponent:@"_assets_/40361/BGM"]];
    }
    NSArray *docPaths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docPaths.count > 0) {
        [destDirs addObject:[docPaths[0] stringByAppendingPathComponent:@"_assets_/BGM"]];
        [destDirs addObject:[docPaths[0] stringByAppendingPathComponent:@"_assets_/40361/BGM"]];
    }

    for (NSString *dir in destDirs) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    // Seed ONLY missing or empty (size == 0) files from app bundle BGM/ so offline first-launch works.
    if ([fm fileExistsAtPath:resBgmDir]) {
        NSArray *bundledTracks = @[@"SBG_01001.cks", @"SBG_02001.cks", @"SBG_02005.cks", @"SBG_14001.cks"];
        NSInteger seeded = 0;
        for (NSString *fn in bundledTracks) {
            NSString *src = [resBgmDir stringByAppendingPathComponent:fn];
            NSDictionary *sa = [fm attributesOfItemAtPath:src error:nil];
            unsigned long long ssz = [sa[NSFileSize] unsignedLongLongValue];
            if (ssz == 0) continue;
            for (NSString *dir in destDirs) {
                NSString *dst = [dir stringByAppendingPathComponent:fn];
                NSDictionary *da = [fm attributesOfItemAtPath:dst error:nil];
                unsigned long long dsz = [da[NSFileSize] unsignedLongLongValue];
                if (dsz == 0) {
                    [fm removeItemAtPath:dst error:nil];
                    if ([fm copyItemAtPath:src toPath:dst error:nil]) {
                        seeded++;
                    }
                }
            }
        }
        if (seeded > 0) {
            JLog(@"BGM_OTA seeded %ld missing/empty bundled track copies", (long)seeded);
        }
    }

    SyncCustomBgmTracksOtaAsync([destDirs copy]);
}

static void InitCdnAssetCache(void) {
    NSArray *libPaths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    if (libPaths.count > 0) {
        gCdnCacheDir = [[libPaths[0] stringByAppendingPathComponent:@"YDS"] stringByAppendingPathComponent:@"_assets_/40361"];
        [[NSFileManager defaultManager] createDirectoryAtPath:gCdnCacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    SyncCustomBgmTracks();
    gFailedAssetPaths = [NSMutableSet new];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 6.0;
    cfg.timeoutIntervalForResource = 12.0;
    gAssetSession = [NSURLSession sessionWithConfiguration:cfg];

    NSString *listPath = [[NSBundle mainBundle] pathForResource:@"fg_paths" ofType:@"txt"];
    if (listPath) {
        NSString *txt = [NSString stringWithContentsOfFile:listPath encoding:NSUTF8StringEncoding error:nil];
        if (txt.length > 0) {
            NSArray<NSString *> *lines = [txt componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            gCdnAssetPaths = [NSSet setWithArray:lines];
            JLog(@"CDN_PATHS loaded %lu entries", (unsigned long)gCdnAssetPaths.count);
        }
    }
}

static BOOL gStartupScanDone = NO;

static NSString *EnsureCdnAsset(NSString *rawPath);

static void PrefetchComicAssetsAsync(NSString *cid) {
    if (!cid || !gCdnAssetPaths) return;
    NSString *komaPrefix = [NSString stringWithFormat:@"quest_event_talk/bt_quest_koma_talk_%@_", cid];
    NSString *cmdPrefix = [NSString stringWithFormat:@"quest_event_talk/comic_command_%@_", cid];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        EnsureCdnAsset(@"quest_event_talk/resource_comic_frame.brit");
        NSMutableArray<NSString *> *targets = [NSMutableArray new];
        for (NSString *rel in gCdnAssetPaths) {
            if ([rel hasPrefix:komaPrefix] || [rel hasPrefix:cmdPrefix]) {
                [targets addObject:rel];
            }
        }
        if (targets.count == 0) return;
        dispatch_semaphore_t sem = dispatch_semaphore_create(6);
        dispatch_group_t grp = dispatch_group_create();
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        for (NSString *rel in targets) {
            dispatch_group_async(grp, q, ^{
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                EnsureCdnAsset(rel);
                dispatch_semaphore_signal(sem);
            });
        }
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    });
}

static NSString *NormalizeAssetRelPath(NSString *p) {
    if (!p || p.length == 0) return nil;
    if ([p containsString:@".."]) {
        NSMutableArray<NSString *> *stack = [NSMutableArray array];
        for (NSString *comp in [p pathComponents]) {
            if ([comp isEqualToString:@"/"] || [comp isEqualToString:@"."] || comp.length == 0) continue;
            if ([comp isEqualToString:@".."]) {
                if (stack.count > 0) [stack removeLastObject];
            } else {
                [stack addObject:comp];
            }
        }
        p = [stack componentsJoinedByString:@"/"];
    }
    NSRange r40361 = [p rangeOfString:@"Library/YDS/assets/40361/"];
    if (r40361.location != NSNotFound) p = [p substringFromIndex:NSMaxRange(r40361)];
    NSRange rAssets = [p rangeOfString:@"Library/YDS/assets/"];
    if (rAssets.location != NSNotFound) p = [p substringFromIndex:NSMaxRange(rAssets)];
    NSRange rU40361 = [p rangeOfString:@"Library/YDS/_assets_/40361/"];
    if (rU40361.location != NSNotFound) p = [p substringFromIndex:NSMaxRange(rU40361)];
    NSRange rUAssets = [p rangeOfString:@"Library/YDS/_assets_/"];
    if (rUAssets.location != NSNotFound) p = [p substringFromIndex:NSMaxRange(rUAssets)];
    if (gCdnCacheDir && [p hasPrefix:gCdnCacheDir]) {
        p = [p substringFromIndex:gCdnCacheDir.length];
    }
    while ([p hasPrefix:@"/"]) p = [p substringFromIndex:1];
    if ([p hasPrefix:@"ios_local/"]) p = [p substringFromIndex:10];
    if ([p hasPrefix:@"_assets_/40361/"]) p = [p substringFromIndex:15];
    if ([p hasPrefix:@"40361/"]) p = [p substringFromIndex:6];
    if ([p hasPrefix:@"ss_character_motioncommon/"]) {
        p = [@"ss_character_motion/common/" stringByAppendingString:[p substringFromIndex:26]];
    }
    NSString *ceSkillPrefix = @"sprite_studio/chara_effect/common/skilleffect/";
    if ([p hasPrefix:ceSkillPrefix]) {
        p = [@"ss_character_motion/common/skilleffect/" stringByAppendingString:[p substringFromIndex:ceSkillPrefix.length]];
    }
    if ([p hasPrefix:@"bt_quest_koma_talk_"] || [p hasPrefix:@"comic_command_"]) {
        p = [@"quest_event_talk/" stringByAppendingString:p];
    }
    if ([p hasPrefix:@"quest_event_talk/comic_command_"]) {
        NSString *rest = [p substringFromIndex:31];
        NSRange us = [rest rangeOfString:@"_"];
        if (us.location != NSNotFound && us.location > 0) {
            NSString *cid = [rest substringToIndex:us.location];
            BOOL added = NO;
            @synchronized (gAssetLock) {
                if (!gActiveComicIds) gActiveComicIds = [NSMutableSet new];
                if (![gActiveComicIds containsObject:cid]) {
                    [gActiveComicIds addObject:cid];
                    added = YES;
                }
            }
            if (added) {
                PrefetchComicAssetsAsync(cid);
            }
        }
    }
    if ([p hasPrefix:@"ui/bg_event_"] || [p hasPrefix:@"ui/title_event_"]) {
        for (NSString *sub in @[@"mypage.csv", @"90_bg/", @"01_start/"]) {
            NSRange r = [p rangeOfString:sub];
            if (r.location != NSNotFound && r.location > 0 && [p characterAtIndex:r.location - 1] != '/') {
                p = [NSString stringWithFormat:@"%@/%@", [p substringToIndex:r.location], [p substringFromIndex:r.location]];
                break;
            }
        }
    }
    if ([p hasPrefix:@"90_bg/bg_event_"]) {
        NSString *rest = [p substringFromIndex:6];
        NSRange sl = [rest rangeOfString:@"/"];
        if (sl.location != NSNotFound && sl.location > 0) {
            NSString *pack = [rest substringToIndex:sl.location];
            p = [NSString stringWithFormat:@"ui/%@/%@", pack, p];
        }
    } else if ([p hasPrefix:@"01_start/title_event_"]) {
        NSString *rest = [p substringFromIndex:9];
        NSRange sl = [rest rangeOfString:@"/"];
        if (sl.location != NSNotFound && sl.location > 0) {
            NSString *pack = [rest substringToIndex:sl.location];
            p = [NSString stringWithFormat:@"ui/%@/%@", pack, p];
        }
    }
    if ([p hasPrefix:@"quest_event_talk/"] && [p containsString:@"_zh."]) {
        p = [p stringByReplacingOccurrencesOfString:@"_zh." withString:@"."];
    }
    if ([p isEqualToString:@"ss_character_motion/resource_skill_effect_data_zh.brit"]) {
        p = @"ss_character_motion/resource_skill_effect_data.brit";
    } else if ([p isEqualToString:@"ss_character_motion/resource_skill_motion_data_zh.brit"]) {
        p = @"ss_character_motion/resource_skill_motion_data.brit";
    } else if ([p isEqualToString:@"brit/resource_comic_frame.brit"] || [p isEqualToString:@"brit/resource_comic_frame_zh.brit"]) {
        p = @"quest_event_talk/resource_comic_frame.brit";
    }
    return p.length > 0 ? p : nil;
}

static uint16_t Rd16(const uint8_t *p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint32_t Rd32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }

static int ExtractZipDataToDir(NSData *zipData, NSString *destDir) {
    if (!zipData || zipData.length < 22 || !destDir) return 0;
    const uint8_t *buf = (const uint8_t *)zipData.bytes;
    size_t len = zipData.length;
    size_t minOff = (len > 65557) ? (len - 65557) : 0;
    ssize_t eocd = -1;
    for (ssize_t i = (ssize_t)len - 22; i >= (ssize_t)minOff; i--) {
        if (buf[i] == 0x50 && buf[i+1] == 0x4b && buf[i+2] == 0x05 && buf[i+3] == 0x06) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) return 0;
    uint16_t entries = Rd16(buf + eocd + 10);
    uint32_t cdOff = Rd32(buf + eocd + 16);
    if (cdOff >= len) return 0;

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
    size_t pos = cdOff;
    int extracted = 0;
    for (uint16_t idx = 0; idx < entries && pos + 46 <= len; idx++) {
        if (Rd32(buf + pos) != 0x02014b50) break;
        uint16_t method = Rd16(buf + pos + 10);
        uint32_t compSize = Rd32(buf + pos + 20);
        uint32_t uncompSize = Rd32(buf + pos + 24);
        uint16_t nameLen = Rd16(buf + pos + 28);
        uint16_t extraLen = Rd16(buf + pos + 30);
        uint16_t commLen = Rd16(buf + pos + 32);
        uint32_t lfhOff = Rd32(buf + pos + 42);
        if (pos + 46 + nameLen > len) break;
        NSString *name = [[NSString alloc] initWithBytes:buf + pos + 46 length:nameLen encoding:NSUTF8StringEncoding];
        pos += 46 + nameLen + extraLen + commLen;
        if (!name || name.length == 0 || [name hasSuffix:@"/"] || [name containsString:@".."]) continue;
        if (lfhOff + 30 > len || Rd32(buf + lfhOff) != 0x04034b50) continue;
        uint16_t lNameLen = Rd16(buf + lfhOff + 26);
        uint16_t lExtraLen = Rd16(buf + lfhOff + 28);
        size_t dataOff = (size_t)lfhOff + 30 + lNameLen + lExtraLen;
        if (dataOff + compSize > len) continue;

        NSData *outData = nil;
        if (method == 0) {
            outData = [NSData dataWithBytes:buf + dataOff length:compSize];
        } else if (method == 8) {
            if (uncompSize == 0) {
                outData = [NSData data];
            } else {
                NSMutableData *out = [NSMutableData dataWithLength:uncompSize];
                z_stream zs;
                memset(&zs, 0, sizeof(zs));
                zs.next_in = (Bytef *)(buf + dataOff);
                zs.avail_in = compSize;
                zs.next_out = (Bytef *)out.mutableBytes;
                zs.avail_out = uncompSize;
                if (inflateInit2(&zs, -MAX_WBITS) == Z_OK) {
                    int rc = inflate(&zs, Z_FINISH);
                    inflateEnd(&zs);
                    if (rc == Z_STREAM_END || rc == Z_OK) {
                        out.length = zs.total_out;
                        outData = out;
                    }
                }
            }
        }
        if (outData) {
            NSString *outPath = [destDir stringByAppendingPathComponent:name];
            [fm createDirectoryAtPath:[outPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
            if ([outData writeToFile:outPath atomically:YES]) extracted++;
        }
    }
    return extracted;
}

static NSString *BundleFallbackForRel(NSString *rel) {
    static NSString *sResPath = nil;
    static NSString *sFirstDl = nil;
    static NSString *sIosLocal = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sResPath = NSBundle.mainBundle.resourcePath;
        if (sResPath) {
            sFirstDl = [sResPath stringByAppendingPathComponent:@"first_dl"];
            sIosLocal = [sResPath stringByAppendingPathComponent:@"ios_local"];
        }
    });
    if (!sResPath || !rel) return nil;
    NSArray<NSString *> *candidates = [rel containsString:@"/Effect/"]
        ? @[rel, [rel stringByReplacingOccurrencesOfString:@"/Effect/" withString:@"/effect/"]]
        : @[rel];
    for (NSString *cand in candidates) {
        NSString *p0 = [sResPath stringByAppendingPathComponent:cand];
        if (FastFileExists(p0)) return p0;
        NSString *p1 = [sFirstDl stringByAppendingPathComponent:cand];
        if (FastFileExists(p1)) return p1;
        NSString *p2 = [sIosLocal stringByAppendingPathComponent:cand];
        if (FastFileExists(p2)) return p2;
    }
    if ([rel hasPrefix:@"ss_character_motion/"] && [rel hasSuffix:@".ssbp"] && ![rel containsString:@"_first_dl.ssbp"]) {
        NSString *fdRel = [[rel stringByDeletingPathExtension] stringByAppendingString:@"_first_dl.ssbp"];
        NSString *p3 = [sFirstDl stringByAppendingPathComponent:fdRel];
        if (FastFileExists(p3)) return p3;
    }
    return nil;
}

static NSString *ParentZipRelForPath(NSString *rel) {
    if (!rel || !gCdnAssetPaths) return nil;
    NSArray<NSString *> *parts = [rel pathComponents];
    for (NSInteger n = (NSInteger)parts.count - 1; n >= 1; n--) {
        NSString *prefix = [[parts subarrayWithRange:NSMakeRange(0, n)] componentsJoinedByString:@"/"];
        NSString *z = [prefix stringByAppendingString:@".zip"];
        if ([gCdnAssetPaths containsObject:z]) return z;
    }
    return nil;
}

static BOOL IsHarmlessProbeRel(NSString *rel) {
    if ([rel hasPrefix:@"quest_event_talk/"] || [rel hasPrefix:@"bt_quest_koma_talk_"] ||
        [rel containsString:@"_zh."] ||
        [rel hasPrefix:@"99_parts/"] || [rel hasPrefix:@"asset/images/"] ||
        [rel hasPrefix:@"font/"] || [rel hasPrefix:@"SpriteStudio/"] ||
        [rel isEqualToString:@"bt_chara/book/"] || [rel containsString:@"/dummy/"] ||
        [rel hasPrefix:@"brit/"] ||
        [rel isEqualToString:@"ss_character_motion/common.zip"] ||
        [rel isEqualToString:@"ss_character_motion/effect"] ||
        [rel isEqualToString:@"ss_character_motion/effect.zip"]) {
        return YES;
    }
    if ([rel hasPrefix:@"ss_character_motion/CM_"] && [rel hasSuffix:@".zip"]) {
        NSString *base = [[rel lastPathComponent] stringByDeletingPathExtension];
        NSString *fdRel = [NSString stringWithFormat:@"ss_character_motion/%@/%@_first_dl.ssbp", base, base];
        if (BundleFallbackForRel(fdRel) != nil) return YES;
    }
    return NO;
}

static NSData *FetchUrlSync(NSString *urlStr, NSInteger *outStatus) {
    NSURL *url = [NSURL URLWithString:[urlStr stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]]];
    if (!url) {
        if (outStatus) *outStatus = 0;
        return nil;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *dlData = nil;
    __block NSInteger statusCode = 0;
    NSURLSessionDataTask *task = [gAssetSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)resp).statusCode;
        }
        if (!err && statusCode == 200 && data.length > 0) {
            dlData = data;
        }
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC));
    if (outStatus) *outStatus = statusCode;
    return dlData;
}

static NSString *EnsureCdnAsset(NSString *rawPath) {
    if (!gCdnCacheDir || !gCdnAssetPaths) return nil;
    NSString *rel = NormalizeAssetRelPath(rawPath);
    if (!rel) return nil;
    if ([rel hasPrefix:@"ui/banner_quest2_"] && ![gCdnAssetPaths containsObject:rel]) {
        NSString *bannerAlt = [@"banner/" stringByAppendingString:[rel lastPathComponent]];
        if ([gCdnAssetPaths containsObject:bannerAlt]) {
            rel = bannerAlt;
        }
    }
    if (!gStartupScanDone && [rel hasPrefix:@"quest_event_talk/"]) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *localPath = [gCdnCacheDir stringByAppendingPathComponent:rel];
    if ([fm fileExistsAtPath:localPath]) {
        if ([rel hasSuffix:@".zip"]) {
            NSString *destDir = [localPath stringByDeletingPathExtension];
            BOOL isDir = NO;
            if (!([fm fileExistsAtPath:destDir isDirectory:&isDir] && isDir)) {
                NSData *zData = [NSData dataWithContentsOfFile:localPath];
                if (zData.length > 0) {
                    int n = ExtractZipDataToDir(zData, destDir);
                    JLog(@"CDN_UNZIP %@ (%d files)", rel, n);
                }
            }
        }
        return localPath;
    }

    NSString *bFallback = BundleFallbackForRel(rel);
    if (bFallback) return bFallback;

    BOOL inManifest = [gCdnAssetPaths containsObject:rel];
    if (!inManifest) {
        NSString *parentZip = ParentZipRelForPath(rel);
        if (parentZip) {
            NSString *zipLocal = EnsureCdnAsset(parentZip);
            if ([fm fileExistsAtPath:localPath]) return localPath;
            if (zipLocal && [fm fileExistsAtPath:zipLocal]) {
                @synchronized (gAssetLock) {
                    if (![fm fileExistsAtPath:localPath] && ![gFailedAssetPaths containsObject:rel]) {
                        NSData *zData = [NSData dataWithContentsOfFile:zipLocal];
                        if (zData.length > 0) {
                            int n = ExtractZipDataToDir(zData, [zipLocal stringByDeletingPathExtension]);
                            JLog(@"CDN_REUNZIP %@ (%d files)", parentZip, n);
                        }
                    }
                }
                if ([fm fileExistsAtPath:localPath]) return localPath;
            }
        }
        if (IsHarmlessProbeRel(rel)) return nil;
    }

    @synchronized (gAssetLock) {
        if ([fm fileExistsAtPath:localPath]) return localPath;
        if ([gFailedAssetPaths containsObject:rel]) return nil;
    }

    NSInteger statusCode = 0;
    NSData *dlData = nil;
    if (inManifest) {
        dlData = FetchUrlSync([@"https://jumputien.com/cdn/assets/40361/" stringByAppendingString:rel], &statusCode);
    }
    if (dlData.length == 0 && (inManifest || [rel hasPrefix:@"banner/"])) {
        dlData = FetchUrlSync([@"https://play.jumputien.com/resources/jp/40361/unpacked/0/" stringByAppendingString:rel], &statusCode);
    }

    if (dlData.length > 0) {
        [fm createDirectoryAtPath:[localPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        if ([dlData writeToFile:localPath atomically:YES]) {
            static int sDlLog = 0;
            if (++sDlLog <= 40) JLog(@"CDN_DL %@ (%lu bytes)", rel, (unsigned long)dlData.length);
            if ([rel hasSuffix:@".zip"]) {
                NSString *destDir = [localPath stringByDeletingPathExtension];
                int n = ExtractZipDataToDir(dlData, destDir);
                JLog(@"CDN_UNZIP %@ (%d files)", rel, n);
            }
            return localPath;
        }
    } else {
        JLog(@"CDN_FAIL %@ (status=%ld)", rel, (long)statusCode);
    }
    @synchronized (gAssetLock) {
        [gFailedAssetPaths addObject:rel];
    }
    return nil;
}

typedef std::string (*fullPath_fn)(void *, const std::string &);
typedef bool (*isFileExist_fn)(void *, const std::string &);
static void AttachMasterDbIfReady(BOOL forceCheck = NO);
static fullPath_fn orig_fullPathForFilename = NULL;
static isFileExist_fn orig_isFileExist = NULL;

static std::atomic<uint64_t> gFpCalls{0}, gExCalls{0}, gFpNs{0}, gExNs{0};

static std::string hook_fullPathForFilename(void *self, const std::string &filename) {
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    gFpCalls.fetch_add(1, std::memory_order_relaxed);
    struct ScopedFp { uint64_t s; ~ScopedFp() { gFpNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - s, std::memory_order_relaxed); } } _fp{t0};
    AttachMasterDbIfReady();
    if (filename.empty()) return orig_fullPathForFilename(self, filename);
    {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        auto it = gFullPathResolvedCache.find(filename);
        if (it != gFullPathResolvedCache.end()) return it->second;
        if (gFullPathMissCache.find(filename) != gFullPathMissCache.end()) return "";
    }
    std::string res = orig_fullPathForFilename(self, filename);
    if (!res.empty()) {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gFullPathResolvedCache.size() < 20000) gFullPathResolvedCache[filename] = res;
        return res;
    }
    NSString *ns = [NSString stringWithUTF8String:filename.c_str()];
    NSString *cached = EnsureCdnAsset(ns);
    if (cached) {
        std::string out(cached.UTF8String);
        if (filename.back() == '/' && !out.empty() && out.back() != '/') {
            out.push_back('/');
        }
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gFullPathResolvedCache.size() < 20000) gFullPathResolvedCache[filename] = out;
        return out;
    }
    if (gStartupScanDone || (filename.find("quest_event_talk/") == std::string::npos)) {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gFullPathMissCache.size() < 10000) gFullPathMissCache.insert(filename);
    }
    return res;
}

static bool hook_isFileExist(void *self, const std::string &filename) {
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    gExCalls.fetch_add(1, std::memory_order_relaxed);
    struct ScopedEx { uint64_t s; ~ScopedEx() { gExNs.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - s, std::memory_order_relaxed); } } _ex{t0};
    if (filename.empty()) return false;
    {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gExistTrueCache.find(filename) != gExistTrueCache.end()) return true;
        if (gExistFalseCache.find(filename) != gExistFalseCache.end()) return false;
    }
    bool origEx = orig_isFileExist(self, filename);
    if (origEx) {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gExistTrueCache.size() < 20000) gExistTrueCache.insert(filename);
        return true;
    }
    if (!gCdnAssetPaths) return false;
    NSString *ns = [NSString stringWithUTF8String:filename.c_str()];
    NSString *rel = NormalizeAssetRelPath(ns);
    if (!rel) return false;
    auto retTrue = [&]() -> bool {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gExistTrueCache.size() < 20000) gExistTrueCache.insert(filename);
        return true;
    };
    if (!gStartupScanDone && [rel hasPrefix:@"quest_event_talk/"]) return false;
    if (gCdnCacheDir && FastFileExists([gCdnCacheDir stringByAppendingPathComponent:rel])) return retTrue();
    if ([rel hasPrefix:@"quest_event_talk/bt_quest_koma_talk_"]) return retTrue();
    if (BundleFallbackForRel(rel) != nil) return retTrue();
    @synchronized (gAssetLock) {
        if (gFailedAssetPaths && [gFailedAssetPaths containsObject:rel]) return false;
    }
    if ([gCdnAssetPaths containsObject:rel]) return retTrue();
    if ([rel hasPrefix:@"ss_character_motion/common/"]) return retTrue();
    if (ParentZipRelForPath(rel) != nil) return retTrue();
    {
        std::lock_guard<std::mutex> lk(gPathCacheMutex);
        if (gExistFalseCache.size() < 10000) gExistFalseCache.insert(filename);
    }
    return false;
}

typedef bool (*qb_init_fn)(void *);
typedef void (*qb_onenter_fn)(void *);
static qb_init_fn orig_qb_init = NULL;
static qb_onenter_fn orig_qb_onenter = NULL;

static bool hook_qb_init(void *self) {
    JLog(@"BEGINNER_VIEW init enter self=%p", self);
    bool r = orig_qb_init(self);
    JLog(@"BEGINNER_VIEW init exit=%d", (int)r);
    return r;
}

static void hook_qb_onenter(void *self) {
    JLog(@"BEGINNER_VIEW onEnter enter self=%p mode=%d", self, *(int *)((char *)self + 0x340));
    orig_qb_onenter(self);
    JLog(@"BEGINNER_VIEW onEnter exit");
}

static void InstallDiagHooks(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t *vt = (uintptr_t *)((uintptr_t)0x102499e38 + (uintptr_t)slide);
    orig_qb_onenter = (qb_onenter_fn)vt[0x320 / 8];
    orig_qb_init = (qb_init_fn)vt[0x4f8 / 8];
    vt[0x320 / 8] = (uintptr_t)&hook_qb_onenter;
    vt[0x4f8 / 8] = (uintptr_t)&hook_qb_init;
    JLog(@"BeginnerView vtable hooks installed (+0x320/+0x4f8)");
}

static void InstallFileUtilsHooks(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t *vt = (uintptr_t *)((uintptr_t)0x102381fd8 + (uintptr_t)slide);
    orig_fullPathForFilename = (fullPath_fn)vt[0x50 / 8];
    orig_isFileExist = (isFileExist_fn)vt[0x130 / 8];
    vt[0x50 / 8] = (uintptr_t)&hook_fullPathForFilename;
    vt[0x130 / 8] = (uintptr_t)&hook_isFileExist;
    JLog(@"FileUtilsApple vtable hooks installed (+0x50/+0x130)");
}

typedef void (*ssplayer_setdata_fn)(void *, const std::string &);
typedef void (*ssplayer_play_fn)(void *, const std::string &, int, int);
typedef std::vector<uintptr_t> (*ssplayer_vt688_fn)(void *, const std::string &);
typedef void **(*ssanime_find_fn)(void *, void **, const std::string &);
typedef void (*ssres_adddata2_fn)(std::string *, void *, const std::string &, const std::string &, const std::string &);
static ssplayer_setdata_fn orig_ssplayer_setData = NULL;
static ssplayer_play_fn orig_ssplayer_play = NULL;
static ssplayer_vt688_fn orig_ssplayer_vt688 = NULL;
static void RecoverMissingPack(void *self, const std::string &packName);

static void hook_ssplayer_setData(void *self, const std::string &packName) {
    if (!self) return;
    orig_ssplayer_setData(self, packName);
    if (*(uintptr_t *)((char *)self + 0x4e8) == 0 && !packName.empty()) {
        RecoverMissingPack(self, packName);
    }
}

static void ScheduleSsPlayerEndCallback(void *self, int64_t delayMs = 0) {
    if (!self) return;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    typedef void (*ref_fn)(void *);
    ref_fn cc_retain = (ref_fn)((uintptr_t)0x100521124 + (uintptr_t)slide);
    ref_fn cc_release = (ref_fn)((uintptr_t)0x100521134 + (uintptr_t)slide);
    cc_retain(self);
    dispatch_block_t blk = ^{
        uintptr_t dataPtr = *(uintptr_t *)((char *)self + 0x4e8);
        uint8_t isPlaying = *(uint8_t *)((char *)self + 0x55c);
        void *f = *(void **)((char *)self + 0x1850);
        if (dataPtr == 0 || (delayMs > 0 && isPlaying != 0)) {
            *(uint8_t *)((char *)self + 0x55c) = 0;
            if (f) {
                if (delayMs > 0) JLog(@"SSPLAYER_SAFETY_ENDCB self=%p", self);
                void *arg = self;
                void **vt = *(void ***)f;
                if (vt && vt[0x30 / 8]) {
                    ((void (*)(void *, void **))vt[0x30 / 8])(f, &arg);
                }
            } else if (dataPtr == 0) {
                JLog(@"SSPLAYER_ENDCB_NULL self=%p", self);
            }
        }
        cc_release(self);
    };
    if (delayMs > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), dispatch_get_main_queue(), blk);
    } else {
        dispatch_async(dispatch_get_main_queue(), blk);
    }
}

static void *CloneFallbackAnimeRef(void *hitRef, const std::string &fullAnime) {
    if (!hitRef) return nullptr;
    static NSMutableDictionary<NSString *, NSValue *> *sRefCache = nil;
    if (!sRefCache) sRefCache = [[NSMutableDictionary alloc] init];
    NSString *cacheKey = [NSString stringWithFormat:@"%p:%s", hitRef, fullAnime.c_str()];
    NSValue *existing = sRefCache[cacheKey];
    if (existing) return existing.pointerValue;
    char *cloned = (char *)calloc(1, 0x80);
    if (!cloned) return nullptr;
    size_t slash = fullAnime.find('/');
    std::string packPart = (slash != std::string::npos) ? fullAnime.substr(0, slash) : fullAnime;
    std::string animePart = (slash != std::string::npos) ? fullAnime.substr(slash + 1) : fullAnime;
    typedef void (*str_assign_fn)(void *, const std::string *);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    str_assign_fn strAssign = (str_assign_fn)((uintptr_t)0x101e62c28 + (uintptr_t)slide);
    strAssign(cloned + 0x00, &packPart);
    strAssign(cloned + 0x18, &animePart);
    *(void **)(cloned + 0x30) = *(void **)((char *)hitRef + 0x30);
    *(void **)(cloned + 0x38) = *(void **)((char *)hitRef + 0x38);
    sRefCache[cacheKey] = [NSValue valueWithPointer:cloned];
    return cloned;
}

static void hook_ssplayer_play(void *self, const std::string &anime, int loop, int startFrame) {
    if (!self) return;
    if (anime.find("play_d_all") != std::string::npos) {
        JLog(@"PLAY_D_ALL self=%p loop=%d data=%p cb50=%p cb70=%p cbF0=%p",
             self, loop, *(void **)((char *)self + 0x4e8),
             *(void **)((char *)self + 0x1850),
             *(void **)((char *)self + 0x1870),
             *(void **)((char *)self + 0x17f0));
    }
    typedef void (*str_assign_fn)(void *, const std::string *);
    uintptr_t dataPtr = *(uintptr_t *)((char *)self + 0x4e8);
    if (dataPtr == 0) {
        JLog(@"SSPLAYER_NULL_DATA_SKIP anime=%s", anime.c_str());
        intptr_t slide = _dyld_get_image_vmaddr_slide(0);
        ((str_assign_fn)((uintptr_t)0x101e62c28 + (uintptr_t)slide))((char *)self + 0x508, &anime);
        ScheduleSsPlayerEndCallback(self);
        return;
    }
    void *mapPtr = *(void **)((char *)dataPtr + 0x28);
    if (mapPtr) {
        intptr_t slide = _dyld_get_image_vmaddr_slide(0);
        ssanime_find_fn findAnime = (ssanime_find_fn)((uintptr_t)0x100998030 + (uintptr_t)slide);
        void *outNode = nullptr;
        void **res = findAnime(mapPtr, &outNode, anime);
        if (!res || !*res) {
            size_t mapSize = *(size_t *)((char *)mapPtr + 0x10);
            void *firstNode = mapSize > 0 ? *(void **)mapPtr : nullptr;
            if (firstNode) {
                const std::string *firstKey = (const std::string *)((char *)firstNode + 0x20);
                int safeLoop = (loop <= 0) ? 1 : loop;
                JLog(@"SSPLAYER_ANIME_FALLBACK self=%p missing=%s (loop=%d->%d start=%d cb50=%p cbF0=%p) -> %s",
                     self, anime.c_str(), loop, safeLoop, startFrame,
                     *(void **)((char *)self + 0x1850), *(void **)((char *)self + 0x17f0),
                     firstKey->c_str());
                orig_ssplayer_play(self, *firstKey, safeLoop, 0);
                void *clonedRef = CloneFallbackAnimeRef(*(void **)((char *)self + 0x520), anime);
                if (clonedRef) *(void **)((char *)self + 0x520) = clonedRef;
                ((str_assign_fn)((uintptr_t)0x101e62c28 + (uintptr_t)slide))((char *)self + 0x508, &anime);
                ScheduleSsPlayerEndCallback(self, 350);
            } else {
                JLog(@"SSPLAYER_ANIME_MISS_SKIP anime=%s", anime.c_str());
            }
            return;
        }
    }
    orig_ssplayer_play(self, anime, loop, startFrame);
}

static std::vector<uintptr_t> hook_ssplayer_vt688(void *self, const std::string &arg) {
    if (!self) return {};
    uintptr_t dataPtr = *(uintptr_t *)((char *)self + 0x4e8);
    if (dataPtr == 0) {
        JLog(@"SSPLAYER_NULL_DATA_VT688_SKIP arg=%s", arg.c_str());
        return {};
    }
    void *mapPtr = *(void **)((char *)dataPtr + 0x28);
    if (mapPtr) {
        intptr_t slide = _dyld_get_image_vmaddr_slide(0);
        ssanime_find_fn findAnime = (ssanime_find_fn)((uintptr_t)0x100998030 + (uintptr_t)slide);
        void *outNode = nullptr;
        void **res = findAnime(mapPtr, &outNode, arg);
        if (!res || !*res) {
            JLog(@"SSPLAYER_VT688_ANIME_MISS_SKIP arg=%s", arg.c_str());
            return {};
        }
    }
    return orig_ssplayer_vt688(self, arg);
}

typedef bool (*questlock_init_fn)(void *);
static questlock_init_fn orig_questlock_init = NULL;
typedef void *(*get_quest_mgr_fn)(void);

static bool hook_questlock_init(void *self) {
    bool ok = orig_questlock_init(self);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    get_quest_mgr_fn getMgr = (get_quest_mgr_fn)((uintptr_t)0x1006a1ec8 + (uintptr_t)slide);
    void *mgr = getMgr ? getMgr() : NULL;
    void *qk = mgr ? *(void **)((char *)mgr + 0x18) : NULL;
    int viewMode = self ? *(int *)((char *)self + 0x344) : -1;
    int qkMode = qk ? *(int *)((char *)qk + 0xe0) : -1;
    size_t v28 = qk ? ((*(uintptr_t *)((char *)qk + 0x30) - *(uintptr_t *)((char *)qk + 0x28)) / 8) : 0;
    size_t v58 = qk ? ((*(uintptr_t *)((char *)qk + 0x60) - *(uintptr_t *)((char *)qk + 0x58)) / 8) : 0;
    JLog(@"GROWTH_DIAG ok=%d viewMode=%d qkMode=%d v28=%zu v58=%zu", (int)ok, viewMode, qkMode, v28, v58);
    return ok;
}

static ssplayer_setdata_fn orig_cm_setData = NULL;
static ssplayer_play_fn orig_cm_playSplit = NULL;
static ssplayer_play_fn orig_cm_play = NULL;
static ssplayer_vt688_fn orig_cm_vt688 = NULL;

static void RecoverMissingPack(void *self, const std::string &packName) {
    void *resMgr = *(void **)((char *)self + 0x4e0);
    NSString *nsPack = [NSString stringWithUTF8String:packName.c_str()];
    JLog(@"SSPLAYER_SETDATA_MISS pack=%@", nsPack ?: @"?");
    if (resMgr && nsPack.length > 0 && ![nsPack isEqualToString:@"/"]) {
        NSMutableArray<NSString *> *probes = [NSMutableArray arrayWithObjects:
            [NSString stringWithFormat:@"ss_character_motion/common/skilleffect/%@/%@.ssbp", nsPack, nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/legend_effect/project/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/legend_effect/buff/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/legend_effect/debuff/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/legend_effect/heal/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/buff/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/debuff/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/fever_up/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/fever_down/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/misdirection/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skillmotion/resurrection/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/skilleffect/looks/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/gimmick_effect/%@/%@.ssbp", nsPack, nsPack],
            [NSString stringWithFormat:@"ss_character_motion/common/gimmick_effect/%@.ssbp", nsPack],
            [NSString stringWithFormat:@"sprite_studio/chara_effect/effect/%@.ssbp", nsPack],
            nil];
        if ([nsPack hasPrefix:@"bomb"]) {
            [probes insertObject:[NSString stringWithFormat:@"ss_character_motion/common/skilleffect/bomb/%@.ssbp", nsPack] atIndex:0];
        } else if ([nsPack hasPrefix:@"bind"]) {
            [probes insertObject:[NSString stringWithFormat:@"ss_character_motion/common/skilleffect/bind/%@.ssbp", nsPack] atIndex:0];
        } else if ([nsPack hasPrefix:@"gion_"]) {
            [probes insertObject:[NSString stringWithFormat:@"ss_character_motion/common/gion/%@/%@.ssbp", nsPack, nsPack] atIndex:0];
        } else if ([nsPack isEqualToString:@"drop_block_skillPanel"]) {
            [probes insertObject:@"ss_character_motion/common/skilleffect/drop_block_panel/drop_block_skillPanel.ssbp" atIndex:0];
        } else {
            [probes addObject:[NSString stringWithFormat:@"ss_character_motion/common/skilleffect/debuff/%@/%@.ssbp", nsPack, nsPack]];
        }
        intptr_t slide = _dyld_get_image_vmaddr_slide(0);
        ssres_adddata2_fn addData = (ssres_adddata2_fn)((uintptr_t)0x10099a8e0 + (uintptr_t)slide);
        // Pass 1: check bundled assets across ALL probes first (zero network calls / no wasted CDN_FAIL probes)
        for (NSString *rel in probes) {
            NSString *cached = BundleFallbackForRel(rel);
            if (cached) {
                std::string outKey;
                std::string sRel(rel.UTF8String);
                std::string emptyDir;
                addData(&outKey, resMgr, packName, sRel, emptyDir);
                orig_ssplayer_setData(self, packName);
                if (*(uintptr_t *)((char *)self + 0x4e8) != 0) {
                    JLog(@"SSPLAYER_SETDATA_RECOVERED pack=%@ via %@", nsPack, rel);
                    break;
                }
            }
        }
        // Pass 2: only hit CDN cache/network if no bundled copy satisfied the pack
        if (*(uintptr_t *)((char *)self + 0x4e8) == 0) {
            for (NSString *rel in probes) {
                NSString *cached = EnsureCdnAsset(rel);
                if (cached) {
                    std::string outKey;
                    std::string sRel(rel.UTF8String);
                    std::string emptyDir;
                    addData(&outKey, resMgr, packName, sRel, emptyDir);
                    orig_ssplayer_setData(self, packName);
                    if (*(uintptr_t *)((char *)self + 0x4e8) != 0) {
                        JLog(@"SSPLAYER_SETDATA_RECOVERED pack=%@ via %@", nsPack, rel);
                        break;
                    }
                }
            }
        }
        if (*(uintptr_t *)((char *)self + 0x4e8) == 0) {
            NSString *fallbackRel = @"sprite_studio/chara_effect/effect/blow_red_normal.ssbp";
            NSString *cached = EnsureCdnAsset(fallbackRel) ?: BundleFallbackForRel(fallbackRel);
            if (cached) {
                std::string outKey;
                std::string sRel(fallbackRel.UTF8String);
                std::string emptyDir;
                addData(&outKey, resMgr, packName, sRel, emptyDir);
                orig_ssplayer_setData(self, packName);
                if (*(uintptr_t *)((char *)self + 0x4e8) != 0) {
                    JLog(@"SSPLAYER_SETDATA_FALLBACK pack=%@ via %@", nsPack, fallbackRel);
                }
            }
        }
    }
}

static void hook_cm_setData(void *self, const std::string &packName) {
    if (!self) return;
    orig_cm_setData(self, packName);
    if (*(uintptr_t *)((char *)self + 0x4e8) == 0 && !packName.empty()) {
        RecoverMissingPack(self, packName);
    }
}

static void hook_cm_play(void *self, const std::string &anime, int loop, int startFrame) {
    if (!self) return;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t dataPtr = *(uintptr_t *)((char *)self + 0x4e8);
    if (dataPtr == 0) {
        JLog(@"CMPLAYER_NULL_DATA_SKIP anime=%s", anime.c_str());
        typedef void (*str_assign_fn)(void *, const std::string *);
        ((str_assign_fn)((uintptr_t)0x101e62c28 + (uintptr_t)slide))((char *)self + 0x508, &anime);
        ScheduleSsPlayerEndCallback(self);
        return;
    }
    typedef void (*cm_resolve_fn)(std::string *, void *, const std::string *);
    std::string resolved;
    ((cm_resolve_fn)((uintptr_t)0x1009ce578 + (uintptr_t)slide))(&resolved, self, &anime);
    void *mapPtr = *(void **)((char *)dataPtr + 0x28);
    if (mapPtr) {
        ssanime_find_fn findAnime = (ssanime_find_fn)((uintptr_t)0x100998030 + (uintptr_t)slide);
        void *outNode = nullptr;
        void **res = findAnime(mapPtr, &outNode, resolved);
        if (!res || !*res) {
            size_t mapSize = *(size_t *)((char *)mapPtr + 0x10);
            void *firstNode = mapSize > 0 ? *(void **)mapPtr : nullptr;
            if (firstNode) {
                const std::string *firstKey = (const std::string *)((char *)firstNode + 0x20);
                int safeLoop = (loop <= 0) ? 1 : loop;
                JLog(@"CMPLAYER_ANIME_FALLBACK self=%p missing=%s (loop=%d->%d cb50=%p cbF0=%p) -> %s",
                     self, resolved.c_str(), loop, safeLoop,
                     *(void **)((char *)self + 0x1850), *(void **)((char *)self + 0x17f0),
                     firstKey->c_str());
                orig_ssplayer_play(self, *firstKey, safeLoop, 0);
                void *clonedRef = CloneFallbackAnimeRef(*(void **)((char *)self + 0x520), resolved);
                if (clonedRef) *(void **)((char *)self + 0x520) = clonedRef;
                typedef void (*str_assign_fn)(void *, const std::string *);
                ((str_assign_fn)((uintptr_t)0x101e62c28 + (uintptr_t)slide))((char *)self + 0x508, &resolved);
                ScheduleSsPlayerEndCallback(self, 350);
            } else {
                JLog(@"CMPLAYER_ANIME_MISS_SKIP anime=%s", resolved.c_str());
                ScheduleSsPlayerEndCallback(self);
            }
            return;
        }
    }
    orig_cm_play(self, anime, loop, startFrame);
}

static void hook_cm_playSplit(void *self, const std::string &packAnime, int loop, int startFrame) {
    if (!self) return;
    uintptr_t dataPtr = *(uintptr_t *)((char *)self + 0x4e8);
    if (dataPtr == 0) {
        JLog(@"CMPLAYER_SPLIT_NULL_SKIP arg=%s", packAnime.c_str());
        ScheduleSsPlayerEndCallback(self);
        return;
    }
    orig_cm_playSplit(self, packAnime, loop, startFrame);
}

static std::vector<uintptr_t> hook_cm_vt688(void *self, const std::string &arg) {
    if (!self) return {};
    if (*(uintptr_t *)((char *)self + 0x4e8) == 0) {
        JLog(@"CMPLAYER_NULL_DATA_VT688_SKIP arg=%s", arg.c_str());
        return {};
    }
    return orig_cm_vt688(self, arg);
}

static void InstallSSPlayerHooks(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    const uintptr_t setSlots[3] = {0x1023cb8e8, 0x1023f8358, 0x1024586f0};
    const uintptr_t playSlots[3] = {0x1023cb8f8, 0x1023f8368, 0x102458700};
    const uintptr_t vt688Slots[3] = {0x1023cb918, 0x1023f8388, 0x102458720};
    orig_ssplayer_setData = (ssplayer_setdata_fn)(*(uintptr_t *)(setSlots[2] + (uintptr_t)slide));
    orig_ssplayer_play = (ssplayer_play_fn)(*(uintptr_t *)(playSlots[2] + (uintptr_t)slide));
    orig_ssplayer_vt688 = (ssplayer_vt688_fn)(*(uintptr_t *)(vt688Slots[2] + (uintptr_t)slide));
    for (int i = 0; i < 3; i++) {
        *(uintptr_t *)(setSlots[i] + (uintptr_t)slide) = (uintptr_t)&hook_ssplayer_setData;
        *(uintptr_t *)(playSlots[i] + (uintptr_t)slide) = (uintptr_t)&hook_ssplayer_play;
        *(uintptr_t *)(vt688Slots[i] + (uintptr_t)slide) = (uintptr_t)&hook_ssplayer_vt688;
    }
    orig_cm_setData = (ssplayer_setdata_fn)(*(uintptr_t *)(0x102402090 + (uintptr_t)slide));
    orig_cm_playSplit = (ssplayer_play_fn)(*(uintptr_t *)(0x102402098 + (uintptr_t)slide));
    orig_cm_play = (ssplayer_play_fn)(*(uintptr_t *)(0x1024020a0 + (uintptr_t)slide));
    orig_cm_vt688 = (ssplayer_vt688_fn)(*(uintptr_t *)(0x1024020c0 + (uintptr_t)slide));
    *(uintptr_t *)(0x102402090 + (uintptr_t)slide) = (uintptr_t)&hook_cm_setData;
    *(uintptr_t *)(0x102402098 + (uintptr_t)slide) = (uintptr_t)&hook_cm_playSplit;
    *(uintptr_t *)(0x1024020a0 + (uintptr_t)slide) = (uintptr_t)&hook_cm_play;
    *(uintptr_t *)(0x1024020c0 + (uintptr_t)slide) = (uintptr_t)&hook_cm_vt688;
    uintptr_t qlInitSlot = 0x1025a3848 + 0x4f8 + (uintptr_t)slide;
    orig_questlock_init = (questlock_init_fn)(*(uintptr_t *)qlInitSlot);
    *(uintptr_t *)qlInitSlot = (uintptr_t)&hook_questlock_init;
    JLog(@"SSPlayer vtable hooks installed (4 vtables, setData/play/vt688 + CM_Player)");
}

static BOOL JumputiIsJapaneseMode(void) {
    static BOOL sChecked = NO;
    static BOOL sIsJa = NO;
    if (!sChecked) {
        sChecked = YES;
        NSString *lang = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"JumputiLang"];
        sIsJa = [lang isKindOfClass:[NSString class]] && [lang isEqualToString:@"ja"];
    }
    return sIsJa;
}
static void MaybeShowAutoAssetsPrompt(void);

// Blocking title-screen overlay shown ONLY while a new yds_mst.db is actively downloading.
static UIView *gMasterDbOverlay = nil;
static UIProgressView *gMasterDbProgress = nil;
static UILabel *gMasterDbBytesLabel = nil;
static UILabel *gMasterDbPctLabel = nil;

static UIWindow *FindActiveAppWindowForDbOverlay(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow && w != gLogWindow && !w.hidden) return w;
                }
                for (UIWindow *w in ws.windows) {
                    if (w != gLogWindow && !w.hidden) return w;
                }
            }
        }
    }
    UIWindow *kw = UIApplication.sharedApplication.keyWindow;
    if (kw && kw != gLogWindow) return kw;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w != gLogWindow && !w.hidden) return w;
    }
    return nil;
}

static void ShowMasterDbOverlay(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gMasterDbOverlay) {
            [gMasterDbOverlay.superview bringSubviewToFront:gMasterDbOverlay];
            return;
        }
        UIWindow *win = FindActiveAppWindowForDbOverlay();
        if (!win) return;
        BOOL isJP = JumputiIsJapaneseMode();
        UIView *bg = [[UIView alloc] initWithFrame:win.bounds];
        bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        bg.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
        bg.userInteractionEnabled = YES;
        bg.alpha = 0.0;

        CGFloat cardW = MIN(win.bounds.size.width - 44.0, 316.0);
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake((win.bounds.size.width - cardW) * 0.5, (win.bounds.size.height - 166.0) * 0.5, cardW, 166.0)];
        card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                                UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        card.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.15 alpha:0.96];
        card.layer.cornerRadius = 16.0;
        card.layer.borderWidth = 1.0;
        card.layer.borderColor = [UIColor colorWithRed:0.25 green:0.35 blue:0.55 alpha:0.85].CGColor;
        card.layer.shadowColor = UIColor.blackColor.CGColor;
        card.layer.shadowOpacity = 0.45;
        card.layer.shadowRadius = 14.0;
        card.layer.shadowOffset = CGSizeMake(0, 6);

        UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhite];
        spin.center = CGPointMake(30.0, 32.0);
        [spin startAnimating];
        [card addSubview:spin];

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(48.0, 18.0, cardW - 64.0, 26.0)];
        title.text = isJP ? @"データ更新中" : @"Game Data Update";
        title.textColor = UIColor.whiteColor;
        title.font = [UIFont boldSystemFontOfSize:17.5];
        [card addSubview:title];

        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(20.0, 50.0, cardW - 40.0, 38.0)];
        sub.text = isJP ? @"最新のキャラ・イベントデータを\nダウンロードしています。そのままお待ちください。"
                        : @"Downloading latest units & events.\nPlease keep the app open.";
        sub.textColor = [UIColor colorWithRed:0.78 green:0.84 blue:0.94 alpha:1.0];
        sub.font = [UIFont systemFontOfSize:12.5];
        sub.numberOfLines = 2;
        [card addSubview:sub];

        UIProgressView *pv = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        pv.frame = CGRectMake(20.0, 102.0, cardW - 40.0, 12.0);
        pv.progressTintColor = [UIColor colorWithRed:0.23 green:0.55 blue:0.98 alpha:1.0];
        pv.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        pv.layer.cornerRadius = 5.0;
        pv.clipsToBounds = YES;
        pv.transform = CGAffineTransformMakeScale(1.0, 2.2);
        pv.progress = 0.0f;
        [card addSubview:pv];

        UILabel *bytesLbl = [[UILabel alloc] initWithFrame:CGRectMake(20.0, 124.0, (cardW - 40.0) * 0.56, 20.0)];
        bytesLbl.text = isJP ? @"接続中..." : @"Connecting...";
        bytesLbl.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
        bytesLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
        [card addSubview:bytesLbl];

        UILabel *pctLbl = [[UILabel alloc] initWithFrame:CGRectMake(20.0 + (cardW - 40.0) * 0.56, 124.0, (cardW - 40.0) * 0.44, 20.0)];
        pctLbl.text = @"0%";
        pctLbl.textAlignment = NSTextAlignmentRight;
        pctLbl.textColor = [UIColor colorWithRed:0.42 green:0.74 blue:1.0 alpha:1.0];
        pctLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
        [card addSubview:pctLbl];

        [bg addSubview:card];
        [win addSubview:bg];
        gMasterDbOverlay = bg;
        gMasterDbProgress = pv;
        gMasterDbBytesLabel = bytesLbl;
        gMasterDbPctLabel = pctLbl;
        [UIView animateWithDuration:0.18 animations:^{ bg.alpha = 1.0; }];
    });
}

static void UpdateMasterDbOverlay(int64_t recvd, unsigned long long total, double elapsedSec) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gMasterDbOverlay) {
            ShowMasterDbOverlay();
            return;
        }
        [gMasterDbOverlay.superview bringSubviewToFront:gMasterDbOverlay];
        float frac = (total > 0) ? (float)((double)recvd / (double)total) : 0.0f;
        if (frac > 0.995f) frac = 0.995f;
        if (frac < 0.0f) frac = 0.0f;
        [gMasterDbProgress setProgress:frac animated:YES];
        int pct = (int)(frac * 100.0f);
        double recvdMb = (double)recvd / (1024.0 * 1024.0);
        double totalMb = (double)total / (1024.0 * 1024.0);
        gMasterDbBytesLabel.text = [NSString stringWithFormat:@"%.1f / %.1f MB", recvdMb, totalMb];
        if (elapsedSec > 0.5 && recvd > 0) {
            double mbps = recvdMb / elapsedSec;
            gMasterDbPctLabel.text = [NSString stringWithFormat:@"%d%% • %.1f MB/s", pct, mbps];
        } else {
            gMasterDbPctLabel.text = [NSString stringWithFormat:@"%d%%", pct];
        }
    });
}

static void HideMasterDbOverlay(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *v = gMasterDbOverlay;
        gMasterDbOverlay = nil;
        gMasterDbProgress = nil;
        gMasterDbBytesLabel = nil;
        gMasterDbPctLabel = nil;
        if (!v) return;
        [UIView animateWithDuration:0.20 animations:^{
            v.alpha = 0.0;
        } completion:^(BOOL finished) {
            [v removeFromSuperview];
        }];
    });
}

static void EnsureMasterDatabaseReady(void) {
    gMasterDbSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *docPaths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSArray *libPaths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *docs = docPaths.count > 0 ? docPaths[0] : nil;
        NSString *lib = libPaths.count > 0 ? libPaths[0] : nil;
        if (!docs || !lib) {
            dispatch_semaphore_signal(gMasterDbSem);
            return;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *libYdsDir = [lib stringByAppendingPathComponent:@"YDS"];
        NSString *localDbDir = [docs stringByAppendingPathComponent:@"local_db"];
        [fm createDirectoryAtPath:libYdsDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:localDbDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *mstPath = [libYdsDir stringByAppendingPathComponent:@"yds_mst.db"];
        NSString *docLocalPath = [localDbDir stringByAppendingPathComponent:@"yds_mst.db"];
        NSString *rootPath = [docs stringByAppendingPathComponent:@"yds_mst.db"];

        NSString *mstUrlStr = JumputiIsJapaneseMode()
            ? @"https://jumputien.com/cdn/master/ios/jp/yds_mst_jp.db"
            : @"https://jumputien.com/cdn/master/ios/yds_mst.db";
        NSURL *headURL = [NSURL URLWithString:mstUrlStr];
        NSURLSessionConfiguration *headCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        headCfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        headCfg.timeoutIntervalForRequest = 8.0;
        headCfg.timeoutIntervalForResource = 10.0;
        NSURLSession *headSess = [NSURLSession sessionWithConfiguration:headCfg];
        NSMutableURLRequest *headReq = [NSMutableURLRequest requestWithURL:headURL];
        headReq.HTTPMethod = @"HEAD";
        dispatch_semaphore_t headSem = dispatch_semaphore_create(0);
        __block long long remoteLen = -1;
        __block NSString *remoteEtag = nil;
        [[headSess dataTaskWithRequest:headReq completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
            if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
                NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
                if (hr.statusCode == 200) {
                    remoteLen = hr.expectedContentLength;
                    remoteEtag = hr.allHeaderFields[@"ETag"];
                }
            }
            dispatch_semaphore_signal(headSem);
        }] resume];
        dispatch_semaphore_wait(headSem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));

        NSDictionary *attrs = [fm attributesOfItemAtPath:mstPath error:nil];
        unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
        NSString *curLang = JumputiIsJapaneseMode() ? @"ja" : @"en";
        NSString *savedLang = [[NSUserDefaults standardUserDefaults] stringForKey:@"JumputiMasterDbLang"];
        NSString *etagKey = JumputiIsJapaneseMode() ? @"JumputiMasterDbETag_JP" : @"JumputiMasterDbETag";
        NSString *sizeKey = JumputiIsJapaneseMode() ? @"JumputiMasterDbRemoteSize_JP" : @"JumputiMasterDbRemoteSize";
        NSString *savedEtag = [[NSUserDefaults standardUserDefaults] stringForKey:etagKey];
        long long savedRemoteLen = [[NSUserDefaults standardUserDefaults] objectForKey:sizeKey]
            ? [[[NSUserDefaults standardUserDefaults] objectForKey:sizeKey] longLongValue] : -1;
        BOOL langMatches = [savedLang isEqualToString:curLang];
        BOOL localValid = (sz >= 100000000ULL) && langMatches;
        // NOTE: AttachMasterDbIfReady() applies in-place SQLite mutations (LOGBOOK_R1_GATE / SELECTOR_18005_SYNC)
        // that grow Library/YDS/yds_mst.db by ~28 KB. Compare against the saved remote ETag + original Content-Length
        // so the app stops re-downloading the entire 265 MB DB on every launch.
        BOOL etagMatches = (remoteEtag.length > 0 && [remoteEtag isEqualToString:savedEtag]);
        BOOL sizeMatches = (remoteLen > 0) && (
            (unsigned long long)remoteLen == sz ||
            (etagMatches && sz >= (unsigned long long)remoteLen && (savedRemoteLen <= 0 || savedRemoteLen == remoteLen))
        );
        BOOL headMatches = (remoteLen <= 0 && localValid) ||
                           (langMatches && sizeMatches && (!remoteEtag || etagMatches));

        if (localValid && headMatches) {
            if (remoteEtag && !savedEtag) {
                [[NSUserDefaults standardUserDefaults] setObject:remoteEtag forKey:etagKey];
            }
            if (remoteLen > 0 && savedRemoteLen != remoteLen) {
                [[NSUserDefaults standardUserDefaults] setObject:@(remoteLen) forKey:sizeKey];
            }
            if (![fm fileExistsAtPath:docLocalPath]) [fm linkItemAtPath:mstPath toPath:docLocalPath error:nil];
            if (![fm fileExistsAtPath:rootPath]) [fm linkItemAtPath:mstPath toPath:rootPath error:nil];
            JLog(@"MASTER_DB cached at %@ (%llu bytes, remote=%lld, etag=%@)", mstPath, sz, remoteLen, remoteEtag ?: savedEtag ?: @"?");
            dispatch_semaphore_signal(gMasterDbSem);
            return;
        }
        // Migrate if already downloaded to Documents/local_db/yds_mst.db
        NSDictionary *oldAttrs = [fm attributesOfItemAtPath:docLocalPath error:nil];
        unsigned long long oldSz = [oldAttrs[NSFileSize] unsignedLongLongValue];
        if (oldSz >= 100000000ULL && ((remoteLen > 0 && (unsigned long long)remoteLen == oldSz && (!remoteEtag || [remoteEtag isEqualToString:savedEtag])) || (remoteLen <= 0))) {
            [fm removeItemAtPath:mstPath error:nil];
            if ([fm linkItemAtPath:docLocalPath toPath:mstPath error:nil]) {
                JLog(@"MASTER_DB linked from %@ -> %@", docLocalPath, mstPath);
                dispatch_semaphore_signal(gMasterDbSem);
                return;
            }
        }

        NSString *cacheBust = nil;
        if (remoteEtag.length > 0) {
            NSCharacterSet *strip = [NSCharacterSet characterSetWithCharactersInString:@"\"W/ "];
            cacheBust = [[remoteEtag componentsSeparatedByCharactersInSet:strip] componentsJoinedByString:@""];
        }
        if (cacheBust.length == 0) {
            cacheBust = [NSString stringWithFormat:@"%lld", (long long)[[NSDate date] timeIntervalSince1970]];
        }
        NSString *dlBase = JumputiIsJapaneseMode()
            ? @"https://jumputien.com/cdn/master/ios/jp/yds_mst_jp.db?v=%@"
            : @"https://jumputien.com/cdn/master/ios/yds_mst.db?v=%@";
        NSURL *cdnURL = [NSURL URLWithString:[NSString stringWithFormat:dlBase, cacheBust]];
        JLog(@"MASTER_DB downloading from %@ (cur=%llu, remote=%lld, etag=%@)...", cdnURL.absoluteString, sz, remoteLen, remoteEtag ?: @"?");
        SetLogButtonTitle(@"DL 0%");
        ShowMasterDbOverlay();
        CFAbsoluteTime dlStartTime = CFAbsoluteTimeGetCurrent();
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.timeoutIntervalForRequest = 30.0;
        cfg.timeoutIntervalForResource = 300.0;
        NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];

        dispatch_semaphore_t dlSem = dispatch_semaphore_create(0);
        __block NSURL *downloadedTmp = nil;
        __block NSError *dlErr = nil;
        NSURLSessionDownloadTask *task = [sess downloadTaskWithURL:cdnURL completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            dlErr = error;
            if (location && !error) {
                NSString *tmpDest = [mstPath stringByAppendingString:@".part"];
                [fm removeItemAtPath:tmpDest error:nil];
                if ([fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:tmpDest] error:nil]) {
                    downloadedTmp = [NSURL fileURLWithPath:tmpDest];
                }
            }
            dispatch_semaphore_signal(dlSem);
        }];

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), 250 * NSEC_PER_MSEC, 80 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            int64_t recvd = task.countOfBytesReceived;
            int64_t expected = task.countOfBytesExpectedToReceive;
            unsigned long long denom = (expected > 0) ? (unsigned long long)expected : kMasterDbFallbackSize;
            if (recvd > 0) {
                int pct = (int)((recvd * 100ULL) / denom);
                if (pct > 99) pct = 99;
                SetLogButtonTitle([NSString stringWithFormat:@"DL %d%%", pct]);
                UpdateMasterDbOverlay(recvd, denom, CFAbsoluteTimeGetCurrent() - dlStartTime);
            }
        });
        dispatch_resume(timer);
        [task resume];
        dispatch_semaphore_wait(dlSem, DISPATCH_TIME_FOREVER);
        dispatch_source_cancel(timer);
        [sess finishTasksAndInvalidate];

        if (downloadedTmp) {
            NSDictionary *tmpAttrs = [fm attributesOfItemAtPath:downloadedTmp.path error:nil];
            unsigned long long dlSz = [tmpAttrs[NSFileSize] unsignedLongLongValue];
            if ((remoteLen > 0 && dlSz == (unsigned long long)remoteLen) || dlSz >= 100000000ULL) {
                if (remoteEtag) {
                    [[NSUserDefaults standardUserDefaults] setObject:remoteEtag forKey:etagKey];
                }
                if (remoteLen > 0) {
                    [[NSUserDefaults standardUserDefaults] setObject:@(remoteLen) forKey:sizeKey];
                } else {
                    [[NSUserDefaults standardUserDefaults] setObject:@((long long)dlSz) forKey:sizeKey];
                }
                [[NSUserDefaults standardUserDefaults] setObject:curLang forKey:@"JumputiMasterDbLang"];
                [fm removeItemAtPath:mstPath error:nil];
                [fm removeItemAtPath:docLocalPath error:nil];
                [fm removeItemAtPath:rootPath error:nil];
                if ([fm moveItemAtPath:downloadedTmp.path toPath:mstPath error:nil]) {
                    [fm linkItemAtPath:mstPath toPath:docLocalPath error:nil];
                    [fm linkItemAtPath:mstPath toPath:rootPath error:nil];
                    JLog(@"MASTER_DB ready at %@ (%llu bytes)", mstPath, dlSz);
                }
            } else {
                JLog(@"MASTER_DB size mismatch (%llu != %lld)", dlSz, remoteLen);
                [fm removeItemAtPath:downloadedTmp.path error:nil];
            }
        } else {
            JLog(@"MASTER_DB download failed: %@", dlErr.localizedDescription ?: @"unknown");
        }
        HideMasterDbOverlay();
        SetLogButtonTitle(@"LOG");
        dispatch_semaphore_signal(gMasterDbSem);
        dispatch_async(dispatch_get_main_queue(), ^{
            AttachMasterDbIfReady(YES);
        });
    });
}

static void AttachMasterDbIfReady(BOOL forceCheck) {
    if (![NSThread isMainThread]) return;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    void **instPtr = (void **)((uintptr_t)0x10277cfb8 + (uintptr_t)slide);
    void *mgr = *instPtr;
    if (!mgr) return;
    void *db = *(void **)((uintptr_t)mgr + 0x28);
    if (!db || (!forceCheck && db == gMstAttachedDb)) return;
    if (gMasterDbSem) {
        if (!forceCheck) {
            if (dispatch_semaphore_wait(gMasterDbSem, DISPATCH_TIME_NOW) != 0) return;
        } else {
            dispatch_semaphore_wait(gMasterDbSem, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC));
        }
        dispatch_semaphore_signal(gMasterDbSem);
    }

    NSArray *libPaths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
    if (libPaths.count == 0) return;
    NSString *mstPath = [[libPaths[0] stringByAppendingPathComponent:@"YDS"] stringByAppendingPathComponent:@"yds_mst.db"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:mstPath error:nil];
    if ([attrs[NSFileSize] unsignedLongLongValue] < 100000000ULL) return;

    typedef int (*prep_fn)(void *, const char *, int, void **, const char **);
    typedef int (*step_fn)(void *);
    typedef int (*fin_fn)(void *);
    prep_fn p_prep = (prep_fn)((uintptr_t)0x100347c6c + (uintptr_t)slide);
    step_fn p_step = (step_fn)((uintptr_t)0x100342a94 + (uintptr_t)slide);
    fin_fn p_fin = (fin_fn)((uintptr_t)0x10034108c + (uintptr_t)slide);

    void *tStmt = NULL;
    int tRc = p_prep(db, "SELECT 1 FROM mst.cycle_quests LIMIT 1", -1, &tStmt, NULL);
    if (tStmt) p_fin(tStmt);
    if (tRc != 0) {
        NSString *sql = [NSString stringWithFormat:@"ATTACH DATABASE '%@' AS mst KEY ''", mstPath];
        void *stmt = NULL;
        int rcPrep = p_prep(db, sql.UTF8String, -1, &stmt, NULL);
        int rcStep = -1;
        if (rcPrep == 0 && stmt) {
            rcStep = p_step(stmt);
            p_fin(stmt);
        }
        if (rcStep != 101) {
            void *dStmt = NULL;
            if (p_prep(db, "DETACH DATABASE mst", -1, &dStmt, NULL) == 0 && dStmt) {
                p_step(dStmt);
                p_fin(dStmt);
            }
            void *rStmt = NULL;
            rcPrep = p_prep(db, sql.UTF8String, -1, &rStmt, NULL);
            rcStep = -1;
            if (rcPrep == 0 && rStmt) {
                rcStep = p_step(rStmt);
                p_fin(rStmt);
            }
        }
        JLog(@"ATTACH_MST db=%p rcPrep=%d rcStep=%d path=%@", db, rcPrep, rcStep, mstPath);
        void *vStmt = NULL;
        tRc = p_prep(db, "SELECT 1 FROM mst.cycle_quests LIMIT 1", -1, &vStmt, NULL);
        if (vStmt) p_fin(vStmt);
    }
    if (tRc == 0) {
        gMstAttachedDb = db;
        // Eliminate 80% login stall rebuilding usr.folders / usr.unit_effect_filter in Urtharbrunnr.db (schema "usr").
        // Mimisbrunnr.db ("main") and Urtharbrunnr.db ("usr") are local caches re-synced from server on login.
        static void *gFastPragmaDb = NULL;
        static BOOL gUsrPragmaOk = NO;
        void *uCheckStmt = NULL;
        BOOL hasUsr = (p_prep(db, "SELECT 1 FROM usr.folders LIMIT 1", -1, &uCheckStmt, NULL) == 0);
        if (uCheckStmt) p_fin(uCheckStmt);
        if (gFastPragmaDb != db || (hasUsr && !gUsrPragmaOk)) {
            static const char *kFastPragmas[] = {
                "PRAGMA main.synchronous = OFF",
                "PRAGMA main.journal_mode = MEMORY",
                "PRAGMA main.temp_store = MEMORY",
                "PRAGMA main.cache_size = -65536",
                "PRAGMA usr.synchronous = OFF",
                "PRAGMA usr.journal_mode = MEMORY",
                "PRAGMA usr.temp_store = MEMORY",
                "PRAGMA usr.cache_size = -65536",
                "PRAGMA mst.cache_size = -65536",
                "PRAGMA mst.mmap_size = 268435456",
                "PRAGMA temp_store = MEMORY",
            };
            int pOk = 0;
            int uOk = 0;
            for (int i = 0; i < 11; i++) {
                void *pStmt = NULL;
                if (p_prep(db, kFastPragmas[i], -1, &pStmt, NULL) == 0 && pStmt) {
                    int prc = p_step(pStmt);
                    if (prc == 100 || prc == 101) {
                        pOk++;
                        if (i >= 4 && i <= 7) uOk++;
                    }
                    p_fin(pStmt);
                }
            }
            gFastPragmaDb = db;
            if (hasUsr && uOk >= 3) gUsrPragmaOk = YES;
            JLog(@"SQLITE_FAST_PRAGMA db=%p hasUsr=%d ok=%d/11 uOk=%d/4", db, hasUsr ? 1 : 0, pOk, uOk);
        }
        void *uTitleStmt = NULL;
        if (p_prep(db, "UPDATE mst.title_settings SET start_date = '1970-01-01 00:00:00' WHERE end_date > '2026-01-01' AND start_date > '1970-01-01 00:00:00'", -1, &uTitleStmt, NULL) == 0 && uTitleStmt) {
            p_step(uTitleStmt);
            p_fin(uTitleStmt);
        }
        // Match Android EventRotationConfig.LOGBOOK_R1_IDS strictly for Voyage Log (leaves Event Island untouched).
        static void *gLogbookGatedDb = NULL;
        if (gLogbookGatedDb != db) {
            static const char *kLogbookR1Sql[] = {
                "UPDATE mst.logbook_group_quest_packages SET end_date = '1970-01-01 00:00:00' WHERE quest_id NOT IN (30029,30072,30128,30129,30147,30153,30154,30206,30209,30210,40005,40042,40049,40058,40061,40062,40063,40064,40127,40128,40149,40204,40205,40207,40232,40270,40273,40274,64001,70035,70036,70119,70144,70145,70201,70202,70250,70251,70252)",
                "UPDATE mst.logbook_group_quest_packages SET end_date = '2970-01-01 11:59:59' WHERE quest_id IN (30029,30072,30128,30129,30147,30153,30154,30206,30209,30210,40005,40042,40049,40058,40061,40062,40063,40064,40127,40128,40149,40204,40205,40207,40232,40270,40273,40274,64001,70035,70036,70119,70144,70145,70201,70202,70250,70251,70252)",
                "UPDATE mst.logbook_group_quests SET end_date = '1970-01-01 00:00:00' WHERE logbook_group_quest_id NOT IN (SELECT DISTINCT logbook_group_quest_id FROM mst.logbook_group_quest_packages WHERE quest_id IN (30029,30072,30128,30129,30147,30153,30154,30206,30209,30210,40005,40042,40049,40058,40061,40062,40063,40064,40127,40128,40149,40204,40205,40207,40232,40270,40273,40274,64001,70035,70036,70119,70144,70145,70201,70202,70250,70251,70252))",
                "UPDATE mst.logbook_group_quests SET end_date = '2970-01-01 11:59:59' WHERE logbook_group_quest_id IN (SELECT DISTINCT logbook_group_quest_id FROM mst.logbook_group_quest_packages WHERE quest_id IN (30029,30072,30128,30129,30147,30153,30154,30206,30209,30210,40005,40042,40049,40058,40061,40062,40063,40064,40127,40128,40149,40204,40205,40207,40232,40270,40273,40274,64001,70035,70036,70119,70144,70145,70201,70202,70250,70251,70252))",
            };
            int rcs[4] = {-1, -1, -1, -1};
            for (int i = 0; i < 4; i++) {
                void *lbStmt = NULL;
                int prep = p_prep(db, kLogbookR1Sql[i], -1, &lbStmt, NULL);
                if (prep == 0 && lbStmt) {
                    rcs[i] = p_step(lbStmt);
                    p_fin(lbStmt);
                } else {
                    rcs[i] = prep;
                }
            }
            if (rcs[0] == 101 && rcs[1] == 101 && rcs[2] == 101 && rcs[3] == 101) {
                gLogbookGatedDb = db;
            }
            JLog(@"LOGBOOK_R1_GATE db=%p rcs=%d,%d,%d,%d", db, rcs[0], rcs[1], rcs[2], rcs[3]);
        }
        // Sync Gathering Festival Character Choice (gacha_id=18005) selector pool into mst.select_gacha_characters
        // from cached server /gacha/character_list IDs (or the 695-unit private_special_pools.json default on first boot).
        static void *gSelectorSyncedDb = NULL;
        if (gSelectorSyncedDb != db) {
            NSString *csv = [NSUserDefaults.standardUserDefaults stringForKey:@"JumputiSelector18005Ids"];
            if (csv.length < 20) csv = kSelector18005DefaultCsv;
            NSArray<NSString *> *parts = [csv componentsSeparatedByString:@","];
            if (parts.count >= 100) {
                auto execSql = ^int(const char *q) {
                    void *st = NULL;
                    int pr = p_prep(db, q, -1, &st, NULL);
                    if (pr == 0 && st) {
                        int sr = p_step(st);
                        p_fin(st);
                        return sr;
                    }
                    return pr;
                };
                execSql("BEGIN");
                int drc = execSql("DELETE FROM mst.select_gacha_characters WHERE gacha_id = 18005");
                int inserted = 0;
                for (NSUInteger i = 0; i < parts.count; i += 80) {
                    NSMutableString *ins = [NSMutableString stringWithString:@"INSERT OR IGNORE INTO mst.select_gacha_characters (gacha_id, character_id) VALUES "];
                    NSUInteger end = MIN(i + 80, parts.count);
                    BOOL first = YES;
                    for (NSUInteger j = i; j < end; j++) {
                        NSInteger cid = parts[j].integerValue;
                        if (cid <= 0) continue;
                        if (!first) [ins appendString:@","];
                        [ins appendFormat:@"(18005,%ld)", (long)cid];
                        first = NO;
                        inserted++;
                    }
                    if (!first) execSql(ins.UTF8String);
                }
                int crc = execSql("COMMIT");
                if (drc == 101 && crc == 101) gSelectorSyncedDb = db;
                JLog(@"SELECTOR_18005_SYNC db=%p count=%d drc=%d crc=%d", db, inserted, drc, crc);
            }
        }
    }

    // Verify usr database is attached; if not (e.g. key mismatch from earlier test build), attach fallback usr_en.db
    void *uStmt = NULL;
    int uRc = p_prep(db, "SELECT 1 FROM usr.temporary_store LIMIT 1", -1, &uStmt, NULL);
    if (uStmt) p_fin(uStmt);
    if (uRc != 0) {
        NSString *usrPath = [[libPaths[0] stringByAppendingPathComponent:@"YDS"] stringByAppendingPathComponent:@"yds_usr_en.db"];
        NSString *uSql = [NSString stringWithFormat:@"ATTACH DATABASE '%@' AS usr KEY ''", usrPath];
        void *aStmt = NULL;
        int aPrep = p_prep(db, uSql.UTF8String, -1, &aStmt, NULL);
        int aStep = -1;
        if (aPrep == 0 && aStmt) {
            aStep = p_step(aStmt);
            p_fin(aStmt);
        }
        JLog(@"ATTACH_USR_FALLBACK uRc=%d aPrep=%d aStep=%d", uRc, aPrep, aStep);
    } else {
        JLog(@"USR_OK");
    }
}

static void hook_connDidFinishLoading(id self, SEL _cmd, NSURLConnection *conn) {
    NSString *urlStr = conn.currentRequest.URL.absoluteString ?: @"?";
    if ([urlStr containsString:@"/auth/version"]) {
        if (gMasterDbSem) {
            dispatch_semaphore_wait(gMasterDbSem, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC));
            dispatch_semaphore_signal(gMasterDbSem);
        }
    }
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)conn];
    NSMutableData *buf = nil;
    @synchronized (gHookLock) {
        buf = gConnBuffers[key];
        if (buf) [gConnBuffers removeObjectForKey:key];
    }
    if (buf) {
        NSData *outData = PatchResponseData(urlStr, buf);
        if ([urlStr containsString:@"/giftbox/receive_gift"] || [urlStr containsString:@"/quest/solo/"] || [urlStr containsString:@"/pvp/"] || ([urlStr containsString:@"/gacha/"] && ![urlStr containsString:@"/gacha/list"])) {
            NSString *preview = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
            if (preview.length > 500) preview = [preview substringToIndex:500];
            JLog(@"CONN_BODY %@ -> %@", urlStr, preview ?: @"<non-utf8>");
        }
        IMP origData = GetOrigIMP(self, @selector(connection:didReceiveData:));
        if (origData) ((void (*)(id, SEL, NSURLConnection *, NSData *))origData)(self, @selector(connection:didReceiveData:), conn, outData);
    }
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL, NSURLConnection *))orig)(self, _cmd, conn);
    if ([urlStr containsString:@"/auth/version"]) PrewarmLaunchGrantAsync();
    if ([urlStr containsString:@"/player/status"]) {
        gStartupScanDone = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        AttachMasterDbIfReady(YES);
    });
}

static void hook_connDidFail(id self, SEL _cmd, NSURLConnection *conn, NSError *err) {
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)conn];
    @synchronized (gHookLock) { [gConnBuffers removeObjectForKey:key]; }
    NSString *failUrl = conn.currentRequest.URL.absoluteString ?: @"?";
    JLog(@"CONN_ERR %@ err=%@", failUrl, err.localizedDescription);
    IMP orig = GetOrigIMP(self, _cmd);
    if (orig) ((void (*)(id, SEL, NSURLConnection *, NSError *))orig)(self, _cmd, conn, err);
}

static void HookConnDelegate(id delegate) {
    if (!delegate) return;
    Class cls = [delegate class];
    NSString *clsName = NSStringFromClass(cls);
    @synchronized (gHookLock) {
        if (!gHookedConnDelegates) gHookedConnDelegates = [NSMutableSet new];
        if ([gHookedConnDelegates containsObject:clsName]) return;
        [gHookedConnDelegates addObject:clsName];
        SEL sResp = @selector(connection:didReceiveResponse:);
        Method mResp = class_getInstanceMethod(cls, sResp);
        if (mResp) SaveOrigIMP(cls, sResp, method_setImplementation(mResp, (IMP)hook_connDidReceiveResponse));
        SEL sData = @selector(connection:didReceiveData:);
        Method mData = class_getInstanceMethod(cls, sData);
        if (mData) SaveOrigIMP(cls, sData, method_setImplementation(mData, (IMP)hook_connDidReceiveData));
        SEL sFin = @selector(connectionDidFinishLoading:);
        Method mFin = class_getInstanceMethod(cls, sFin);
        if (mFin) SaveOrigIMP(cls, sFin, method_setImplementation(mFin, (IMP)hook_connDidFinishLoading));
        SEL sFail = @selector(connection:didFailWithError:);
        Method mFail = class_getInstanceMethod(cls, sFail);
        if (mFail) SaveOrigIMP(cls, sFail, method_setImplementation(mFail, (IMP)hook_connDidFail));
    }
}

static NSURLSessionDataTask *hook_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *req) {
    if ([self respondsToSelector:@selector(delegate)]) {
        HookSessionDelegate([self performSelector:@selector(delegate)]);
    }
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *))orig_dataTaskWithRequest)(self, _cmd, RewriteRequest(req));
}

static BOOL gRtBootErrorShown = NO;

static void RunDataTaskWithBootstrapRetry(id sess, SEL cmd, NSURLRequest *req, int attempt, void (^handler)(NSData *, NSURLResponse *, NSError *)) {
    NSString *urlStr = req.URL.absoluteString ?: @"?";
    BOOL isBootstrap = [urlStr containsString:@"/v3.2/config/"] || [urlStr containsString:@"/v1/LGYDS/"] || [urlStr containsString:@"/auth/v3"];
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
        JLog(@"RESP %ld %@ (bytes=%lu err=%@ try=%d)", (long)code, urlStr, (unsigned long)data.length, err.localizedDescription ?: @"none", attempt);
        if (code == 426) HandleUpgradeRequiredIfNeeded(code, data);
        CheckForceKillFromResponse(resp, data);
        if (isBootstrap && (err != nil || code <= 0 || code >= 500) && attempt < 3) {
            double delay = (double)(attempt + 1) * 1.2;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                RunDataTaskWithBootstrapRetry(sess, cmd, req, attempt + 1, handler);
            });
            return;
        }
        if (isBootstrap && (err != nil || code <= 0 || code >= 500) && RtPvpEnabled() && !gRtBootErrorShown) {
            gRtBootErrorShown = YES;
            NSString *emsg = err.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)code];
            dispatch_async(dispatch_get_main_queue(), ^{
                UIWindow *w = UIApplication.sharedApplication.windows.firstObject;
                UIViewController *vc = w.rootViewController;
                while (vc.presentedViewController) vc = vc.presentedViewController;
                if (!vc) return;
                BOOL isJa = [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"JumputiLang"] isEqualToString:@"ja"];
                NSString *title = isJa ? @"サーバーメンテナンス中" : @"Server Maintenance";
                NSString *fmt = isJa
                    ? @"現在サーバーが一時的に停止しているか、メンテナンス中です。\n\nサーバー状況はDiscordでご確認ください。\n\n(%@)"
                    : @"The server is temporarily down or under maintenance.\n\nPlease check Discord for server status.\n\n(%@)";
                NSString *msg = [NSString stringWithFormat:fmt, emsg];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                [vc presentViewController:ac animated:YES completion:nil];
            });
        }
        NSData *outData = data;
        NSURLResponse *outResp = resp;
        if (([urlStr containsString:@"/tracking/"] || [urlStr containsString:@"/v2/event"] || [urlStr containsString:@"/v2/common/"] || [urlStr containsString:@"/v2/profile"] || [urlStr containsString:@"/promotion-channel/"]) && code != 200) {
            outResp = [[NSHTTPURLResponse alloc] initWithURL:req.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
            NSString *mockJson = [urlStr containsString:@"/promotion-channel/"]
                ? @"{\"code\":0,\"status\":\"ok\",\"result\":{\"promotions\":[]}}"
                : @"{\"code\":0,\"status\":\"ok\",\"result\":{}}";
            outData = [mockJson dataUsingEncoding:NSUTF8StringEncoding];
        } else {
            outData = PatchResponseData(urlStr, data);
        }
        handler(outData, outResp, err);
    };
    NSURLSessionDataTask *t = ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequestCompletion)(sess, cmd, req, wrapped);
    if (attempt > 0) [t resume];
}

static NSURLSessionDataTask *hook_dataTaskWithRequestCompletion(id self, SEL _cmd, NSURLRequest *req, void (^handler)(NSData *, NSURLResponse *, NSError *)) {
    NSURLRequest *newReq = RewriteRequest(req);
    if (!handler || ShouldSkipThirdPartyHost(req.URL.host)) {
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequestCompletion)(self, _cmd, newReq, handler);
    }
    NSString *urlStr = newReq.URL.absoluteString ?: @"?";
    BOOL isBootstrap = [urlStr containsString:@"/v3.2/config/"] || [urlStr containsString:@"/v1/LGYDS/"] || [urlStr containsString:@"/auth/v3"];
    if (isBootstrap) {
        __block NSURLSessionDataTask *firstTask = nil;
        void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
            JLog(@"RESP %ld %@ (bytes=%lu err=%@ try=0)", (long)code, urlStr, (unsigned long)data.length, err.localizedDescription ?: @"none");
            if (code == 426) HandleUpgradeRequiredIfNeeded(code, data);
            CheckForceKillFromResponse(resp, data);
            if (err != nil || code <= 0 || code >= 500) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    RunDataTaskWithBootstrapRetry(self, _cmd, newReq, 1, handler);
                });
                return;
            }
            handler(PatchResponseData(urlStr, data), resp, err);
        };
        firstTask = ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequestCompletion)(self, _cmd, newReq, wrapped);
        return firstTask;
    }
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
        JLog(@"RESP %ld %@ (bytes=%lu err=%@)", (long)code, urlStr, (unsigned long)data.length, err.localizedDescription ?: @"none");
        if (code == 426) HandleUpgradeRequiredIfNeeded(code, data);
        CheckForceKillFromResponse(resp, data);
        NSData *outData = data;
        NSURLResponse *outResp = resp;
        if (([urlStr containsString:@"/tracking/"] || [urlStr containsString:@"/v2/event"] || [urlStr containsString:@"/v2/common/"] || [urlStr containsString:@"/v2/profile"] || [urlStr containsString:@"/promotion-channel/"]) && code != 200) {
            outResp = [[NSHTTPURLResponse alloc] initWithURL:newReq.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
            NSString *mockJson = [urlStr containsString:@"/promotion-channel/"]
                ? @"{\"code\":0,\"status\":\"ok\",\"result\":{\"promotions\":[]}}"
                : @"{\"code\":0,\"status\":\"ok\",\"result\":{}}";
            outData = [mockJson dataUsingEncoding:NSUTF8StringEncoding];
        } else {
            outData = PatchResponseData(urlStr, data);
        }
        handler(outData, outResp, err);
    };
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, id))orig_dataTaskWithRequestCompletion)(self, _cmd, newReq, wrapped);
}

static NSURLSessionDataTask *hook_dataTaskWithURL(id self, SEL _cmd, NSURL *url) {
    NSURL *rw = RewriteURL(url);
    JLog(@"SESS_URL %@", rw.absoluteString ?: @"?");
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURL *))orig_dataTaskWithURL)(self, _cmd, rw);
}

static NSURLSessionDataTask *hook_dataTaskWithURLCompletion(id self, SEL _cmd, NSURL *url, id handler) {
    NSURL *rw = (self == gAssetSession) ? url : RewriteURL(url);
    JLog(@"SESS_URL_CB %@", rw.absoluteString ?: @"?");
    return ((NSURLSessionDataTask *(*)(id, SEL, NSURL *, id))orig_dataTaskWithURLCompletion)(self, _cmd, rw, handler);
}

static NSURLSessionDownloadTask *hook_downloadTaskWithRequest(id self, SEL _cmd, NSURLRequest *req) {
    NSURLRequest *rw = RewriteRequest(req);
    JLog(@"DL_REQ %@", rw.URL.absoluteString ?: @"?");
    return ((NSURLSessionDownloadTask *(*)(id, SEL, NSURLRequest *))orig_downloadTaskWithRequest)(self, _cmd, rw);
}

static NSURLSessionDownloadTask *hook_downloadTaskWithRequestCompletion(id self, SEL _cmd, NSURLRequest *req, id handler) {
    NSURLRequest *rw = RewriteRequest(req);
    JLog(@"DL_REQ_CB %@", rw.URL.absoluteString ?: @"?");
    return ((NSURLSessionDownloadTask *(*)(id, SEL, NSURLRequest *, id))orig_downloadTaskWithRequestCompletion)(self, _cmd, rw, handler);
}

static NSURLSessionDownloadTask *hook_downloadTaskWithURL(id self, SEL _cmd, NSURL *url) {
    NSURL *rw = RewriteURL(url);
    JLog(@"DL_URL %@", rw.absoluteString ?: @"?");
    return ((NSURLSessionDownloadTask *(*)(id, SEL, NSURL *))orig_downloadTaskWithURL)(self, _cmd, rw);
}

static NSURLSessionDownloadTask *hook_downloadTaskWithURLCompletion(id self, SEL _cmd, NSURL *url, id handler) {
    NSURL *rw = RewriteURL(url);
    JLog(@"DL_URL_CB %@", rw.absoluteString ?: @"?");
    return ((NSURLSessionDownloadTask *(*)(id, SEL, NSURL *, id))orig_downloadTaskWithURLCompletion)(self, _cmd, rw, handler);
}

// --- NSURLConnection swizzles ---
static IMP orig_sendAsync = NULL;
static IMP orig_sendSync = NULL;
static IMP orig_connInitDelegate = NULL;
static IMP orig_connInitDelegateStart = NULL;
static IMP orig_connWithRequest = NULL;

static void hook_sendAsync(id self, SEL _cmd, NSURLRequest *req, NSOperationQueue *q, id handler) {
    ((void (*)(id, SEL, NSURLRequest *, NSOperationQueue *, id))orig_sendAsync)(self, _cmd, RewriteRequest(req), q, handler);
}

static NSData *hook_sendSync(id self, SEL _cmd, NSURLRequest *req, NSURLResponse **resp, NSError **err) {
    return ((NSData *(*)(id, SEL, NSURLRequest *, NSURLResponse **, NSError **))orig_sendSync)(self, _cmd, RewriteRequest(req), resp, err);
}

static id hook_connInitDelegate(id self, SEL _cmd, NSURLRequest *req, id delegate) {
    HookConnDelegate(delegate);
    return ((id (*)(id, SEL, NSURLRequest *, id))orig_connInitDelegate)(self, _cmd, RewriteRequest(req), delegate);
}

static id hook_connInitDelegateStart(id self, SEL _cmd, NSURLRequest *req, id delegate, BOOL startImmediately) {
    HookConnDelegate(delegate);
    return ((id (*)(id, SEL, NSURLRequest *, id, BOOL))orig_connInitDelegateStart)(self, _cmd, RewriteRequest(req), delegate, startImmediately);
}

static id hook_connWithRequest(id self, SEL _cmd, NSURLRequest *req, id delegate) {
    HookConnDelegate(delegate);
    return ((id (*)(id, SEL, NSURLRequest *, id))orig_connWithRequest)(self, _cmd, RewriteRequest(req), delegate);
}

// --- Suppress LIAPP ALERT UIAlertController ---
static IMP orig_presentViewController = NULL;

static void hook_presentViewController(id self, SEL _cmd, UIViewController *vc, BOOL animated, id completion) {
    UIViewController *termsTarget = vc;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        termsTarget = ((UINavigationController *)vc).topViewController ?: vc;
    }
    if ([NSStringFromClass([termsTarget class]) isEqualToString:@"AuthPrivacyPolicyTermsViewControllerIos"]) {
        JLog(@"TERMS_AUTO_AGREE %@", NSStringFromClass([vc class]));
        SEL cbSel = NSSelectorFromString(@"callback");
        if ([termsTarget respondsToSelector:cbSel]) {
            IMP cbImp = [termsTarget methodForSelector:cbSel];
            void (^cb)(BOOL, id) = ((id (*)(id, SEL))cbImp)(termsTarget, cbSel);
            if (cb) cb(YES, @"");
        }
        if (completion) {
            ((void (^)(void))completion)();
        }
        return;
    }
    if ([vc isKindOfClass:[UIAlertController class]]) {
        UIAlertController *ac = (UIAlertController *)vc;
        NSString *title = ac.title ?: @"";
        NSString *msg = ac.message ?: @"";
        if ([title containsString:@"LIAPP"] || [msg containsString:@"tampered"] || [msg containsString:@"UCODE"]) {
            JLog(@"SUPPRESSED LIAPP: %@ | %@", title, msg);
            if (completion) {
                ((void (^)(void))completion)();
            }
            return;
        }
    }
    ((void (*)(id, SEL, UIViewController *, BOOL, id))orig_presentViewController)(self, _cmd, vc, animated, completion);
}

// --- Stub ObjC Liapp / LiappOrder classes ---
static id noop_init(id self, SEL _cmd) {
    return self;
}

static uintptr_t noop_zero(id self, SEL _cmd) {
    return 0;
}

static void StubObjCClass(const char *clsName) {
    Class cls = objc_getClass(clsName);
    if (!cls) {
        JLog(@"Class %s not found", clsName);
        return;
    }
    Class meta = object_getClass((id)cls);
    Class targets[2] = { cls, meta };
    for (int t = 0; t < 2; t++) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(targets[t], &count);
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            NSString *name = NSStringFromSelector(sel);
            if ([name isEqualToString:@"dealloc"] || [name isEqualToString:@".cxx_destruct"] ||
                [name isEqualToString:@"retain"] || [name isEqualToString:@"release"] ||
                [name isEqualToString:@"class"]) {
                continue;
            }
            JLog(@"Stub %s %s.%@", t == 1 ? "+" : "-", clsName, name);
            if ([name hasPrefix:@"init"]) {
                method_setImplementation(methods[i], (IMP)noop_init);
            } else {
                method_setImplementation(methods[i], (IMP)noop_zero);
            }
        }
        if (methods) free(methods);
    }
}

// --- NeloLog swizzles to see exact internal error messages ---
static IMP orig_neloSendLog = NULL;
static IMP orig_neloErr = NULL;
static IMP orig_neloWarn = NULL;

static BOOL hook_neloSendLog(id self, SEL _cmd, id inst, NSInteger level, NSString *code, NSString *msg, NSString *loc) {
    JLog(@"NELO[%ld] code=%@ loc=%@ msg=%@", (long)level, code, loc, msg);
    return orig_neloSendLog ? ((BOOL (*)(id, SEL, id, NSInteger, NSString *, NSString *, NSString *))orig_neloSendLog)(self, _cmd, inst, level, code, msg, loc) : NO;
}

static BOOL hook_neloErr(id self, SEL _cmd, id inst, NSString *code, NSString *msg, NSString *loc) {
    JLog(@"NELO_ERR code=%@ loc=%@ msg=%@", code, loc, msg);
    return orig_neloErr ? ((BOOL (*)(id, SEL, id, NSString *, NSString *, NSString *))orig_neloErr)(self, _cmd, inst, code, msg, loc) : NO;
}

static BOOL hook_neloWarn(id self, SEL _cmd, id inst, NSString *code, NSString *msg, NSString *loc) {
    JLog(@"NELO_WARN code=%@ loc=%@ msg=%@", code, loc, msg);
    return orig_neloWarn ? ((BOOL (*)(id, SEL, id, NSString *, NSString *, NSString *))orig_neloWarn)(self, _cmd, inst, code, msg, loc) : NO;
}

static void SwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *outOrig = method_setImplementation(m, newImp);
}

static void SwizzleClass(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return;
    *outOrig = method_setImplementation(m, newImp);
}

static void SignalHandler(int sig, siginfo_t *info, void *ctx);
static void UncaughtExceptionHandler(NSException *ex);
static void InstallCrashHandlers(void);

// --- Dedicated top-level UIWindow for LOG button ---
@interface JumputiPassThroughWindow : UIWindow
@end
@implementation JumputiPassThroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self || v == self.rootViewController.view) ? nil : v;
}
@end

@interface JumputiInventoryHud : NSObject
+ (void)installInWindow:(UIWindow *)win;
+ (void)openModal;
+ (void)postToolAction:(NSString *)action values:(NSDictionary *)values opId:(NSString *)opId completion:(void (^)(NSDictionary *resp, NSString *errMsg))completion;
@end

static UIButton *gAtPillBtn = nil;
@interface JumputiAutoTeamModalVC : UIViewController
+ (void)openFromPill;
@end

@interface JumputiAutoRepeatHud : NSObject
+ (void)installInWindow:(UIWindow *)win;
+ (void)openModal;
+ (void)refreshUIWithStatus:(NSString *)status;
+ (void)requestRefillNeeded:(NSInteger)needed useBuckets:(BOOL)useBuckets useRubies:(BOOL)useRubies maxRubiesLeft:(NSInteger)maxRubiesLeft;
@end

@interface JumputiLogOverlay : NSObject
+ (void)install;
+ (void)showLogs;
@end

static UIButton *gArPill = nil;

// --- Phase 2: Live Co-op & Rankings HUD (CO-OP: 0 pill + modal) ---
@interface JumputiCoopModalVC : UIViewController
@end

@interface JumputiCoopHud : NSObject
+ (void)installInWindow:(UIWindow *)win;
+ (void)openModal;
+ (void)refreshRooms;
+ (void)refreshLeaderboard;
@end

static UIButton *gCoopPill = nil;
static BOOL gCoopPillUserHidden = NO;
static UIView *gCoopBanner = nil;
static NSTimer *gCoopTimer = nil;
static BOOL gCoopInitialPollDone = NO;
static BOOL gCoopFetchRoomsInFlight = NO;
static BOOL gCoopFetchBoardInFlight = NO;
static NSInteger gCoopCount = 0;
static NSArray<NSDictionary *> *gCoopRooms = nil;
static NSString *gCoopRoomsErr = @"";
static NSMutableSet<NSString *> *gCoopKnownRooms = nil;
static NSArray<NSDictionary *> *gBoardCoop = nil;
static NSArray<NSDictionary *> *gBoardTower = nil;
static NSArray<NSDictionary *> *gBoardRank = nil;
static NSString *gBoardErr = @"";
static NSCache<NSString *, UIImage *> *gCoopImgCache = nil;
static __weak JumputiCoopModalVC *gCoopModal = nil;

@interface JumputiCoopModalVC ()
@property (nonatomic, assign) NSInteger activeTab; // 0 = Rooms, 1 = Rankings
@property (nonatomic, assign) NSInteger boardCat;  // 0 = Co-op, 1 = Tower, 2 = Rank
@property (nonatomic, strong) UIButton *tabRoomsBtn;
@property (nonatomic, strong) UIButton *tabBoardBtn;
@property (nonatomic, strong) UIView *subChipsRow;
@property (nonatomic, strong) UIButton *chipCoopBtn;
@property (nonatomic, strong) UIButton *chipTowerBtn;
@property (nonatomic, strong) UIButton *chipRankBtn;
@property (nonatomic, strong) UIButton *muteBtn;
@property (nonatomic, strong) UILabel *rightStatusLbl;
@property (nonatomic, strong) UILabel *statusLbl;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *listStack;
@end

#define JSTR(jp, en) (JumputiIsJapaneseMode() ? (jp) : (en))

@implementation JumputiCoopModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 24.0, 420.0);
    CGFloat H = MIN(self.view.bounds.size.height - 84.0, 600.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, W - 100, 24)];
    title.text = JSTR(@"マルチ & ランキング", @"Co-op & Rankings");
    title.textColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    title.font = [UIFont boldSystemFontOfSize:17];
    [card addSubview:title];

    UILabel *rStatus = [[UILabel alloc] initWithFrame:CGRectMake(W - 92, 14, 78, 20)];
    rStatus.textAlignment = NSTextAlignmentRight;
    rStatus.textColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    rStatus.font = [UIFont boldSystemFontOfSize:11];
    [card addSubview:rStatus];
    self.rightStatusLbl = rStatus;

    CGFloat topBtnW = (W - 44.0) / 3.0;
    UIButton *tRooms = [UIButton buttonWithType:UIButtonTypeSystem];
    tRooms.frame = CGRectMake(14, 44, topBtnW, 32);
    tRooms.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    tRooms.layer.cornerRadius = 8;
    tRooms.layer.borderWidth = 1.0;
    [tRooms setTitle:JSTR(@"募集中の部屋", @"Open Rooms") forState:UIControlStateNormal];
    [tRooms addTarget:self action:@selector(onTabRooms) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:tRooms];
    self.tabRoomsBtn = tRooms;

    UIButton *tBoard = [UIButton buttonWithType:UIButtonTypeSystem];
    tBoard.frame = CGRectMake(14 + topBtnW + 8, 44, topBtnW, 32);
    tBoard.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    tBoard.layer.cornerRadius = 8;
    tBoard.layer.borderWidth = 1.0;
    [tBoard setTitle:JSTR(@"ランキング", @"Leaderboard") forState:UIControlStateNormal];
    [tBoard addTarget:self action:@selector(onTabBoard) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:tBoard];
    self.tabBoardBtn = tBoard;

    UIButton *muteBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    muteBtn.frame = CGRectMake(14 + (topBtnW + 8) * 2, 44, topBtnW, 32);
    muteBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    muteBtn.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    muteBtn.layer.cornerRadius = 8;
    muteBtn.layer.borderWidth = 1.0;
    [muteBtn addTarget:self action:@selector(onToggleMute) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:muteBtn];
    self.muteBtn = muteBtn;

    UIView *subRow = [[UIView alloc] initWithFrame:CGRectMake(14, 84, W - 28, 30)];
    [card addSubview:subRow];
    self.subChipsRow = subRow;

    CGFloat cw = (W - 44.0) / 3.0;
    self.chipCoopBtn = [self makeChip:JSTR(@"マルチ", @"Co-op") frame:CGRectMake(0, 0, cw, 28) action:@selector(onChipCoop)];
    self.chipTowerBtn = [self makeChip:JSTR(@"決闘", @"Tower Mode") frame:CGRectMake(cw + 8, 0, cw, 28) action:@selector(onChipTower)];
    self.chipRankBtn = [self makeChip:JSTR(@"ランク", @"Rank") frame:CGRectMake((cw + 8) * 2, 0, cw, 28) action:@selector(onChipRank)];
    [subRow addSubview:self.chipCoopBtn];
    [subRow addSubview:self.chipTowerBtn];
    [subRow addSubview:self.chipRankBtn];

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:CGRectMake(14, 122, W - 28, H - 178)];
    sv.alwaysBounceVertical = YES;
    [card addSubview:sv];
    self.scrollView = sv;

    CGFloat ftrY = H - 46;
    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideBtn.frame = CGRectMake(14, ftrY, topBtnW, 34);
    [hideBtn setTitle:JSTR(@"ピル非表示", @"Hide Pill") forState:UIControlStateNormal];
    [hideBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    hideBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    hideBtn.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    hideBtn.layer.cornerRadius = 8;
    hideBtn.layer.borderWidth = 1.0;
    hideBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [hideBtn addTarget:self action:@selector(onHidePill) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:hideBtn];

    UIButton *refBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    refBtn.frame = CGRectMake(14 + topBtnW + 8, ftrY, topBtnW, 34);
    [refBtn setTitle:JSTR(@"更新", @"Refresh") forState:UIControlStateNormal];
    [refBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    refBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    refBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    refBtn.layer.cornerRadius = 8;
    [refBtn addTarget:self action:@selector(onRefresh) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:refBtn];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(14 + (topBtnW + 8) * 2, ftrY, topBtnW, 34);
    [closeBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    closeBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    closeBtn.layer.cornerRadius = 8;
    closeBtn.layer.borderWidth = 1.0;
    closeBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sv addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:sv.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:sv.widthAnchor]
    ]];
    self.listStack = stack;

    [self reloadUI];
    [JumputiCoopHud refreshRooms];
    [JumputiCoopHud refreshLeaderboard];
}

- (UIButton *)makeChip:(NSString *)title frame:(CGRect)f action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = f;
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    b.layer.cornerRadius = 6;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onHidePill {
    gCoopPillUserHidden = YES;
    if (gCoopPill) gCoopPill.hidden = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)onRefresh {
    if (self.activeTab == 0) [JumputiCoopHud refreshRooms];
    else [JumputiCoopHud refreshLeaderboard];
}
- (void)onToggleMute {
    BOOL muted = ![NSUserDefaults.standardUserDefaults boolForKey:@"JumputiCoopMuteAlerts"];
    [NSUserDefaults.standardUserDefaults setBool:muted forKey:@"JumputiCoopMuteAlerts"];
    [self reloadUI];
}
- (void)onTabRooms { self.activeTab = 0; [self reloadUI]; }
- (void)onTabBoard {
    self.activeTab = 1;
    [self reloadUI];
    if (!gBoardCoop) [JumputiCoopHud refreshLeaderboard];
}
- (void)onChipCoop { self.boardCat = 0; [self reloadUI]; }
- (void)onChipTower { self.boardCat = 1; [self reloadUI]; }
- (void)onChipRank { self.boardCat = 2; [self reloadUI]; }

- (void)reloadUI {
    BOOL muted = [NSUserDefaults.standardUserDefaults boolForKey:@"JumputiCoopMuteAlerts"];
    [self.muteBtn setTitle:(muted ? JSTR(@"通知: OFF", @"Alerts: MUTED") : JSTR(@"通知: ON", @"Alerts: ON")) forState:UIControlStateNormal];
    UIColor *muteCol = muted
        ? [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0]
        : [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0];
    [self.muteBtn setTitleColor:muteCol forState:UIControlStateNormal];
    self.muteBtn.layer.borderColor = [muteCol colorWithAlphaComponent:0.6].CGColor;

    self.rightStatusLbl.text = (self.activeTab == 0)
        ? [NSString stringWithFormat:JSTR(@"%ld 件", @"%ld OPEN"), (long)gCoopCount]
        : JSTR(@"更新中", @"LIVE");
    if (self.activeTab == 0) {
        self.rightStatusLbl.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    } else {
        self.rightStatusLbl.textColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    }

    UIColor *goldBg = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    UIColor *darkTxt = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0];
    UIColor *idleBg = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    UIColor *borderCol = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0];

    self.tabRoomsBtn.backgroundColor = (self.activeTab == 0) ? goldBg : idleBg;
    [self.tabRoomsBtn setTitleColor:(self.activeTab == 0 ? darkTxt : UIColor.whiteColor) forState:UIControlStateNormal];
    self.tabRoomsBtn.layer.borderColor = (self.activeTab == 0 ? goldBg : borderCol).CGColor;

    self.tabBoardBtn.backgroundColor = (self.activeTab == 1) ? goldBg : idleBg;
    [self.tabBoardBtn setTitleColor:(self.activeTab == 1 ? darkTxt : UIColor.whiteColor) forState:UIControlStateNormal];
    self.tabBoardBtn.layer.borderColor = (self.activeTab == 1 ? goldBg : borderCol).CGColor;

    self.subChipsRow.hidden = (self.activeTab != 1);
    if (self.activeTab == 1) {
        NSArray<UIButton *> *chips = @[self.chipCoopBtn, self.chipTowerBtn, self.chipRankBtn];
        for (NSInteger i = 0; i < 3; i++) {
            BOOL sel = (self.boardCat == i);
            chips[i].backgroundColor = sel ? goldBg : idleBg;
            [chips[i] setTitleColor:(sel ? darkTxt : UIColor.whiteColor) forState:UIControlStateNormal];
            chips[i].layer.borderWidth = 1.0;
            chips[i].layer.borderColor = (sel ? goldBg : borderCol).CGColor;
        }
    }
    CGRect svF = self.scrollView.frame;
    CGFloat topY = (self.activeTab == 1) ? 122.0 : 86.0;
    svF.origin.y = topY;
    svF.size.height = self.scrollView.superview.bounds.size.height - topY - 56.0;
    self.scrollView.frame = svF;

    for (UIView *v in [self.listStack.arrangedSubviews copy]) {
        [self.listStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    if (self.activeTab == 0) {
        if (gCoopRooms.count == 0) {
            UIView *emptyBox = [UIView new];
            emptyBox.backgroundColor = idleBg;
            emptyBox.layer.cornerRadius = 10;
            emptyBox.layer.borderWidth = 1.0;
            emptyBox.layer.borderColor = borderCol.CGColor;
            UILabel *e1 = [UILabel new];
            e1.translatesAutoresizingMaskIntoConstraints = NO;
            e1.numberOfLines = 0;
            e1.textAlignment = NSTextAlignmentCenter;
            e1.textColor = UIColor.whiteColor;
            e1.font = [UIFont boldSystemFontOfSize:13];
            e1.text = gCoopRoomsErr.length > 0 ? gCoopRoomsErr : JSTR(@"現在募集中のマルチ・団バトル部屋はありません。", @"No open Co-op or Unity Battle rooms right now.");
            UILabel *e2 = [UILabel new];
            e2.translatesAutoresizingMaskIntoConstraints = NO;
            e2.numberOfLines = 0;
            e2.textAlignment = NSTextAlignmentCenter;
            e2.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
            e2.font = [UIFont systemFontOfSize:11.5];
            e2.text = JSTR(@"ゲーム内で部屋を作成するか「更新」をタップしてください。", @"Create a room in-game or tap Refresh to check again.");
            [emptyBox addSubview:e1]; [emptyBox addSubview:e2];
            [NSLayoutConstraint activateConstraints:@[
                [e1.topAnchor constraintEqualToAnchor:emptyBox.topAnchor constant:20],
                [e1.leadingAnchor constraintEqualToAnchor:emptyBox.leadingAnchor constant:14],
                [e1.trailingAnchor constraintEqualToAnchor:emptyBox.trailingAnchor constant:-14],
                [e2.topAnchor constraintEqualToAnchor:e1.bottomAnchor constant:8],
                [e2.leadingAnchor constraintEqualToAnchor:emptyBox.leadingAnchor constant:14],
                [e2.trailingAnchor constraintEqualToAnchor:emptyBox.trailingAnchor constant:-14],
                [e2.bottomAnchor constraintEqualToAnchor:emptyBox.bottomAnchor constant:-20]
            ]];
            [self.listStack addArrangedSubview:emptyBox];
        }
        for (NSDictionary *r in gCoopRooms) {
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = idleBg;
            row.layer.cornerRadius = 10;
            row.layer.borderWidth = 1;
            row.layer.borderColor = borderCol.CGColor;

            NSString *title = [r[@"title"] isKindOfClass:[NSString class]] ? r[@"title"] : @"Open Room";
            NSString *mode = [r[@"mode"] isKindOfClass:[NSString class]] ? r[@"mode"] : @"Co-op";
            NSString *host = [r[@"host"] isKindOfClass:[NSString class]] ? r[@"host"] : @"Unknown";
            NSInteger players = [r[@"players"] respondsToSelector:@selector(integerValue)] ? [r[@"players"] integerValue] : 1;
            NSInteger maxP = [r[@"max_players"] respondsToSelector:@selector(integerValue)] ? [r[@"max_players"] integerValue] : 4;
            NSInteger age = [r[@"age_sec"] respondsToSelector:@selector(integerValue)] ? [r[@"age_sec"] integerValue] : 0;

            UILabel *lbl = [[UILabel alloc] init];
            lbl.numberOfLines = 0;
            lbl.translatesAutoresizingMaskIntoConstraints = NO;
            lbl.textColor = UIColor.whiteColor;
            lbl.font = [UIFont systemFontOfSize:12];
            lbl.text = [NSString stringWithFormat:JSTR(@"[%@] %@\nホスト: %@  •  %ld/%ld 人  •  %ld秒前", @"[%@] %@\nHost: %@  •  %ld/%ld players  •  %lds ago"), mode, title, host, (long)players, (long)maxP, (long)age];
            [row addSubview:lbl];
            [NSLayoutConstraint activateConstraints:@[
                [lbl.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
                [lbl.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-9],
                [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:11],
                [lbl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-11]
            ]];
            [self.listStack addArrangedSubview:row];
        }
    } else {
        NSArray<NSDictionary *> *items = (self.boardCat == 0) ? gBoardCoop : ((self.boardCat == 1) ? gBoardTower : gBoardRank);
        for (NSDictionary *o in items) {
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = idleBg;
            row.layer.cornerRadius = 10;
            row.layer.borderWidth = 1.0;
            row.layer.borderColor = borderCol.CGColor;

            NSInteger rank = [o[@"rank"] respondsToSelector:@selector(integerValue)] ? [o[@"rank"] integerValue] : 0;
            NSString *name = [o[@"name"] isKindOfClass:[NSString class]] ? o[@"name"] : @"Player";
            NSString *pid = [o[@"player_id"] respondsToSelector:@selector(description)] ? [o[@"player_id"] description] : @"";
            NSString *label = [o[@"label"] isKindOfClass:[NSString class]] ? o[@"label"] : @"";

            UILabel *rkLbl = [UILabel new];
            rkLbl.translatesAutoresizingMaskIntoConstraints = NO;
            rkLbl.font = [UIFont boldSystemFontOfSize:13];
            rkLbl.textColor = (rank <= 3) ? goldBg : [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
            rkLbl.text = [NSString stringWithFormat:@"#%ld", (long)rank];

            UILabel *nmLbl = [UILabel new];
            nmLbl.translatesAutoresizingMaskIntoConstraints = NO;
            nmLbl.numberOfLines = 2;
            NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:name
                attributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:13], NSForegroundColorAttributeName: UIColor.whiteColor}];
            if (pid.length > 0) {
                [as appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"\n#%@", pid]
                    attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:10.5], NSForegroundColorAttributeName: [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0]}]];
            }
            nmLbl.attributedText = as;

            UILabel *valLbl = [UILabel new];
            valLbl.translatesAutoresizingMaskIntoConstraints = NO;
            valLbl.textAlignment = NSTextAlignmentRight;
            valLbl.font = [UIFont boldSystemFontOfSize:12.5];
            valLbl.textColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0];
            valLbl.text = label;

            [row addSubview:rkLbl]; [row addSubview:nmLbl]; [row addSubview:valLbl];
            [NSLayoutConstraint activateConstraints:@[
                [rkLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
                [rkLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [rkLbl.widthAnchor constraintEqualToConstant:34],
                [nmLbl.leadingAnchor constraintEqualToAnchor:rkLbl.trailingAnchor constant:6],
                [nmLbl.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
                [nmLbl.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-9],
                [valLbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:nmLbl.trailingAnchor constant:8],
                [valLbl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
                [valLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
            ]];
            [self.listStack addArrangedSubview:row];
        }
    }
}
@end

@implementation JumputiCoopHud
+ (void)installInWindow:(UIWindow *)win {
    if (!win || !win.rootViewController || gCoopPill) return;
    if (!gCoopKnownRooms) gCoopKnownRooms = [NSMutableSet new];
    if (!gCoopImgCache) gCoopImgCache = [[NSCache alloc] init];

    CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiCoopPillX"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiCoopPillX"] : 72.0;
    CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiCoopPillY"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiCoopPillY"] : 48.0;

    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.frame = CGRectMake(x, y, 108, 26);
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
    [pill setTitle:JSTR(@"マルチ: 0", @"CO-OP: 0") forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithRed:0.58 green:0.64 blue:0.72 alpha:1.0] forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    pill.layer.cornerRadius = 13;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithRed:0.25 green:0.33 blue:0.44 alpha:0.9].CGColor;
    [pill addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    [win.rootViewController.view addSubview:pill];
    pill.hidden = YES;
    gCoopPill = pill;

    [self refreshRooms];
    gCoopTimer = [NSTimer scheduledTimerWithTimeInterval:10.0 repeats:YES block:^(NSTimer *t) {
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            [self refreshRooms];
        }
    }];
}

+ (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiCoopPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiCoopPillY"];
    }
}

+ (void)updatePillUI {
    if (!gCoopPill) return;
    if (gCoopCount <= 0) gCoopPillUserHidden = NO;
    if (gCoopCount > 0) {
        [gCoopPill setTitle:[NSString stringWithFormat:JSTR(@"マルチ: %ld件", @"CO-OP: %ld OPEN"), (long)gCoopCount] forState:UIControlStateNormal];
        [gCoopPill setTitleColor:[UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0] forState:UIControlStateNormal];
        gCoopPill.layer.borderColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:0.95].CGColor;
        gCoopPill.hidden = gCoopPillUserHidden;
    } else {
        [gCoopPill setTitle:JSTR(@"マルチ: 0", @"CO-OP: 0") forState:UIControlStateNormal];
        [gCoopPill setTitleColor:[UIColor colorWithRed:0.58 green:0.64 blue:0.72 alpha:1.0] forState:UIControlStateNormal];
        gCoopPill.layer.borderColor = [UIColor colorWithRed:0.25 green:0.33 blue:0.44 alpha:0.9].CGColor;
        gCoopPill.hidden = YES;
    }
}

+ (void)showNewRoomBanner:(NSString *)text {
    UIView *root = gLogWindow.rootViewController.view;
    if (!root) return;
    [gCoopBanner removeFromSuperview];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(14, 82, root.bounds.size.width - 28, 34);
    b.backgroundColor = [UIColor colorWithRed:0x10/255.0 green:0x1A/255.0 blue:0x29/255.0 alpha:0.95];
    b.layer.cornerRadius = 10;
    b.layer.borderWidth = 1.2;
    b.layer.borderColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0].CGColor;
    [b setTitle:text forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [b addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:b];
    gCoopBanner = b;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gCoopBanner == b) {
            [b removeFromSuperview];
            gCoopBanner = nil;
        }
    });
}

+ (void)refreshRooms {
    if (gCoopFetchRoomsInFlight) return;
    gCoopFetchRoomsInFlight = YES;
    NSURL *url = [NSURL URLWithString:[EffectiveGameOrigin() stringByAppendingString:@"/online/coop/open"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSMutableArray<NSDictionary *> *parsed = [NSMutableArray new];
        NSInteger count = 0;
        NSString *errMsg = @"";
        if (!err && code >= 200 && code < 300 && data.length > 0) {
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                NSArray *arr = [obj[@"rooms"] isKindOfClass:[NSArray class]] ? obj[@"rooms"] : @[];
                for (id item in arr) {
                    if ([item isKindOfClass:[NSDictionary class]]) [parsed addObject:item];
                }
                count = [obj[@"count"] respondsToSelector:@selector(integerValue)] ? [obj[@"count"] integerValue] : parsed.count;
            }
        } else {
            errMsg = err ? err.localizedDescription : [NSString stringWithFormat:@"HTTP %ld", (long)code];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            gCoopFetchRoomsInFlight = NO;
            gCoopRooms = parsed;
            gCoopCount = count;
            gCoopRoomsErr = errMsg;
            NSMutableArray<NSString *> *newTitles = [NSMutableArray new];
            for (NSDictionary *r in parsed) {
                NSString *rn = [r[@"room_name"] isKindOfClass:[NSString class]] ? r[@"room_name"] : nil;
                if (rn.length > 0 && ![gCoopKnownRooms containsObject:rn]) {
                    [gCoopKnownRooms addObject:rn];
                    if (gCoopInitialPollDone) {
                        NSString *t = [r[@"title"] isKindOfClass:[NSString class]] ? r[@"title"] : @"Open Room";
                        NSString *h = [r[@"host"] isKindOfClass:[NSString class]] ? r[@"host"] : @"Player";
                        [newTitles addObject:[NSString stringWithFormat:@"New Co-op: %@ (%@)", t, h]];
                    }
                }
            }
            gCoopInitialPollDone = YES;
            [self updatePillUI];
            if (newTitles.count > 0 && ![NSUserDefaults.standardUserDefaults boolForKey:@"JumputiCoopMuteAlerts"]) {
                [self showNewRoomBanner:newTitles.firstObject];
            }
            if (gCoopModal) [gCoopModal reloadUI];
        });
    }] resume];
}

+ (void)refreshLeaderboard {
    if (gCoopFetchBoardInFlight) return;
    gCoopFetchBoardInFlight = YES;
    NSURL *url = [NSURL URLWithString:[EffectiveGameOrigin() stringByAppendingString:@"/online/leaderboard"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSArray *cList = @[], *tList = @[], *rList = @[];
        NSString *errMsg = @"";
        if (!err && code >= 200 && code < 300 && data.length > 0) {
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                if ([obj[@"coop"] isKindOfClass:[NSArray class]]) cList = obj[@"coop"];
                if ([obj[@"tower"] isKindOfClass:[NSArray class]]) tList = obj[@"tower"];
                if ([obj[@"rank"] isKindOfClass:[NSArray class]]) rList = obj[@"rank"];
            }
        } else {
            errMsg = err ? err.localizedDescription : [NSString stringWithFormat:@"HTTP %ld", (long)code];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            gCoopFetchBoardInFlight = NO;
            gBoardCoop = cList;
            gBoardTower = tList;
            gBoardRank = rList;
            gBoardErr = errMsg;
            if (gCoopModal) [gCoopModal reloadUI];
        });
    }] resume];
}

+ (void)openModal {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiCoopModalVC class]]) return;
    JumputiCoopModalVC *modal = [[JumputiCoopModalVC alloc] init];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    gCoopModal = modal;
    [vc presentViewController:modal animated:YES completion:nil];
}
@end


// --- Phase 3: Inventory — Max Upgrade Kit (UpgradeInventoryDialog.java port) ---
@interface JumputiInventoryPreviewVC : UIViewController
@property (nonatomic, strong) NSDictionary *unit;
@property (nonatomic, copy) void (^onPurchased)(void);
@end

@interface JumputiInventoryModalVC : UIViewController <UITextFieldDelegate>
@end

static UIButton *gInvPill = nil;
static __weak JumputiInventoryModalVC *gInvModal = nil;

@interface JumputiInventoryPreviewVC ()
@property (nonatomic, assign) NSInteger selectedTargetCid;
@property (nonatomic, strong) UIView *targetsRow;
@property (nonatomic, strong) UILabel *bodyLbl;
@property (nonatomic, strong) UIButton *buyBtn;
@property (nonatomic, copy) NSString *planHash;
@end

@implementation JumputiInventoryPreviewVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.72];

    CGFloat W = MIN(self.view.bounds.size.width - 32.0, 400.0);
    CGFloat H = MIN(self.view.bounds.size.height - 120.0, 500.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 14;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, W - 76, 24)];
    title.text = [NSString stringWithFormat:JSTR(@"最大強化キット: %@", @"Max Upgrade Kit: %@"), self.unit[@"name"] ?: @""];
    title.textColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    title.font = [UIFont boldSystemFontOfSize:15];
    [card addSubview:title];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(W - 62, 10, 50, 26);
    [closeBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    closeBtn.backgroundColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0];
    closeBtn.layer.cornerRadius = 7;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(14, 36, W - 28, 18)];
    sub.text = [self.unit[@"summary"] isKindOfClass:[NSString class]] ? self.unit[@"summary"] : @"";
    sub.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    sub.font = [UIFont systemFontOfSize:11];
    [card addSubview:sub];

    NSArray *targets = [self.unit[@"targets"] isKindOfClass:[NSArray class]] ? self.unit[@"targets"] : @[];
    if (targets.count > 0) {
        self.selectedTargetCid = [[targets.lastObject objectForKey:@"character_id"] integerValue];
    } else {
        self.selectedTargetCid = [self.unit[@"character_id"] integerValue];
    }

    UIScrollView *tScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(14, 58, W - 28, 32)];
    tScroll.showsHorizontalScrollIndicator = NO;
    [card addSubview:tScroll];
    self.targetsRow = tScroll;

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:CGRectMake(14, 96, W - 28, H - 154)];
    sv.alwaysBounceVertical = YES;
    [card addSubview:sv];

    UILabel *body = [[UILabel alloc] init];
    body.numberOfLines = 0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    body.textColor = UIColor.whiteColor;
    body.font = [UIFont systemFontOfSize:12];
    [sv addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.topAnchor constraintEqualToAnchor:sv.topAnchor],
        [body.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor],
        [body.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor],
        [body.widthAnchor constraintEqualToAnchor:sv.widthAnchor]
    ]];
    self.bodyLbl = body;

    UIButton *buy = [UIButton buttonWithType:UIButtonTypeSystem];
    buy.frame = CGRectMake(14, H - 48, W - 28, 36);
    buy.layer.cornerRadius = 9;
    buy.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    buy.enabled = NO;
    buy.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    [buy setTitle:JSTR(@"計算中...", @"Calculating...") forState:UIControlStateNormal];
    [buy setTitleColor:[UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0] forState:UIControlStateNormal];
    [buy addTarget:self action:@selector(onBuy) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:buy];
    self.buyBtn = buy;

    [self rebuildTargets];
    [self fetchPreview];
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)rebuildTargets {
    UIScrollView *sv = (UIScrollView *)self.targetsRow;
    for (UIView *v in [sv.subviews copy]) [v removeFromSuperview];
    NSArray *targets = [self.unit[@"targets"] isKindOfClass:[NSArray class]] ? self.unit[@"targets"] : @[];
    CGFloat x = 0;
    for (NSDictionary *t in targets) {
        NSInteger cid = [t[@"character_id"] integerValue];
        NSString *lbl = [t[@"label"] isKindOfClass:[NSString class]] ? t[@"label"] : [NSString stringWithFormat:@"%ld", (long)cid];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:lbl forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        CGFloat bw = MAX(68.0, [lbl sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}].width + 18.0);
        b.frame = CGRectMake(x, 2, bw, 26);
        b.layer.cornerRadius = 7;
        BOOL sel = (cid == self.selectedTargetCid);
        b.backgroundColor = sel ? [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]
                                : [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
        [b setTitleColor:(sel ? UIColor.blackColor : UIColor.lightGrayColor) forState:UIControlStateNormal];
        b.tag = cid;
        [b addTarget:self action:@selector(onSelectTarget:) forControlEvents:UIControlEventTouchUpInside];
        [sv addSubview:b];
        x += bw + 6;
    }
    sv.contentSize = CGSizeMake(x, 30);
}

- (void)onSelectTarget:(UIButton *)sender {
    self.selectedTargetCid = sender.tag;
    [self rebuildTargets];
    [self fetchPreview];
}

- (void)fetchPreview {
    NSInteger folderNo = [self.unit[@"folder_unit_no"] integerValue];
    NSInteger targetCid = self.selectedTargetCid;
    self.bodyLbl.text = JSTR(@"必要な強化素材を計算中...", @"Calculating exact upgrade materials...");
    self.bodyLbl.textColor = UIColor.whiteColor;
    self.buyBtn.enabled = NO;
    [self.buyBtn setTitle:JSTR(@"計算中...", @"Calculating...") forState:UIControlStateNormal];
    self.buyBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    [self.buyBtn setTitleColor:[UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0] forState:UIControlStateNormal];

    [JumputiInventoryHud postToolAction:@"upgrade_preview"
                                 values:@{@"folder_unit_no": @(folderNo), @"target_character_id": @(targetCid)}
                                   opId:nil
                             completion:^(NSDictionary *prev, NSString *errMsg) {
        if (targetCid != self.selectedTargetCid) return;
        if (errMsg) {
            self.bodyLbl.text = [NSString stringWithFormat:JSTR(@"プレビュー取得失敗: %@", @"Preview failed: %@"), errMsg];
            self.bodyLbl.textColor = [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
            [self.buyBtn setTitle:JSTR(@"利用不可", @"Unavailable") forState:UIControlStateNormal];
            return;
        }
        if (![prev[@"supported"] boolValue]) {
            self.bodyLbl.text = [prev[@"reason"] isKindOfClass:[NSString class]] ? prev[@"reason"] : JSTR(@"このキャラには対応していません。", @"Not supported for this unit.");
            self.bodyLbl.textColor = [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
            [self.buyBtn setTitle:JSTR(@"利用不可", @"Unavailable") forState:UIControlStateNormal];
            return;
        }
        NSMutableString *sb = [NSMutableString string];
        [sb appendFormat:JSTR(@"区分: %@  •  必要ルビー: %@\n", @"Tier: %@  •  Cost: %@ Rubies\n"), prev[@"unit_type"] ?: @"", prev[@"cost"] ?: @0];
        [sb appendFormat:JSTR(@"残り使用回数: %@ (次の解放: Rank %@)\n\n", @"Uses available: %@ (Next unlock: Rank %@)\n\n"), prev[@"available_uses"] ?: @0, prev[@"next_unlock_rank"] ?: @0];
        NSArray *tlist = [prev[@"targets"] isKindOfClass:[NSArray class]] ? prev[@"targets"] : nil;
        if (tlist.count > 0) {
            [sb appendString:JSTR(@"対象となる残りの強化:\n", @"Covers remaining upgrades:\n")];
            for (id t in tlist) [sb appendFormat:@"• %@\n", t];
            [sb appendString:@"\n"];
        }
        [sb appendString:JSTR(@"ギフトボックスに送られる素材:\n", @"Materials sent to Gift Box:\n")];
        NSArray *mats = [prev[@"materials"] isKindOfClass:[NSArray class]] ? prev[@"materials"] : nil;
        for (NSDictionary *m in mats) {
            if ([m isKindOfClass:[NSDictionary class]]) {
                [sb appendFormat:@"  - %@ x%@\n", m[@"name"] ?: @"", m[@"count"] ?: @0];
            }
        }
        self.bodyLbl.text = sb;
        self.planHash = [prev[@"plan_hash"] isKindOfClass:[NSString class]] ? prev[@"plan_hash"] : @"";

        if ([prev[@"purchasable"] boolValue]) {
            self.buyBtn.enabled = YES;
            self.buyBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
            [self.buyBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
            [self.buyBtn setTitle:[NSString stringWithFormat:JSTR(@"キットを購入 (%@ R)", @"Buy Kit (%@ R)"), prev[@"cost"] ?: @0] forState:UIControlStateNormal];
        } else {
            NSString *reason = [prev[@"reason"] isKindOfClass:[NSString class]] ? prev[@"reason"] : @"";
            if (reason.length == 0 && ![prev[@"affordable"] boolValue]) reason = JSTR(@"ルビーが不足しています。", @"Not enough Rubies.");
            [self.buyBtn setTitle:(reason.length > 0 ? reason : JSTR(@"利用不可", @"Unavailable")) forState:UIControlStateNormal];
        }
    }];
}

- (void)onBuy {
    self.buyBtn.enabled = NO;
    [self.buyBtn setTitle:JSTR(@"購入中...", @"Purchasing...") forState:UIControlStateNormal];
    NSInteger folderNo = [self.unit[@"folder_unit_no"] integerValue];
    NSString *opId = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    [JumputiInventoryHud postToolAction:@"upgrade_purchase"
                                 values:@{@"folder_unit_no": @(folderNo), @"target_character_id": @(self.selectedTargetCid), @"plan_hash": self.planHash ?: @""}
                                   opId:opId
                             completion:^(NSDictionary *res, NSString *errMsg) {
        if (errMsg) {
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"購入失敗", @"Purchase Failed") message:errMsg preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:ac animated:YES completion:nil];
            self.buyBtn.enabled = YES;
            [self.buyBtn setTitle:JSTR(@"再試行", @"Retry Purchase") forState:UIControlStateNormal];
            return;
        }
        NSString *msg = [res[@"message"] isKindOfClass:[NSString class]] ? res[@"message"] : JSTR(@"購入しました！ギフトボックスを確認してください。", @"Purchased! Check your Gift Box.");
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"購入完了", @"Success") message:msg preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self dismissViewControllerAnimated:YES completion:^{
                if (self.onPurchased) self.onPurchased();
            }];
        }]];
        [self presentViewController:ac animated:YES completion:nil];
    }];
}
@end

@interface JumputiInventoryModalVC ()
@property (nonatomic, copy) NSString *elemFilter;
@property (nonatomic, copy) NSString *tierFilter;
@property (nonatomic, assign) NSInteger sortMode; // 0 = Favs, 1 = No, 2 = Level
@property (nonatomic, assign) BOOL guideHidden;
@property (nonatomic, strong) NSArray<NSDictionary *> *units;
@property (nonatomic, strong) UILabel *statRubies;
@property (nonatomic, strong) UILabel *statCoins;
@property (nonatomic, strong) UILabel *stat5Star;
@property (nonatomic, strong) UIButton *guideToggleBtn;
@property (nonatomic, strong) UIView *guideBox;
@property (nonatomic, strong) UILabel *rankLbl;
@property (nonatomic, strong) UILabel *guideBodyLbl;
@property (nonatomic, strong) UITextField *searchField;
@property (nonatomic, strong) UIButton *sortBtn;
@property (nonatomic, strong) UIScrollView *elemScroll;
@property (nonatomic, strong) UIScrollView *tierScroll;
@property (nonatomic, strong) UILabel *countLbl;
@property (nonatomic, strong) UIScrollView *listScroll;
@property (nonatomic, strong) UIStackView *listStack;
@property (nonatomic, strong) UIView *cardView;
@end

@implementation JumputiInventoryModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    self.elemFilter = @"";
    self.tierFilter = @"";
    self.sortMode = 0;
    self.guideHidden = NO;

    CGFloat W = MIN(self.view.bounds.size.width - 20.0, 440.0);
    CGFloat H = MIN(self.view.bounds.size.height - 64.0, 720.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];
    self.cardView = card;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, W - 160, 40)];
    title.numberOfLines = 2;
    title.text = JSTR(@"所持一覧 — 最大強化キット", @"Inventory — Max\nUpgrade Kit");
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:16.5];
    [card addSubview:title];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(14, 54, W - 28, 28)];
    sub.numberOfLines = 2;
    sub.text = JSTR(@"属性・区分で絞り込み、またはキャラ名・番号で検索", @"Choose an element, tier, or search an owned unit.");
    sub.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    sub.font = [UIFont systemFontOfSize:11.5];
    [card addSubview:sub];

    UIButton *guideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    guideBtn.frame = CGRectMake(W - 150, 14, 78, 30);
    [guideBtn setTitle:JSTR(@"説明を隠す", @"Hide Guide") forState:UIControlStateNormal];
    [guideBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    guideBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    guideBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    guideBtn.layer.cornerRadius = 8;
    guideBtn.layer.borderWidth = 1;
    guideBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [guideBtn addTarget:self action:@selector(onToggleGuide) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:guideBtn];
    self.guideToggleBtn = guideBtn;

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(W - 66, 14, 52, 30);
    [closeBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    closeBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    closeBtn.layer.cornerRadius = 8;
    closeBtn.layer.borderWidth = 1;
    closeBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UIView *stats = [[UIView alloc] initWithFrame:CGRectMake(14, 86, W - 28, 46)];
    stats.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    stats.layer.cornerRadius = 10;
    stats.layer.borderWidth = 1;
    stats.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [card addSubview:stats];

    CGFloat colW = (W - 44) / 3.0;
    self.statRubies = [self makeStatIn:stats x:8 w:colW label:JSTR(@"ルビー", @"Rubies") color:[UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]];
    self.statCoins = [self makeStatIn:stats x:8 + colW w:colW label:JSTR(@"コイン", @"Coins") color:UIColor.whiteColor];
    self.stat5Star = [self makeStatIn:stats x:8 + colW * 2 w:colW label:JSTR(@"所持 ★5", @"Owned 5★") color:[UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0]];

    UIView *gBox = [[UIView alloc] initWithFrame:CGRectMake(14, 138, W - 28, 128)];
    gBox.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    gBox.layer.cornerRadius = 10;
    gBox.layer.borderWidth = 1;
    gBox.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [card addSubview:gBox];
    self.guideBox = gBox;

    UILabel *rk = [[UILabel alloc] initWithFrame:CGRectMake(10, 8, W - 48, 30)];
    rk.numberOfLines = 2;
    rk.text = JSTR(@"所持一覧を読み込み中...", @"Loading inventory...");
    rk.textColor = [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
    rk.font = [UIFont boldSystemFontOfSize:11.5];
    [gBox addSubview:rk];
    self.rankLbl = rk;

    UILabel *gBody = [[UILabel alloc] initWithFrame:CGRectMake(10, 40, W - 48, 82)];
    gBody.numberOfLines = 0;
    gBody.text = JSTR(@"Rank 1で1回、以降30ランクごと(31, 61, 91...)に1回解放。未使用分は蓄積されます。\n伝説: 20,000ルビー · 無双: 15,000ルビー · 限定/季節: 10,000ルビー · その他: 7,000ルビー\n所持キャラ1体の残り強化に必要な素材・コイン・同名キャラ等をギフトへ送付します。\nギフト受取後、通常の強化画面から強化を行ってください。", @"Earn 1 use at Rank 1, then 1 more every 30 ranks: 31, 61, 91... Unused uses stay banked.\nDensetsu: 20,000 Rubies · Musou: 15,000 Rubies · Limited/Seasonal: 10,000 Rubies · Other units: 7,000 Rubies.\nMaterials for one owned unit's remaining upgrades. Includes required Coins and character copies where needed.\nUpgrades are applied normally after you claim the gifts.");
    gBody.textColor = [UIColor colorWithRed:0xCB/255.0 green:0xD5/255.0 blue:0xE1/255.0 alpha:1.0];
    gBody.font = [UIFont systemFontOfSize:10.0];
    [gBox addSubview:gBody];
    self.guideBodyLbl = gBody;

    UIScrollView *es = [[UIScrollView alloc] init];
    es.showsHorizontalScrollIndicator = NO;
    [card addSubview:es];
    self.elemScroll = es;

    UIScrollView *ts = [[UIScrollView alloc] init];
    ts.showsHorizontalScrollIndicator = NO;
    [card addSubview:ts];
    self.tierScroll = ts;

    UITextField *tf = [[UITextField alloc] init];
    tf.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    tf.textColor = UIColor.whiteColor;
    tf.font = [UIFont systemFontOfSize:12];
    tf.layer.cornerRadius = 8;
    tf.layer.borderWidth = 1;
    tf.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 32)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:JSTR(@"キャラ名・スキル・区分・No.で検索...", @"Search name, skill, tier, #no...") attributes:@{NSForegroundColorAttributeName: [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0]}];
    tf.returnKeyType = UIReturnKeyDone;
    tf.delegate = self;
    [tf addTarget:self action:@selector(onSearchChanged) forControlEvents:UIControlEventEditingChanged];
    [card addSubview:tf];
    self.searchField = tf;

    UIButton *sBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    sBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    [sBtn setTitle:JSTR(@"並び: ★お気に入り", @"Sort: ★ Favs") forState:UIControlStateNormal];
    [sBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    sBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    sBtn.layer.cornerRadius = 8;
    [sBtn addTarget:self action:@selector(onSortTap) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:sBtn];
    self.sortBtn = sBtn;

    UILabel *cLbl = [[UILabel alloc] init];
    cLbl.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    cLbl.font = [UIFont systemFontOfSize:11];
    [card addSubview:cLbl];
    self.countLbl = cLbl;

    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.alwaysBounceVertical = YES;
    [card addSubview:sv];
    self.listScroll = sv;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 7;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sv addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:sv.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:sv.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:sv.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:sv.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:sv.widthAnchor]
    ]];
    self.listStack = stack;

    UILabel *ftrLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, H - 38, W - 28, 30)];
    ftrLbl.numberOfLines = 2;
    ftrLbl.text = JSTR(@"ギフトボックスに送付されます。素材を使用するまでキャラは強化されません。(再起動不要)", @"Delivered to your Gift Box. The selected unit stays unchanged until you use the materials. Normal upgrade requirements still apply. (No game restart needed!)");
    ftrLbl.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    ftrLbl.font = [UIFont systemFontOfSize:9.5];
    [card addSubview:ftrLbl];

    [self layoutControls];
    [self rebuildFilterPills];
    [self loadInfo];
}

- (void)layoutControls {
    CGFloat W = self.cardView.bounds.size.width;
    CGFloat H = self.cardView.bounds.size.height;
    self.guideBox.hidden = self.guideHidden;
    [self.guideToggleBtn setTitle:(self.guideHidden ? JSTR(@"説明を表示", @"Show Guide") : JSTR(@"説明を隠す", @"Hide Guide")) forState:UIControlStateNormal];
    CGFloat y = self.guideHidden ? 138.0 : 272.0;
    self.elemScroll.frame = CGRectMake(14, y, W - 28, 28); y += 32;
    self.tierScroll.frame = CGRectMake(14, y, W - 28, 28); y += 34;
    self.searchField.frame = CGRectMake(14, y, W - 126, 32);
    self.sortBtn.frame = CGRectMake(W - 106, y, 92, 32); y += 38;
    self.countLbl.frame = CGRectMake(14, y, W - 28, 16); y += 20;
    self.listScroll.frame = CGRectMake(14, y, W - 28, MAX(80.0, H - y - 42));
}

- (void)onToggleGuide {
    self.guideHidden = !self.guideHidden;
    [self layoutControls];
}

- (void)onSortTap {
    self.sortMode = (self.sortMode + 1) % 3;
    NSArray *lbls = JumputiIsJapaneseMode()
        ? @[@"並び: ★お気に入り", @"並び: No.", @"並び: Lv"]
        : @[@"Sort: ★ Favs", @"Sort: No.", @"Sort: Level"];
    [self.sortBtn setTitle:lbls[self.sortMode] forState:UIControlStateNormal];
    [self renderList];
}

- (UILabel *)makeStatIn:(UIView *)parent x:(CGFloat)x w:(CGFloat)w label:(NSString *)lbl color:(UIColor *)c {
    UILabel *top = [[UILabel alloc] initWithFrame:CGRectMake(x, 5, w, 14)];
    top.text = lbl;
    top.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    top.font = [UIFont systemFontOfSize:10];
    [parent addSubview:top];

    UILabel *val = [[UILabel alloc] initWithFrame:CGRectMake(x, 20, w, 18)];
    val.text = @"—";
    val.textColor = c;
    val.font = [UIFont boldSystemFontOfSize:13];
    [parent addSubview:val];
    return val;
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }
- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onSearchChanged { [self renderList]; }

- (void)rebuildFilterPills {
    NSArray *elemKeys = @[@"", @"red", @"blue", @"green", @"yellow"];
    NSArray *elemLabels = JumputiIsJapaneseMode() ? @[@"全て", @"赤", @"青", @"緑", @"黄"] : @[@"All", @"Red", @"Blue", @"Green", @"Yellow"];
    for (UIView *v in [self.elemScroll.subviews copy]) [v removeFromSuperview];
    CGFloat x = 0;
    for (NSInteger i = 0; i < elemKeys.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:elemLabels[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        CGFloat bw = MAX(52.0, [elemLabels[i] sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}].width + 18.0);
        b.frame = CGRectMake(x, 1, bw, 25);
        b.layer.cornerRadius = 7;
        BOOL sel = [self.elemFilter isEqualToString:elemKeys[i]];
        b.backgroundColor = sel ? [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]
                                : [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
        [b setTitleColor:(sel ? UIColor.blackColor : UIColor.lightGrayColor) forState:UIControlStateNormal];
        b.tag = i;
        [b addTarget:self action:@selector(onElemTap:) forControlEvents:UIControlEventTouchUpInside];
        [self.elemScroll addSubview:b];
        x += bw + 6;
    }
    self.elemScroll.contentSize = CGSizeMake(x, 28);

    NSArray *tierKeys = @[@"", @"Densetsu", @"Musou", @"Seasonal", @"Limited", @"Standard", @"Event"];
    NSArray *tierLabels = JumputiIsJapaneseMode()
        ? @[@"全区分", @"伝説", @"無双", @"季節", @"限定", @"恒常", @"イベント"]
        : @[@"All Tiers", @"Densetsu", @"Musou", @"Seasonal", @"Limited", @"Standard", @"Event"];
    for (UIView *v in [self.tierScroll.subviews copy]) [v removeFromSuperview];
    x = 0;
    for (NSInteger i = 0; i < tierKeys.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:tierLabels[i] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        CGFloat bw = MAX(56.0, [tierLabels[i] sizeWithAttributes:@{NSFontAttributeName: b.titleLabel.font}].width + 18.0);
        b.frame = CGRectMake(x, 1, bw, 25);
        b.layer.cornerRadius = 7;
        BOOL sel = [self.tierFilter isEqualToString:tierKeys[i]];
        b.backgroundColor = sel ? [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0]
                                : [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
        [b setTitleColor:(sel ? UIColor.blackColor : UIColor.lightGrayColor) forState:UIControlStateNormal];
        b.tag = i;
        [b addTarget:self action:@selector(onTierTap:) forControlEvents:UIControlEventTouchUpInside];
        [self.tierScroll addSubview:b];
        x += bw + 6;
    }
    self.tierScroll.contentSize = CGSizeMake(x, 28);
}

- (void)onElemTap:(UIButton *)sender {
    NSArray *elemKeys = @[@"", @"red", @"blue", @"green", @"yellow"];
    self.elemFilter = elemKeys[sender.tag];
    [self rebuildFilterPills];
    [self renderList];
}

- (void)onTierTap:(UIButton *)sender {
    NSArray *tierKeys = @[@"", @"Densetsu", @"Musou", @"Seasonal", @"Limited", @"Standard", @"Event"];
    self.tierFilter = tierKeys[sender.tag];
    [self rebuildFilterPills];
    [self renderList];
}

- (void)loadInfo {
    self.rankLbl.text = JSTR(@"所持一覧を読み込み中...", @"Loading inventory...");
    self.rankLbl.textColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    [JumputiInventoryHud postToolAction:@"upgrade_info" values:@{} opId:nil completion:^(NSDictionary *info, NSString *errMsg) {
        if (errMsg) {
            self.rankLbl.text = [NSString stringWithFormat:@"Error: %@", errMsg];
            self.rankLbl.textColor = [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
            return;
        }
        self.units = [info[@"units"] isKindOfClass:[NSArray class]] ? info[@"units"] : @[];
        NSNumberFormatter *nf = [[NSNumberFormatter alloc] init];
        nf.numberStyle = NSNumberFormatterDecimalStyle;
        self.statRubies.text = [nf stringFromNumber:(info[@"rubies"] ?: @0)];
        self.statCoins.text = [nf stringFromNumber:(info[@"coins"] ?: @0)];
        self.stat5Star.text = [nf stringFromNumber:(info[@"five_star_units"] ?: @0)];
        NSInteger avail = [info[@"available_uses"] integerValue];
        self.rankLbl.text = [NSString stringWithFormat:JSTR(@"Rank %@ · 残り回数: %ld · 次回解放: Rank %@", @"Rank %@ · Upgrade uses available: %ld · Next use at Rank %@"),
            info[@"rank"] ?: @0, (long)avail, info[@"next_unlock_rank"] ?: @0];
        self.rankLbl.textColor = avail > 0
            ? [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0]
            : [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
        [self renderList];
    }];
}

- (void)renderList {
    for (UIView *v in [self.listStack.arrangedSubviews copy]) {
        [self.listStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    NSString *q = [self.searchField.text ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    NSMutableArray<NSNumber *> *matches = [NSMutableArray new];
    for (NSInteger idx = 0; idx < self.units.count; idx++) {
        NSDictionary *u = self.units[idx];
        if (![u isKindOfClass:[NSDictionary class]]) continue;
        NSString *col = [u[@"color"] isKindOfClass:[NSString class]] ? u[@"color"] : @"";
        NSString *tier = [u[@"tier"] isKindOfClass:[NSString class]] ? u[@"tier"]
                       : ([u[@"unit_type"] isKindOfClass:[NSString class]] ? u[@"unit_type"] : @"");
        NSString *name = [u[@"name"] isKindOfClass:[NSString class]] ? u[@"name"] : @"";
        NSString *sum = [u[@"summary"] isKindOfClass:[NSString class]] ? u[@"summary"] : @"";
        if (self.elemFilter.length > 0 && ![col.lowercaseString isEqualToString:self.elemFilter]) continue;
        if (self.tierFilter.length > 0 && ![tier.lowercaseString isEqualToString:self.tierFilter.lowercaseString]) continue;
        if (q.length > 0 && ![name.lowercaseString containsString:q] && ![sum.lowercaseString containsString:q]) continue;
        [matches addObject:@(idx)];
    }
    auto unitFav = ^BOOL(NSDictionary *u) {
        return ([u[@"favorite"] respondsToSelector:@selector(boolValue)] && [u[@"favorite"] boolValue]) ||
               ([u[@"is_favorite"] respondsToSelector:@selector(boolValue)] && [u[@"is_favorite"] boolValue]);
    };
    auto unitNo = ^NSInteger(NSDictionary *u) {
        if ([u[@"folder_unit_no"] respondsToSelector:@selector(integerValue)]) return [u[@"folder_unit_no"] integerValue];
        if ([u[@"unit_no"] respondsToSelector:@selector(integerValue)]) return [u[@"unit_no"] integerValue];
        NSString *sum = [u[@"summary"] isKindOfClass:[NSString class]] ? u[@"summary"] : @"";
        NSRange r = [sum rangeOfString:@"#"];
        if (r.location != NSNotFound) return [[sum substringFromIndex:r.location + 1] integerValue];
        return 0;
    };
    auto unitLv = ^NSInteger(NSDictionary *u) {
        if ([u[@"level"] respondsToSelector:@selector(integerValue)]) return [u[@"level"] integerValue];
        if ([u[@"character_level"] respondsToSelector:@selector(integerValue)]) return [u[@"character_level"] integerValue];
        NSString *sum = [u[@"summary"] isKindOfClass:[NSString class]] ? u[@"summary"] : @"";
        NSRange r = [sum rangeOfString:@"Lv. "];
        if (r.location != NSNotFound) return [[sum substringFromIndex:r.location + 4] integerValue];
        return 0;
    };
    NSInteger mode = self.sortMode;
    NSArray<NSDictionary *> *units = self.units;
    [matches sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        NSDictionary *ua = units[a.integerValue];
        NSDictionary *ub = units[b.integerValue];
        if (mode == 0) { // ★ Favs
            BOOL fa = unitFav(ua), fb = unitFav(ub);
            if (fa != fb) return fa ? NSOrderedAscending : NSOrderedDescending;
        } else if (mode == 2) { // Level (highest first)
            NSInteger la = unitLv(ua), lb = unitLv(ub);
            if (la != lb) return (la > lb) ? NSOrderedAscending : NSOrderedDescending;
        }
        NSInteger na = unitNo(ua), nb = unitNo(ub);
        if (na != nb) return (na < nb) ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    NSInteger shown = MIN((NSInteger)matches.count, 120);
    self.countLbl.text = [NSString stringWithFormat:@"Showing %ld of %lu matching units (%lu total owned)",
        (long)shown, (unsigned long)matches.count, (unsigned long)self.units.count];
    NSNumberFormatter *nf = [[NSNumberFormatter alloc] init];
    nf.numberStyle = NSNumberFormatterDecimalStyle;

    for (NSInteger m = 0; m < shown; m++) {
        NSInteger idx = matches[m].integerValue;
        NSDictionary *u = self.units[idx];
        NSString *col = [u[@"color"] isKindOfClass:[NSString class]] ? u[@"color"] : @"";
        NSString *tier = [u[@"tier"] isKindOfClass:[NSString class]] ? u[@"tier"]
                       : ([u[@"unit_type"] isKindOfClass:[NSString class]] ? u[@"unit_type"] : @"");
        NSString *name = [u[@"name"] isKindOfClass:[NSString class]] ? u[@"name"] : @"";
        NSString *sum = [u[@"summary"] isKindOfClass:[NSString class]] ? u[@"summary"] : @"";
        NSInteger cost = [u[@"cost"] respondsToSelector:@selector(integerValue)] ? [u[@"cost"] integerValue]
                       : ([u[@"ruby_cost"] respondsToSelector:@selector(integerValue)] ? [u[@"ruby_cost"] integerValue] : 0);
        if (cost <= 0) {
            NSString *tl = tier.lowercaseString;
            if ([tl isEqualToString:@"densetsu"]) cost = 20000;
            else if ([tl isEqualToString:@"musou"]) cost = 15000;
            else if ([tl isEqualToString:@"seasonal"] || [tl isEqualToString:@"limited"]) cost = 10000;
            else cost = 7000;
        }
        BOOL isFav = [u[@"favorite"] boolValue];

        UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
        row.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
        row.layer.cornerRadius = 10;
        row.layer.borderWidth = 1;
        row.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
        row.tag = idx;
        [row addTarget:self action:@selector(onTapUnit:) forControlEvents:UIControlEventTouchUpInside];

        UILabel *lbl = [[UILabel alloc] init];
        lbl.numberOfLines = 3;
        lbl.userInteractionEnabled = NO;
        lbl.translatesAutoresizingMaskIntoConstraints = NO;
        NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
        if (isFav) {
            [as appendAttributedString:[[NSAttributedString alloc] initWithString:@"★ "
                attributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:13], NSForegroundColorAttributeName: [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]}]];
        }
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:name
            attributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:13], NSForegroundColorAttributeName: UIColor.whiteColor}]];
        if (col.length > 0) {
            UIColor *cCol = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
            if ([col.lowercaseString isEqualToString:@"red"]) cCol = [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0];
            else if ([col.lowercaseString isEqualToString:@"green"]) cCol = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0];
            else if ([col.lowercaseString isEqualToString:@"yellow"]) cCol = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
            [as appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" [%@]", col.uppercaseString]
                attributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:12], NSForegroundColorAttributeName: cCol}]];
        }
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"\n[%@] — %@", tier, sum]
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:10.5], NSForegroundColorAttributeName: [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0]}]];
        lbl.attributedText = as;

        UILabel *pricePill = [UILabel new];
        pricePill.translatesAutoresizingMaskIntoConstraints = NO;
        pricePill.userInteractionEnabled = NO;
        pricePill.textAlignment = NSTextAlignmentCenter;
        pricePill.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
        pricePill.textColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0];
        pricePill.font = [UIFont boldSystemFontOfSize:11.5];
        pricePill.layer.cornerRadius = 8;
        pricePill.layer.masksToBounds = YES;
        pricePill.text = [NSString stringWithFormat:@"%@ R", [nf stringFromNumber:@(cost)]];

        [row addSubview:lbl]; [row addSubview:pricePill];
        [NSLayoutConstraint activateConstraints:@[
            [lbl.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
            [lbl.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-9],
            [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:10],
            [lbl.trailingAnchor constraintEqualToAnchor:pricePill.leadingAnchor constant:-8],
            [pricePill.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-10],
            [pricePill.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [pricePill.widthAnchor constraintEqualToConstant:72],
            [pricePill.heightAnchor constraintEqualToConstant:30]
        ]];
        [self.listStack addArrangedSubview:row];
    }
}

- (void)onTapUnit:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= self.units.count) return;
    JumputiInventoryPreviewVC *pv = [[JumputiInventoryPreviewVC alloc] init];
    pv.unit = self.units[sender.tag];
    pv.modalPresentationStyle = UIModalPresentationOverFullScreen;
    pv.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    __weak typeof(self) weakSelf = self;
    pv.onPurchased = ^{ [weakSelf loadInfo]; };
    [self presentViewController:pv animated:YES completion:nil];
}
@end

@implementation JumputiInventoryHud
+ (void)installInWindow:(UIWindow *)win {
    if (!win || !win.rootViewController || gInvPill) return;
    CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiInvPillX"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiInvPillX"] : 166.0;
    CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiInvPillY"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiInvPillY"] : 48.0;

    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.frame = CGRectMake(x, y, 74, 26);
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
    [pill setTitle:@"Inventory" forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0] forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    pill.layer.cornerRadius = 13;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:0.85].CGColor;
    [pill addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    [win.rootViewController.view addSubview:pill];
    pill.hidden = YES;
    gInvPill = pill;
}

+ (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiInvPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiInvPillY"];
    }
}

+ (void)postToolAction:(NSString *)action values:(NSDictionary *)values opId:(NSString *)opId completion:(void (^)(NSDictionary *resp, NSString *errMsg))completion {
    if (gAccessToken.length == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, @"Please finish logging into the game first.");
        });
        return;
    }
    NSURL *url = [NSURL URLWithString:[EffectiveGameOrigin() stringByAppendingString:@"/phone/tools/request"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"0000000000000000000000000000000000000000000000000000000000000000" forHTTPHeaderField:@"X-Jumputi-Device-Session"];
    [req setValue:gAccessToken forHTTPHeaderField:@"X-Jumputi-Access-Token"];
    NSDictionary *payload = @{
        @"action": [@"private/collection/" stringByAppendingString:action ?: @""],
        @"values": values ?: @{},
        @"operation_id": opId ?: [NSNull null]
    };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSDictionary *obj = (data.length > 0) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *errMsg = nil;
        if (err) {
            errMsg = err.localizedDescription;
        } else if (code == 401 || [obj[@"error"] isEqual:@"ACCESS_TOKEN_REQUIRED"] || [obj[@"error"] isEqual:@"INVALID_SESSION"]) {
            errMsg = @"Please log into the game first, then reopen Inventory.";
        } else if (code >= 400 || obj[@"error"]) {
            errMsg = [obj[@"message"] isKindOfClass:[NSString class]] ? obj[@"message"]
                   : ([obj[@"error"] isKindOfClass:[NSString class]] ? obj[@"error"] : [NSString stringWithFormat:@"HTTP %ld", (long)code]);
        } else if (![obj isKindOfClass:[NSDictionary class]]) {
            errMsg = @"Invalid server response";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(errMsg ? nil : obj, errMsg);
        });
    }] resume];
}

+ (void)openModal {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiInventoryModalVC class]]) return;
    JumputiInventoryModalVC *modal = [[JumputiInventoryModalVC alloc] init];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    gInvModal = modal;
    [vc presentViewController:modal animated:YES completion:nil];
}
@end

// --- In-Game Full Asset Pack Downloader (Option A) ---

static UIButton *gAssetsPill = nil;
static BOOL gAssetsDownloading = NO;
static BOOL gAssetsDidDownloadNewPack = NO;
static BOOL gAssetsCancelRequested = NO;
static NSString *gAssetsStatusText = @"Tap Download All to cache all ~3.3 GB of game assets locally.";
static float gAssetsOverallProgress = 0.0f;
static NSArray<NSDictionary *> *gAssetsManifestPacks = nil;
static NSInteger gAssetsCurrentIdx = 0;

@interface JumputiAssetsModalVC : UIViewController
@end

static __weak JumputiAssetsModalVC *gAssetsModal = nil;

@interface JumputiAssetsModalVC ()
@property (nonatomic, strong) UILabel *summaryLbl;
@property (nonatomic, strong) UILabel *statusLbl;
@property (nonatomic, strong) UIProgressView *progressBar;
@property (nonatomic, strong) UIButton *actionBtn;
@property (nonatomic, strong) UITextView *packsView;
@end

@interface JumputiAssetsDownloader : NSObject <NSURLSessionDownloadDelegate>
+ (instancetype)shared;
- (void)fetchManifestWithCompletion:(void (^)(void))done;
- (void)startDownloadAll;
- (void)stopDownload;
@end

@implementation JumputiAssetsDownloader {
    NSURLSession *_dlSession;
    NSURLSessionDownloadTask *_curTask;
    NSDictionary *_curPack;
    void (^_onUpdate)(void);
}

+ (instancetype)shared {
    static JumputiAssetsDownloader *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[JumputiAssetsDownloader alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 30.0;
        cfg.timeoutIntervalForResource = 900.0;
        _dlSession = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    }
    return self;
}

+ (NSDictionary *)donePacksDict {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"JumputiAssetPacksDone"];
    return d ?: @{};
}

+ (void)markPackDone:(NSString *)name bytes:(NSNumber *)bytes {
    if (!name) return;
    NSMutableDictionary *d = [[self donePacksDict] mutableCopy];
    d[name] = bytes ?: @1;
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"JumputiAssetPacksDone"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

+ (void)refreshPillAndModal {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *done = [self donePacksDict];
        NSUInteger total = gAssetsManifestPacks.count;
        NSUInteger doneCount = 0;
        for (NSDictionary *p in gAssetsManifestPacks) {
            if (done[p[@"name"]]) doneCount++;
        }
        if (gAssetsPill) {
            if (gAssetsDownloading) {
                [gAssetsPill setTitle:[NSString stringWithFormat:@"DL %d%%", (int)(gAssetsOverallProgress * 100)] forState:UIControlStateNormal];
                [gAssetsPill setTitleColor:[UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0] forState:UIControlStateNormal];
            } else if (total > 0 && doneCount == total) {
                [gAssetsPill setTitle:@"Assets ✓" forState:UIControlStateNormal];
                [gAssetsPill setTitleColor:[UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0] forState:UIControlStateNormal];
            } else {
                [gAssetsPill setTitle:@"Assets" forState:UIControlStateNormal];
                [gAssetsPill setTitleColor:[UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0] forState:UIControlStateNormal];
            }
        }
        if (gAssetsModal) {
            [gAssetsModal performSelector:@selector(refreshUI)];
        }
    });
}

- (void)fetchManifestWithCompletion:(void (^)(void))done {
    NSURL *url = [NSURL URLWithString:@"https://jumputien.com/cdn/assets/ios_packs/manifest.json"];
    NSURLSessionDataTask *t = [_dlSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!err && data.length > 0) {
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *packs = obj[@"packs"];
            if ([packs isKindOfClass:[NSArray class]]) {
                gAssetsManifestPacks = packs;
            }
        }
        [JumputiAssetsDownloader refreshPillAndModal];
        if (done) dispatch_async(dispatch_get_main_queue(), done);
    }];
    [t resume];
}

- (void)startDownloadAll {
    if (gAssetsDownloading) return;
    gAssetsCancelRequested = NO;
    gAssetsDownloading = YES;
    gAssetsDidDownloadNewPack = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    });
    if (!gAssetsManifestPacks || gAssetsManifestPacks.count == 0) {
        gAssetsStatusText = @"Fetching asset pack manifest...";
        [JumputiAssetsDownloader refreshPillAndModal];
        [self fetchManifestWithCompletion:^{
            if (!gAssetsManifestPacks || gAssetsManifestPacks.count == 0) {
                gAssetsDownloading = NO;
                gAssetsStatusText = @"Failed to load pack manifest from CDN.";
                UIApplication.sharedApplication.idleTimerDisabled = NO;
                [JumputiAssetsDownloader refreshPillAndModal];
                return;
            }
            [self downloadNextPack];
        }];
    } else {
        [self downloadNextPack];
    }
}

- (void)stopDownload {
    gAssetsCancelRequested = YES;
    if (_curTask) [_curTask cancel];
    _curTask = nil;
    gAssetsDownloading = NO;
    gAssetsStatusText = @"Download paused. Progress is saved.";
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = NO;
    });
    [JumputiAssetsDownloader refreshPillAndModal];
}

- (void)downloadNextPack {
    if (gAssetsCancelRequested) {
        [self stopDownload];
        return;
    }
    NSDictionary *done = [JumputiAssetsDownloader donePacksDict];
    NSInteger nextIdx = -1;
    for (NSInteger i = 0; i < (NSInteger)gAssetsManifestPacks.count; i++) {
        NSDictionary *p = gAssetsManifestPacks[i];
        if (!done[p[@"name"]]) { nextIdx = i; break; }
    }
    if (nextIdx < 0) {
        gAssetsDownloading = NO;
        gAssetsOverallProgress = 1.0f;
        gAssetsStatusText = JSTR(@"全アセットパックのダウンロードと展開が完了しました！", @"All asset packs downloaded and extracted!");
        BOOL didDownloadNew = gAssetsDidDownloadNewPack;
        gAssetsDidDownloadNewPack = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication.sharedApplication.idleTimerDisabled = NO;
            if (didDownloadNew) {
                UIViewController *vc = gLogWindow ? gLogWindow.rootViewController : nil;
                while (vc.presentedViewController) vc = vc.presentedViewController;
                if (vc) {
                    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"アセット導入完了", @"Assets Installed")
                                                                                   message:JSTR(@"ゲームアセットのインストールが完了しました！アプリを終了します — 再度開いてください。", @"Game assets installed! Closing game — please reopen.")
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"今すぐ終了", @"Close Game") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        exit(0);
                    }]];
                    [vc presentViewController:ac animated:YES completion:nil];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    exit(0);
                });
            }
        });
        [JumputiAssetsDownloader refreshPillAndModal];
        return;
    }
    gAssetsDidDownloadNewPack = YES;
    gAssetsCurrentIdx = nextIdx;
    _curPack = gAssetsManifestPacks[nextIdx];
    NSString *name = _curPack[@"name"];
    NSString *lbl = _curPack[@"label"] ?: name;
    gAssetsStatusText = [NSString stringWithFormat:@"Downloading %ld/%lu: %@...",
                         (long)(nextIdx + 1), (unsigned long)gAssetsManifestPacks.count, lbl];
    [JumputiAssetsDownloader refreshPillAndModal];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://jumputien.com/cdn/assets/ios_packs/%@", name]];
    _curTask = [_dlSession downloadTaskWithURL:url];
    [_curTask resume];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (!_curPack || gAssetsManifestPacks.count == 0) return;
    double packFrac = (totalBytesExpectedToWrite > 0) ? ((double)totalBytesWritten / (double)totalBytesExpectedToWrite) : 0.0;
    NSDictionary *done = [JumputiAssetsDownloader donePacksDict];
    NSUInteger doneCount = 0;
    for (NSDictionary *p in gAssetsManifestPacks) if (done[p[@"name"]]) doneCount++;
    gAssetsOverallProgress = (float)((doneCount + packFrac) / (double)gAssetsManifestPacks.count);
    NSString *lbl = _curPack[@"label"] ?: _curPack[@"name"];
    gAssetsStatusText = [NSString stringWithFormat:@"Downloading %ld/%lu (%@): %.1f / %.1f MB",
                         (long)(gAssetsCurrentIdx + 1), (unsigned long)gAssetsManifestPacks.count, lbl,
                         totalBytesWritten / 1048576.0, totalBytesExpectedToWrite / 1048576.0];
    [JumputiAssetsDownloader refreshPillAndModal];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location {
    NSDictionary *pack = _curPack;
    if (!pack || !location) return;
    NSString *name = pack[@"name"];
    NSString *lbl = pack[@"label"] ?: name;
    gAssetsStatusText = [NSString stringWithFormat:@"Extracting %@...", lbl];
    [JumputiAssetsDownloader refreshPillAndModal];

    NSError *err = nil;
    NSData *mapped = [NSData dataWithContentsOfFile:location.path options:NSDataReadingMappedIfSafe error:&err];
    int extracted = 0;
    if (mapped.length > 0 && gCdnCacheDir) {
        extracted = ExtractZipDataToDir(mapped, gCdnCacheDir);
        // Pre-extract any nested .zip files (e.g., CM_*.zip, ui/*.zip) in the same pack
        const uint8_t *buf = (const uint8_t *)mapped.bytes;
        size_t len = mapped.length;
        size_t minOff = (len > 65557) ? (len - 65557) : 0;
        ssize_t eocd = -1;
        for (ssize_t i = (ssize_t)len - 22; i >= (ssize_t)minOff; i--) {
            if (buf[i] == 0x50 && buf[i+1] == 0x4b && buf[i+2] == 0x05 && buf[i+3] == 0x06) { eocd = i; break; }
        }
        if (eocd >= 0) {
            uint16_t entries = Rd16(buf + eocd + 10);
            uint32_t cdOff = Rd32(buf + eocd + 16);
            size_t pos = cdOff;
            for (uint16_t idx = 0; idx < entries && pos + 46 <= len; idx++) {
                if (Rd32(buf + pos) != 0x02014b50) break;
                uint16_t nameLen = Rd16(buf + pos + 28);
                uint16_t extraLen = Rd16(buf + pos + 30);
                uint16_t commLen = Rd16(buf + pos + 32);
                if (pos + 46 + nameLen > len) break;
                NSString *entryName = [[NSString alloc] initWithBytes:buf + pos + 46 length:nameLen encoding:NSUTF8StringEncoding];
                pos += 46 + nameLen + extraLen + commLen;
                if ([entryName hasSuffix:@".zip"]) {
                    NSString *zipPath = [gCdnCacheDir stringByAppendingPathComponent:entryName];
                    NSData *inner = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:nil];
                    if (inner.length > 0) ExtractZipDataToDir(inner, [zipPath stringByDeletingPathExtension]);
                }
            }
        }
    }
    JLog(@"ASSETS_PACK_DONE %@ (extracted=%d)", name, extracted);
    if (extracted > 0) {
        [JumputiAssetsDownloader markPackDone:name bytes:pack[@"bytes"]];
        ClearAssetNegativeCaches();
    } else {
        gAssetsStatusText = [NSString stringWithFormat:@"Failed extracting %@ (retried next).", lbl];
    }
    [self downloadNextPack];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && !gAssetsCancelRequested && error.code != NSURLErrorCancelled) {
        JLog(@"ASSETS_PACK_ERR %@", error.localizedDescription);
        gAssetsDownloading = NO;
        gAssetsStatusText = [NSString stringWithFormat:@"Network error: %@. Tap Resume to continue.", error.localizedDescription];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication.sharedApplication.idleTimerDisabled = NO;
        });
        [JumputiAssetsDownloader refreshPillAndModal];
    }
}
@end

@implementation JumputiAssetsModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    gAssetsModal = self;
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 24.0, 400.0);
    CGFloat H = MIN(self.view.bounds.size.height - 96.0, 520.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *ttl = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, W - 96, 26)];
    ttl.text = JumputiIsJapaneseMode() ? @"アセット管理" : @"Game Assets Manager";
    ttl.font = [UIFont boldSystemFontOfSize:17];
    ttl.textColor = UIColor.whiteColor;
    [card addSubview:ttl];

    UIButton *clsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clsBtn.frame = CGRectMake(W - 76, 13, 62, 28);
    [clsBtn setTitle:JumputiIsJapaneseMode() ? @"閉じる" : @"Close" forState:UIControlStateNormal];
    [clsBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clsBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    clsBtn.layer.cornerRadius = 8;
    clsBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [clsBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:clsBtn];

    self.summaryLbl = [[UILabel alloc] initWithFrame:CGRectMake(16, 48, W - 32, 22)];
    self.summaryLbl.font = [UIFont boldSystemFontOfSize:13];
    self.summaryLbl.textColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    [card addSubview:self.summaryLbl];

    self.progressBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressBar.frame = CGRectMake(16, 76, W - 32, 6);
    self.progressBar.progressTintColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    self.progressBar.trackTintColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    [card addSubview:self.progressBar];

    self.statusLbl = [[UILabel alloc] initWithFrame:CGRectMake(16, 86, W - 32, 36)];
    self.statusLbl.font = [UIFont systemFontOfSize:11.5];
    self.statusLbl.textColor = [UIColor colorWithRed:0xCB/255.0 green:0xD5/255.0 blue:0xE1/255.0 alpha:1.0];
    self.statusLbl.numberOfLines = 2;
    [card addSubview:self.statusLbl];

    self.packsView = [[UITextView alloc] initWithFrame:CGRectMake(16, 126, W - 32, H - 234)];
    self.packsView.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    self.packsView.textColor = [UIColor colorWithRed:0xE2/255.0 green:0xE8/255.0 blue:0xF0/255.0 alpha:1.0];
    self.packsView.font = [UIFont systemFontOfSize:12];
    self.packsView.layer.cornerRadius = 10;
    self.packsView.layer.borderWidth = 1;
    self.packsView.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    self.packsView.editable = NO;
    [card addSubview:self.packsView];

    self.actionBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.actionBtn.frame = CGRectMake(16, H - 96, W - 32, 42);
    self.actionBtn.layer.cornerRadius = 10;
    self.actionBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [self.actionBtn addTarget:self action:@selector(onAction) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:self.actionBtn];

    UIButton *rstBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    rstBtn.frame = CGRectMake(16, H - 46, W - 32, 32);
    [rstBtn setTitle:JSTR(@"取得状況をリセット", @"Reset Pack Status") forState:UIControlStateNormal];
    [rstBtn setTitleColor:[UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0] forState:UIControlStateNormal];
    rstBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [rstBtn addTarget:self action:@selector(onReset) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:rstBtn];

    [self refreshUI];
    if (!gAssetsManifestPacks) {
        [[JumputiAssetsDownloader shared] fetchManifestWithCompletion:nil];
    }
}

- (void)refreshUI {
    NSDictionary *done = [JumputiAssetsDownloader donePacksDict];
    NSUInteger total = gAssetsManifestPacks.count;
    NSUInteger doneCount = 0;
    int64_t doneBytes = 0, totalBytes = 0;
    NSMutableString *txt = [NSMutableString new];
    for (NSDictionary *p in gAssetsManifestPacks) {
        NSString *name = p[@"name"];
        NSString *lbl = p[@"label"] ?: name;
        int64_t b = [p[@"bytes"] longLongValue];
        totalBytes += b;
        BOOL isDone = (done[name] != nil);
        if (isDone) { doneCount++; doneBytes += b; }
        [txt appendFormat:@"%@  %@ (%.0f MB)\n", isDone ? @"✅" : @"⬇️", lbl, b / 1048576.0];
    }
    if (total == 0) {
        self.summaryLbl.text = JSTR(@"パック一覧を読み込み中...", @"Loading pack list...");
        [txt appendString:JSTR(@"jumputien.com に接続中...", @"Connecting to jumputien.com...")];
    } else {
        self.summaryLbl.text = [NSString stringWithFormat:JSTR(@"保存済み: %lu / %lu パック (%.2f / %.2f GB)", @"Cached: %lu / %lu packs (%.2f / %.2f GB)"),
                                (unsigned long)doneCount, (unsigned long)total,
                                doneBytes / 1073741824.0, totalBytes / 1073741824.0];
    }
    self.progressBar.progress = gAssetsDownloading ? gAssetsOverallProgress : (total > 0 ? (float)doneCount / (float)total : 0.0f);
    self.statusLbl.text = gAssetsStatusText;
    self.packsView.text = txt;

    if (gAssetsDownloading) {
        self.actionBtn.backgroundColor = [UIColor colorWithRed:0xDC/255.0 green:0x26/255.0 blue:0x26/255.0 alpha:1.0];
        [self.actionBtn setTitle:JSTR(@"ダウンロード一時停止", @"PAUSE DOWNLOAD") forState:UIControlStateNormal];
        [self.actionBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    } else if (total > 0 && doneCount == total) {
        self.actionBtn.backgroundColor = [UIColor colorWithRed:0x22/255.0 green:0xC5/255.0 blue:0x5E/255.0 alpha:1.0];
        [self.actionBtn setTitle:JSTR(@"全アセット取得済み ✓", @"ALL ASSETS DOWNLOADED ✓") forState:UIControlStateNormal];
        [self.actionBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    } else {
        self.actionBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
        [self.actionBtn setTitle:(doneCount > 0 ? JSTR(@"一括ダウンロード再開", @"RESUME DOWNLOAD ALL") : JSTR(@"全アセットを一括ダウンロード", @"DOWNLOAD ALL ASSETS")) forState:UIControlStateNormal];
        [self.actionBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    }
}

- (void)onAction {
    if (gAssetsDownloading) [[JumputiAssetsDownloader shared] stopDownload];
    else [[JumputiAssetsDownloader shared] startDownloadAll];
}

- (void)onReset {
    if (gAssetsDownloading) [[JumputiAssetsDownloader shared] stopDownload];
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"JumputiAssetPacksDone"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    gAssetsOverallProgress = 0.0f;
    gAssetsStatusText = JSTR(@"取得状況をリセットしました。ダウンロードボタンを押してください。", @"Pack status reset. Tap Download All to re-download.");
    [JumputiAssetsDownloader refreshPillAndModal];
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@interface JumputiAssetsHud : NSObject
+ (void)installInWindow:(UIWindow *)win;
@end

@implementation JumputiAssetsHud
+ (void)installInWindow:(UIWindow *)win {
    if (!win || !win.rootViewController || gAssetsPill) return;
    CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiAssetsPillX"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiAssetsPillX"] : 12.0;
    CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiAssetsPillY"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiAssetsPillY"] : 78.0;

    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.frame = CGRectMake(x, y, 70, 26);
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
    [pill setTitle:@"Assets" forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0] forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    pill.layer.cornerRadius = 13;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:0.85].CGColor;
    [pill addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    [win.rootViewController.view addSubview:pill];
    pill.hidden = YES;
    gAssetsPill = pill;
    [[JumputiAssetsDownloader shared] fetchManifestWithCompletion:nil];
}

+ (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiAssetsPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiAssetsPillY"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
}

+ (void)openModal {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiAssetsModalVC class]]) return;
    JumputiAssetsModalVC *modal = [JumputiAssetsModalVC new];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [vc presentViewController:modal animated:YES completion:nil];
}
@end

static void MaybeShowAutoAssetsPrompt(void) {
    static BOOL sAutoPromptTriggered = NO;
    if (sAutoPromptTriggered) return;
    sAutoPromptTriggered = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gAssetsDownloading) return;
        [[JumputiAssetsDownloader shared] fetchManifestWithCompletion:^{
            if (gAssetsDownloading || !gAssetsManifestPacks || gAssetsManifestPacks.count == 0) return;
            NSDictionary *done = [JumputiAssetsDownloader donePacksDict];
            NSUInteger doneCount = 0;
            for (NSDictionary *p in gAssetsManifestPacks) {
                if (done[p[@"name"]]) doneCount++;
            }
            if (doneCount >= gAssetsManifestPacks.count) return;
            UIViewController *vc = gLogWindow ? gLogWindow.rootViewController : nil;
            while (vc.presentedViewController) vc = vc.presentedViewController;
            if (!vc) return;
            BOOL isJa = JumputiIsJapaneseMode();
            NSString *title = isJa ? @"ゲームアセットをダウンロード (~3.3 GB)" : @"Download Game Assets (~3.3 GB)";
            NSString *msg = isJa
                ? @"キャラ演出・カットイン・BGM・UIをローカルに保存して快適にプレイできます。ダウンロード中もプレイ可能です。"
                : @"Download character animations, cut-ins, BGM, and UI locally for smooth gameplay. You can keep playing while it downloads.";
            NSString *dlBtn = isJa ? @"一括ダウンロード (推奨)" : @"Download All (Recommended)";
            NSString *laterBtn = isJa ? @"後で (必要時に取得)" : @"Later (Stream on Demand)";
            UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:dlBtn style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                [JumputiAssetsHud openModal];
                [[JumputiAssetsDownloader shared] startDownloadAll];
            }]];
            [ac addAction:[UIAlertAction actionWithTitle:laterBtn style:UIAlertActionStyleCancel handler:nil]];
            [vc presentViewController:ac animated:YES completion:nil];
        }];
    });
}

// --- Account & Reroll Manager (ported from V2.4 OnlineAccountManager) ---

static UIButton *gAccountPill = nil;

@interface JumputiAccountModalVC : UIViewController
@end

@interface JumputiAccountModalVC ()
@property (nonatomic, strong) UILabel *statusLbl;
@property (nonatomic, strong) UIButton *protectBtn;
@property (nonatomic, strong) UIButton *loginBtn;
@property (nonatomic, strong) UIButton *recoverBtn;
@property (nonatomic, strong) UIButton *rerollBtn;
@property (nonatomic, strong) UIButton *changePwBtn;
@property (nonatomic, strong) UIButton *regenKeyBtn;
@property (nonatomic, strong) UIButton *signOutAllBtn;
@property (nonatomic, strong) NSDictionary *acctStatus;
@end

@implementation JumputiAccountModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 24.0, 400.0);
    CGFloat H = MIN(self.view.bounds.size.height - 96.0, 520.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *ttl = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, W - 96, 26)];
    ttl.text = JSTR(@"オンラインアカウント & リセマラ", @"Online Account & Reroll");
    ttl.font = [UIFont boldSystemFontOfSize:17];
    ttl.textColor = UIColor.whiteColor;
    [card addSubview:ttl];

    UIButton *clsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clsBtn.frame = CGRectMake(W - 76, 13, 62, 28);
    [clsBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [clsBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clsBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    clsBtn.layer.cornerRadius = 8;
    clsBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [clsBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:clsBtn];

    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(16, 48, W - 32, 84)];
    box.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    box.layer.cornerRadius = 10;
    box.layer.borderWidth = 1;
    box.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [card addSubview:box];

    self.statusLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, W - 56, 68)];
    self.statusLbl.numberOfLines = 4;
    self.statusLbl.font = [UIFont systemFontOfSize:12];
    self.statusLbl.textColor = [UIColor colorWithRed:0xE2/255.0 green:0xE8/255.0 blue:0xF0/255.0 alpha:1.0];
    self.statusLbl.text = JSTR(@"アカウント状態を確認中...", @"Checking account status...");
    [box addSubview:self.statusLbl];

    auto makeBtn = ^UIButton *(CGFloat y, NSString *title, UIColor *bg, UIColor *fg, SEL sel) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(16, y, W - 32, 40);
        b.backgroundColor = bg;
        b.layer.cornerRadius = 9;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
        [b setTitle:title forState:UIControlStateNormal];
        [b setTitleColor:fg forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
        return b;
    };

    UIColor *gold = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    UIColor *dark = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0];
    UIColor *slate = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    UIColor *cyan = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    UIColor *redBg = [UIColor colorWithRed:0x7F/255.0 green:0x1D/255.0 blue:0x1D/255.0 alpha:1.0];

    self.protectBtn = makeBtn(144, JSTR(@"現在のアカウントを保護する", @"Protect My Current Account"), gold, dark, @selector(onProtect));
    self.loginBtn = makeBtn(192, JSTR(@"既存アカウントにログイン / 引き継ぎ", @"Sign In / Link Existing Account"), slate, cyan, @selector(onSignIn));
    self.recoverBtn = makeBtn(240, JSTR(@"アカウント復旧 (復旧キー)", @"Recover Lost Account (Recovery Key)"), slate, UIColor.whiteColor, @selector(onRecover));
    self.changePwBtn = makeBtn(288, JSTR(@"パスワード変更", @"Change Password"), slate, UIColor.whiteColor, @selector(onChangePw));
    self.regenKeyBtn = makeBtn(336, JSTR(@"復旧キーを再発行", @"Regenerate Recovery Key"), slate, cyan, @selector(onRegenKey));
    self.signOutAllBtn = makeBtn(384, JSTR(@"全端末からログアウト", @"Sign Out All Devices"), slate, [UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0], @selector(onSignOutAll));
    self.rerollBtn = makeBtn(436, JSTR(@"最初からやり直す / リセマラ (Rank 1)", @"Start Fresh / Reroll (Rank 1)"), redBg, UIColor.whiteColor, @selector(onReroll));

    [self refreshStatus];
}

- (void)showAlertTitle:(NSString *)t msg:(NSString *)m copyText:(NSString *)cp {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
    if (cp.length > 0) {
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キーをコピー", @"Copy Key") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            UIPasteboard.generalPasteboard.string = cp;
        }]];
    }
    if ([m containsString:@"reopen the app"] || [m containsString:@"再起動"]) {
        [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"アプリを終了", @"Close App") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            exit(0);
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)refreshStatus {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!EnsureDeviceBootstrappedSync()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLbl.text = JSTR(@"まずタイトル画面から一度ログインして端末を登録してください。\n(既存アカウントの復旧は下から行えます)", @"Log in past the Title Screen once first so this device can register with the server.\n(You can still Recover an existing account below.)");
                self.protectBtn.enabled = NO;
                self.rerollBtn.enabled = NO;
                self.changePwBtn.hidden = YES;
                self.regenKeyBtn.hidden = YES;
                self.signOutAllBtn.hidden = YES;
            });
            return;
        }
        NSInteger st = 0;
        NSDictionary *res = OnlinePostJsonSync(@"/online/account/status", @{}, nil, &st);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.acctStatus = res;
            if (st != 200 || !res) {
                self.statusLbl.text = [NSString stringWithFormat:JSTR(@"アカウント状態を取得できません (HTTP %ld)", @"Unable to check account status (HTTP %ld)."), (long)st];
                return;
            }
            BOOL prot = [res[@"protected"] boolValue];
            NSString *uname = res[@"username"] ?: @"";
            NSNumber *pid = res[@"player_id"];
            NSArray *devs = [res[@"devices"] isKindOfClass:[NSArray class]] ? res[@"devices"] : @[];
            self.protectBtn.enabled = !prot;
            self.protectBtn.alpha = prot ? 0.45 : 1.0;
            self.rerollBtn.enabled = YES;
            self.changePwBtn.hidden = !prot;
            self.regenKeyBtn.hidden = !prot;
            self.signOutAllBtn.hidden = !prot;
            if (prot) {
                self.statusLbl.text = [NSString stringWithFormat:JSTR(@"状態: 保護済み\nユーザー名: %@  |  Player ID: %@\n連携端末数: %lu", @"Status: PROTECTED\nUsername: %@  |  Player ID: %@\nLinked Devices: %lu"),
                                       uname, pid ?: @"?", (unsigned long)devs.count];
            } else {
                self.statusLbl.text = [NSString stringWithFormat:JSTR(@"状態: 未保護ゲスト  |  Player ID: %@\n進行データを保存・引き継ぎするにはユーザー名とパスワードを設定してください。", @"Status: Unprotected Guest  |  Player ID: %@\nProtect with a Username + Password to save or transfer your progress."),
                                       pid ?: @"?"];
            }
        });
    });
}

- (void)onProtect {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"現在のアカウントを保護", @"Protect Current Account")
                                                                   message:JSTR(@"ユーザー名: 3〜24文字(英数字/_)。パスワード: 12文字以上。", @"Username: 3-24 chars (letters/numbers/_). Password: min 12 chars.")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"ユーザー名 (3〜24文字)", @"Username (3-24 chars)"); tf.autocapitalizationType = UITextAutocapitalizationTypeNone; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"パスワード (12文字以上)", @"Password (min 12 chars)"); tf.secureTextEntry = YES; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"パスワード確認", @"Confirm Password"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"保護する", @"Protect") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *u = ac.textFields[0].text ?: @"";
        NSString *p1 = ac.textFields[1].text ?: @"";
        NSString *p2 = ac.textFields[2].text ?: @"";
        if (![p1 isEqualToString:p2]) {
            [self showAlertTitle:JSTR(@"パスワード不一致", @"Password Mismatch") msg:JSTR(@"パスワードが一致しません。", @"Passwords do not match.") copyText:nil];
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/register", @{@"username": u, @"password": p1}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200 && res[@"recovery_key"]) {
                    NSString *rk = res[@"recovery_key"];
                    [self showAlertTitle:JSTR(@"アカウント保護完了！", @"Account Protected!")
                                     msg:[NSString stringWithFormat:JSTR(@"この復旧キーを安全な場所に保管してください。端末紛失やパスワード忘れ時の唯一の復旧手段です:\n\n%@", @"Save this one-time Recovery Key somewhere safe. It is the ONLY way to recover if you lose your phone or forget your password:\n\n%@"), rk]
                                copyText:rk];
                    [self refreshStatus];
                } else {
                    [self showAlertTitle:JSTR(@"保護失敗", @"Protect Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onSignIn {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"アカウントにログイン", @"Sign In to Account")
                                                                   message:JSTR(@"ログインするとこの端末が保護済みアカウントに連携されます。", @"Signing in links this device to your protected account. Unlinked guest progress stays hidden while linked.")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"ユーザー名", @"Username"); tf.autocapitalizationType = UITextAutocapitalizationTypeNone; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"パスワード", @"Password"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"ログイン", @"Sign In") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *u = ac.textFields[0].text ?: @"";
        NSString *p = ac.textFields[1].text ?: @"";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            EnsureDeviceBootstrappedSync();
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/login", @{@"username": u, @"password": p}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200) {
                    ClearLocalOnlineSaveCaches();
                    [self showAlertTitle:JSTR(@"ログイン完了！", @"Signed In!")
                                     msg:[NSString stringWithFormat:JSTR(@"%@ (Player ID: %@) に連携しました。\n\nアプリを完全終了して再起動すると反映されます。", @"Linked to %@ (Player ID: %@).\n\nForce-close and reopen the app to load your account."), res[@"username"] ?: u, res[@"player_id"] ?: @"?"]
                                copyText:nil];
                    [self refreshStatus];
                } else {
                    [self showAlertTitle:JSTR(@"ログイン失敗", @"Sign In Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onRecover {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"アカウント復旧", @"Recover Lost Account")
                                                                   message:JSTR(@"ユーザー名、復旧キー、新しいパスワード(12文字以上)を入力してください。", @"Enter your Username, one-time Recovery Key, and a new password (min 12 chars).")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"ユーザー名", @"Username"); tf.autocapitalizationType = UITextAutocapitalizationTypeNone; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"復旧キー", @"Recovery Key"); tf.autocapitalizationType = UITextAutocapitalizationTypeNone; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"新しいパスワード (12文字以上)", @"New Password (min 12 chars)"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"復旧する", @"Recover") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *u = ac.textFields[0].text ?: @"";
        NSString *rk = ac.textFields[1].text ?: @"";
        NSString *pw = ac.textFields[2].text ?: @"";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            EnsureDeviceBootstrappedSync();
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/recover", @{@"username": u, @"recovery_key": rk, @"new_password": pw}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200) {
                    ClearLocalOnlineSaveCaches();
                    NSString *newKey = res[@"recovery_key"];
                    [self showAlertTitle:JSTR(@"復旧完了！", @"Account Recovered!")
                                     msg:[NSString stringWithFormat:JSTR(@"新しい復旧キー(必ず保管してください):\n%@\n\nアプリを完全終了して再起動すると反映されます。", @"New Recovery Key (save this!):\n%@\n\nForce-close and reopen the app to load your account."), newKey ?: JSTR(@"(変更なし)", @"(unchanged)")]
                                copyText:newKey];
                    [self refreshStatus];
                } else {
                    [self showAlertTitle:JSTR(@"復旧失敗", @"Recovery Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onChangePw {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"パスワード変更", @"Change Password") message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"現在のパスワード", @"Current Password"); tf.secureTextEntry = YES; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"新しいパスワード (12文字以上)", @"New Password (min 12 chars)"); tf.secureTextEntry = YES; }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"新しいパスワード確認", @"Confirm New Password"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"更新", @"Update") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *cur = ac.textFields[0].text ?: @"";
        NSString *p1 = ac.textFields[1].text ?: @"";
        NSString *p2 = ac.textFields[2].text ?: @"";
        if (![p1 isEqualToString:p2]) {
            [self showAlertTitle:JSTR(@"パスワード不一致", @"Password Mismatch") msg:JSTR(@"パスワードが一致しません。", @"Passwords do not match.") copyText:nil];
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/change_password", @{@"current_password": cur, @"new_password": p1}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200) [self showAlertTitle:JSTR(@"変更完了", @"Password Updated") msg:JSTR(@"パスワードを更新しました。", @"Your password was updated.") copyText:nil];
                else [self showAlertTitle:JSTR(@"変更失敗", @"Update Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onRegenKey {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"復旧キー再発行", @"Regenerate Recovery Key") message:JSTR(@"新しい復旧キーを発行するためパスワードを入力してください(古いキーは無効になります)。", @"Enter your password to generate a new Recovery Key (invalidates the old one).") preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"パスワード", @"Password"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"再発行", @"Regenerate") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *pw = ac.textFields[0].text ?: @"";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/regenerate_recovery_key", @{@"current_password": pw}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200 && res[@"recovery_key"]) {
                    NSString *rk = res[@"recovery_key"];
                    [self showAlertTitle:JSTR(@"新しい復旧キー", @"New Recovery Key") msg:rk copyText:rk];
                } else {
                    [self showAlertTitle:JSTR(@"失敗", @"Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onSignOutAll {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"全端末からログアウト", @"Sign Out All Devices") message:JSTR(@"連携中の全端末からログアウトするためパスワードを入力してください。", @"Enter your password to sign out all linked devices.") preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"パスワード", @"Password"); tf.secureTextEntry = YES; }];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"全ログアウト", @"Sign Out All") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        NSString *pw = ac.textFields[0].text ?: @"";
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/sign_out_all", @{@"password": pw, @"keep_current_device": @NO}, nil, &st);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200) {
                    ClearLocalOnlineSaveCaches();
                    [self showAlertTitle:JSTR(@"ログアウト完了", @"Signed Out") msg:JSTR(@"全端末からログアウトしました。アプリを完全終了して再起動してください。", @"All devices signed out. Force-close and reopen the app.") copyText:nil];
                    [self refreshStatus];
                } else {
                    [self showAlertTitle:JSTR(@"失敗", @"Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onReroll {
    BOOL prot = [self.acctStatus[@"protected"] boolValue];
    NSString *msg = prot
        ? JSTR(@"保護済みアカウントからこの端末を解除し、新規Rank 1ゲストデータで開始しますか？保護済みデータはサーバーに安全に残ります。", @"Detach this device from your protected account and start a brand-new Rank 1 Online guest account? Your protected account stays safe on the server.")
        : JSTR(@"未保護のゲストデータを破棄して、新規Rank 1ゲストデータで開始しますか？\n\nダウンロード済みアセットは削除されません。", @"Abandon your unprotected guest save and start a brand-new Rank 1 Online guest account?\n\nDownloaded game assets will NOT be deleted.");
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"最初からやり直す / リセマラ", @"Start Fresh / Reroll") message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"リセマラ実行", @"Reroll Now") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *opId = [[[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
            NSInteger st = 0;
            NSDictionary *res = OnlinePostJsonSync(@"/online/account/reroll", @{@"operation_id": opId, @"confirm_reroll": @YES, @"abandon_battle": @YES, @"expected_battle_fingerprint": @""}, nil, &st);
            if (st == 409 && [res[@"battle_fingerprint"] isKindOfClass:[NSString class]]) {
                res = OnlinePostJsonSync(@"/online/account/reroll", @{@"operation_id": opId, @"confirm_reroll": @YES, @"abandon_battle": @YES, @"expected_battle_fingerprint": res[@"battle_fingerprint"]}, nil, &st);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st == 200 && res[@"new_player_id"]) {
                    ClearLocalOnlineSaveCaches();
                    [self showAlertTitle:JSTR(@"リセマラ完了！", @"Reroll Complete!")
                                     msg:[NSString stringWithFormat:JSTR(@"新規 Rank 1 アカウントの準備ができました (ID: %@)。\n\nアプリを完全終了して再起動してください！", @"New Rank 1 Online account ready (ID: %@).\n\nForce-close and reopen the app to start fresh!"), res[@"new_player_id"]]
                                copyText:nil];
                    [self refreshStatus];
                } else {
                    [self showAlertTitle:JSTR(@"リセマラ失敗", @"Reroll Failed") msg:(res[@"message"] ?: res[@"error"] ?: [NSString stringWithFormat:@"HTTP %ld", (long)st]) copyText:nil];
                }
            });
        });
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@interface JumputiAccountHud : NSObject
+ (void)installInWindow:(UIWindow *)win;
@end

@implementation JumputiAccountHud
+ (void)installInWindow:(UIWindow *)win {
    if (!win || !win.rootViewController || gAccountPill) return;
    CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiAccountPillX"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiAccountPillX"] : 12.0;
    CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiAccountPillY"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiAccountPillY"] : 108.0;

    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.frame = CGRectMake(x, y, 72, 26);
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
    [pill setTitle:@"Account" forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0] forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    pill.layer.cornerRadius = 13;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:0.85].CGColor;
    [pill addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    [win.rootViewController.view addSubview:pill];
    pill.hidden = YES;
    gAccountPill = pill;
}

+ (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiAccountPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiAccountPillY"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
}

+ (void)openModal {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiAccountModalVC class]]) return;
    JumputiAccountModalVC *modal = [JumputiAccountModalVC new];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [vc presentViewController:modal animated:YES completion:nil];
}
@end

#if !defined(NO_RT_PVP)
#include "realtime_pvp_ios.mm"
#endif

@interface JumputiMenuModalVC : UIViewController
@end

@implementation JumputiMenuModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 40.0, 320.0);
    CGFloat H = RtPvpEnabled() ? 434.0 : 382.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *ttl = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, W - 92, 26)];
    NSString *dispVer = [NSBundle.mainBundle.infoDictionary[@"JumputiDisplayVersion"] isKindOfClass:[NSString class]]
        ? NSBundle.mainBundle.infoDictionary[@"JumputiDisplayVersion"] : @"Beta v0.1";
    ttl.text = [NSString stringWithFormat:JSTR(@"ジャンプチ メニュー %@", @"Jumputi EN Menu %@"), dispVer];
    ttl.font = [UIFont boldSystemFontOfSize:16];
    ttl.adjustsFontSizeToFitWidth = YES;
    ttl.minimumScaleFactor = 0.78;
    ttl.textColor = UIColor.whiteColor;
    [card addSubview:ttl];

    UIButton *clsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clsBtn.frame = CGRectMake(W - 76, 13, 62, 28);
    [clsBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [clsBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clsBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    clsBtn.layer.cornerRadius = 8;
    clsBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [clsBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:clsBtn];

    NSString *assetsTitle = gAssetsPill
        ? [NSString stringWithFormat:@"%@ (%@)", JumputiIsJapaneseMode() ? @"アセット" : @"Assets", [gAssetsPill titleForState:UIControlStateNormal]]
        : (JumputiIsJapaneseMode() ? @"アセット" : @"Assets");
    NSString *coopTitle = gCoopPill ? [gCoopPill titleForState:UIControlStateNormal] : (JumputiIsJapaneseMode() ? @"マルチ" : @"CO-OP");
    NSString *repState = gArPill ? [gArPill titleForState:UIControlStateNormal] : nil;
    if ([repState hasPrefix:@"REPEAT: "]) repState = [repState substringFromIndex:8];
    else if ([repState hasPrefix:@"周回: "]) repState = [repState substringFromIndex:4];
    NSString *repTitle = repState.length > 0
        ? [NSString stringWithFormat:@"%@ (%@)", JumputiIsJapaneseMode() ? @"オート周回" : @"Auto Repeat", repState]
        : (JumputiIsJapaneseMode() ? @"オート周回" : @"Auto Repeat");

    NSMutableArray *items = [@[
        @{@"title": JSTR(@"ログ", @"Logs"), @"color": [UIColor colorWithRed:0.96 green:0.79 blue:0.33 alpha:1.0], @"tag": @0},
        @{@"title": JumputiIsJapaneseMode() ? @"アカウントと端末" : @"Account & Devices", @"color": [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0], @"tag": @1},
        @{@"title": assetsTitle, @"color": [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0], @"tag": @2},
        @{@"title": JumputiIsJapaneseMode() ? @"所持一覧" : @"Inventory", @"color": [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0], @"tag": @3},
        @{@"title": coopTitle, @"color": [UIColor colorWithRed:0xE2/255.0 green:0xE8/255.0 blue:0xF0/255.0 alpha:1.0], @"tag": @4},
        @{@"title": repTitle, @"color": [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0], @"tag": @5},
    ] mutableCopy];
#if !defined(NO_RT_PVP)
    if (RtPvpEnabled()) {
        [items addObject:@{@"title": JSTR(@"リアルタイム対戦", @"Real-Time PvP"), @"color": [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0], @"tag": @6}];
    }
#endif
    for (NSUInteger i = 0; i < items.count; i++) {
        NSDictionary *it = items[i];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(16, 54 + i * 52, W - 32, 44);
        b.tag = [it[@"tag"] integerValue];
        b.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
        b.layer.cornerRadius = 10;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
        [b setTitle:it[@"title"] forState:UIControlStateNormal];
        [b setTitleColor:it[@"color"] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        [b addTarget:self action:@selector(onItemTap:) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:b];
    }
}

- (void)onItemTap:(UIButton *)b {
    NSInteger tag = b.tag;
    [self dismissViewControllerAnimated:NO completion:^{
        if (tag == 0) [JumputiLogOverlay showLogs];
        else if (tag == 1) [JumputiAccountHud openModal];
        else if (tag == 2) [JumputiAssetsHud openModal];
        else if (tag == 3) [JumputiInventoryHud openModal];
        else if (tag == 4) [JumputiCoopHud openModal];
        else if (tag == 5) [JumputiAutoRepeatHud openModal];
#if !defined(NO_RT_PVP)
        else if (tag == 6) [JumputiRtPvpHud openLobbyBrowserFromNative];
#endif
    }];
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

static void CheckIosAppUpdateInGame(void);

static void ShowForcedUpdateDialog(NSString *verLabel) {
    dispatch_async(dispatch_get_main_queue(), ^{
        static BOOL sShown = NO;
        if (sShown) return;
        UIViewController *vc = gLogWindow ? gLogWindow.rootViewController : nil;
        if (!vc) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in ((UIWindowScene *)s).windows) {
                        if (w.rootViewController) { vc = w.rootViewController; break; }
                    }
                    if (vc) break;
                }
            }
        }
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (!vc) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ShowForcedUpdateDialog(verLabel);
            });
            return;
        }
        sShown = YES;
        NSString *msg = [NSString stringWithFormat:
            JSTR(@"必須アップデート (%@) が利用可能です。オンラインプレイを続けるには、最新のIPAをダウンロードして現在のアプリに上書きサイドロードしてください。\n\n新しいIPAはDiscordから取得してください。",
                 @"A required update (%@) is available. Please download the latest IPA and sideload it over your current app to keep playing online.\n\nHead to Discord to get the new IPA."),
            verLabel ?: @""];
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"アップデートが必要です", @"Update Required")
                                                                       message:msg
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [vc presentViewController:ac animated:YES completion:nil];
    });
}

static void CheckIosAppUpdateInGame(void) {
    static BOOL sChecked = NO;
    if (sChecked) return;
    sChecked = YES;
    NSString *urlStr = JumputiIsJapaneseMode()
        ? @"https://jumputien.com/cdn/ipa/jp_version.json"
        : @"https://jumputien.com/cdn/ipa/version.json";
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.timeoutIntervalForRequest = 4.0;
    cfg.timeoutIntervalForResource = 6.0;
    [[[NSURLSession sessionWithConfiguration:cfg] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data || ![resp isKindOfClass:[NSHTTPURLResponse class]]) return;
        if (((NSHTTPURLResponse *)resp).statusCode != 200) return;
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![j isKindOfClass:[NSDictionary class]]) return;
        NSInteger remoteCode = [j[@"version_code"] respondsToSelector:@selector(integerValue)] ? [j[@"version_code"] integerValue] : 0;
        NSInteger localCode = [NSBundle.mainBundle.infoDictionary[@"JumputiVersionCode"] respondsToSelector:@selector(integerValue)]
            ? [NSBundle.mainBundle.infoDictionary[@"JumputiVersionCode"] integerValue] : 1;
        if (remoteCode > localCode) {
            NSString *verLabel = [j[@"version_name"] isKindOfClass:[NSString class]] ? j[@"version_name"] : [NSString stringWithFormat:@"v%ld", (long)remoteCode];
            ShowForcedUpdateDialog(verLabel);
        }
    }] resume];
}

@implementation JumputiLogOverlay
+ (void)install {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
        if (!scene) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
            }
        }

        JumputiPassThroughWindow *win = scene
            ? [[JumputiPassThroughWindow alloc] initWithWindowScene:scene]
            : [[JumputiPassThroughWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        win.windowLevel = UIWindowLevelAlert + 50;
        win.backgroundColor = UIColor.clearColor;
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = UIColor.clearColor;
        win.rootViewController = vc;

        CGFloat mx = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiMenuPillX"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiMenuPillX"] : 12.0;
        CGFloat my = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiMenuPillY"]
            ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiMenuPillY"] : 48.0;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = CGRectMake(mx, my, 64, 26);
        btn.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.86];
        [btn setTitle:JSTR(@"メニュー", @"Menu") forState:UIControlStateNormal];
        [btn setTitleColor:[UIColor colorWithRed:0.96 green:0.79 blue:0.33 alpha:1.0] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        btn.layer.cornerRadius = 13;
        btn.layer.borderWidth = 1.0;
        btn.layer.borderColor = [UIColor colorWithRed:0.96 green:0.79 blue:0.33 alpha:0.85].CGColor;
        [btn addTarget:self action:@selector(openMenu) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onMenuPan:)];
        [btn addGestureRecognizer:pan];
        [vc.view addSubview:btn];
        gLogButton = btn;

        win.hidden = NO;
        gLogWindow = win;
        [JumputiCoopHud installInWindow:win];
        [JumputiInventoryHud installInWindow:win];
        [JumputiAutoRepeatHud installInWindow:win];
        [JumputiAssetsHud installInWindow:win];
        [JumputiAccountHud installInWindow:win];
#if !defined(NO_RT_PVP)
        [JumputiRtPvpHud installInWindow:win];
#endif

        // Re-install after NeloInit so Nelo doesn't swallow our crash report
        InstallCrashHandlers();

        CheckIosAppUpdateInGame();
    });
}

+ (void)onMenuPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiMenuPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiMenuPillY"];
        [NSUserDefaults.standardUserDefaults synchronize];
    }
}

+ (void)openMenu {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiMenuModalVC class]]) return;
    JumputiMenuModalVC *modal = [JumputiMenuModalVC new];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [vc presentViewController:modal animated:YES completion:nil];
}

static NSString *BuildDiagnosticReport(BOOL previewOnly) {
    NSMutableArray<NSString *> *curLines = [NSMutableArray array];
    NSMutableArray<NSString *> *errLines = [NSMutableArray array];
    dispatch_sync(gLogQueue, ^{
        if (gLogLines.count > 0) [curLines addObjectsFromArray:gLogLines];
        if (gErrorLines.count > 0) [errLines addObjectsFromArray:gErrorLines];
    });

    NSMutableString *out = [NSMutableString string];
    // 1. Metadata header
    struct utsname u;
    memset(&u, 0, sizeof(u));
    uname(&u);
    NSString *model = u.machine[0] ? [NSString stringWithUTF8String:u.machine] : @"unknown";
    NSString *iosVer = UIDevice.currentDevice.systemVersion ?: @"?";
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *dispVer = info[@"JumputiDisplayVersion"] ?: @"Beta v0.1";
    NSString *lang = JumputiIsJapaneseMode() ? @"ja" : @"en";
    NSString *origin = EffectiveGameOrigin() ?: @"?";
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    unsigned long long freeMB = 0;
    NSDictionary *fs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:nil];
    if (fs[NSFileSystemFreeSize]) freeMB = [fs[NSFileSystemFreeSize] unsignedLongLongValue] / (1024ULL * 1024ULL);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss 'UTC'";
    [out appendFormat:@"=== JUMPUTI iOS DIAGNOSTIC REPORT ===\n"
                       "time=%@ | ver=%@ | lang=%@ | rtpvp=%d | origin=%@\n"
                       "device=%@ | iOS=%@ | free=%lluMB | slide=0x%lx | pid=%lld\n"
                       "lines=%lu | errors=%lu\n",
                      [df stringFromDate:[NSDate date]], dispVer, lang, RtPvpEnabled() ? 1 : 0, origin,
                      model, iosVer, freeMB, (unsigned long)slide, (long long)gLocalPlayerId,
                      (unsigned long)curLines.count, (unsigned long)errLines.count];

    // 2. Last crash report (captured on boot or live in last_crash.txt)
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *crashTxt = gLastCrashSnapshot;
    if ((!crashTxt || crashTxt.length == 0) && paths.count > 0) {
        NSString *crashPath = [paths[0] stringByAppendingPathComponent:@"last_crash.txt"];
        crashTxt = [NSString stringWithContentsOfFile:crashPath encoding:NSUTF8StringEncoding error:nil];
    }
    if (crashTxt.length > 0) {
        if (crashTxt.length > 4096) crashTxt = [crashTxt substringFromIndex:crashTxt.length - 4096];
        [out appendFormat:@"\n=== LAST CRASH ===\n%@\n", [crashTxt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
    }

    // 3. Sticky error summary (never evicted by noisy normal logs)
    if (errLines.count > 0) {
        NSUInteger maxErr = previewOnly ? 8 : errLines.count;
        NSUInteger startErr = (errLines.count > maxErr) ? (errLines.count - maxErr) : 0;
        [out appendFormat:@"\n=== ERRORS / WARNINGS (%lu) ===\n", (unsigned long)errLines.count];
        for (NSUInteger i = startErr; i < errLines.count; i++) {
            [out appendFormat:@"%@\n", errLines[i]];
        }
    }

    // 4. Previous session tail (crucial right after a crash!)
    if (!previewOnly && paths.count > 0) {
        NSString *prevPath = [paths[0] stringByAppendingPathComponent:@"jumputi_http_prev.log"];
        NSString *prevTxt = [NSString stringWithContentsOfFile:prevPath encoding:NSUTF8StringEncoding error:nil];
        if (prevTxt.length > 0) {
            NSArray<NSString *> *prevLines = [prevTxt componentsSeparatedByString:@"\n"];
            NSUInteger startP = (prevLines.count > 120) ? (prevLines.count - 120) : 0;
            [out appendFormat:@"\n=== PREVIOUS SESSION TAIL (%lu/%lu lines) ===\n",
                              (unsigned long)(prevLines.count - startP), (unsigned long)prevLines.count];
            for (NSUInteger i = startP; i < prevLines.count; i++) {
                [out appendFormat:@"%@\n", prevLines[i]];
            }
        }
    }

    // 5. Current session log (tail in alert preview, full up to 2000 lines for Copy/Export)
    NSUInteger startC = 0;
    if (previewOnly && curLines.count > 35) startC = curLines.count - 35;
    [out appendFormat:@"\n=== CURRENT SESSION (%lu/%lu lines) ===\n",
                      (unsigned long)(curLines.count - startC), (unsigned long)curLines.count];
    if (curLines.count == 0) {
        [out appendString:@"(No logs yet)\n"];
    } else {
        for (NSUInteger i = startC; i < curLines.count; i++) {
            [out appendFormat:@"%@\n", curLines[i]];
        }
    }
    return out;
}

+ (void)showLogs {
    NSString *preview = BuildDiagnosticReport(YES);
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return;

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:JSTR(@"Jumputi 診断ログ", @"JumputiEN Diagnostic Log")
                                                                   message:preview
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"出力 (.txt)", @"Export (.txt)") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *fullText = BuildDiagnosticReport(NO);
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"jumputi_ios_diagnostic.txt"];
        [fullText writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSURL *fileUrl = [NSURL fileURLWithPath:path];
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[fileUrl] applicationActivities:nil];
        if (share.popoverPresentationController) {
            share.popoverPresentationController.sourceView = vc.view;
            share.popoverPresentationController.sourceRect = CGRectMake(vc.view.bounds.size.width * 0.5, vc.view.bounds.size.height * 0.5, 1, 1);
        }
        [vc presentViewController:share animated:YES completion:nil];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:JSTR(@"閉じる", @"Close") style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:ac animated:YES completion:nil];
}
@end

// --- Phase 4: Native Auto-Repeat (REPEAT: OFF pill + Control modal + Result hooks) ---
static volatile BOOL gArEnabled = NO;
static volatile NSInteger gArTargetRuns = 10;
static volatile NSInteger gArCompleted = 0;
static volatile NSInteger gArMaxStamina = 0;
static volatile NSInteger gArStaminaSpent = 0;
static volatile BOOL gArStepDownLaps = YES;
static volatile BOOL gArUseBuckets = NO;
static volatile BOOL gArUseRubies = NO;
static volatile NSInteger gArMaxRubies = 500;
static volatile NSInteger gArBucketsUsed = 0;
static volatile NSInteger gArRubiesSpent = 0;

static void *gArLastResultView = NULL;
static BOOL gArCountedCurrentView = NO;
static BOOL gArRetrySent = NO;
static BOOL gArWaitingRefill = NO;
static float gArResultTimer = 0.0f;

static NSString *gArStatus = @"Idle";

static void AutoRepeatStopWithReason(NSString *reason) {
    BOOL was = gArEnabled;
    gArEnabled = NO;
    gArRetrySent = NO;
    gArWaitingRefill = NO;
    gArResultTimer = 0.0f;
    if (was) {
        JLog(@"AUTO_REPEAT stopped: %@", reason ?: @"Stopped");
        dispatch_async(dispatch_get_main_queue(), ^{
            [JumputiAutoRepeatHud refreshUIWithStatus:(reason ?: @"Stopped")];
        });
    }
}

typedef void (*ar_result_onexit_fn)(void *);
typedef void (*ar_result_update_fn)(void *, float);
static ar_result_onexit_fn orig_ar_result_onExit = NULL;
static ar_result_update_fn orig_ar_result_update = NULL;

static void hook_ar_result_onExit(void *view) {
    gBattleResultActive = NO;
    if (view == gArLastResultView) {
        gArLastResultView = NULL;
        gArCountedCurrentView = NO;
        gArRetrySent = NO;
        gArWaitingRefill = NO;
        gArResultTimer = 0.0f;
    }
    if (orig_ar_result_onExit) orig_ar_result_onExit(view);
}

static void hook_ar_result_update(void *view, float dt) {
    if (orig_ar_result_update) orig_ar_result_update(view, dt);
    if (!view) return;
    gBattleResultActive = YES;
    if (gLastBattleDeckNo >= 1 && gLastBattleDeckNo < 50) {
        intptr_t sld = _dyld_get_image_vmaddr_slide(0);
        *(int32_t *)((uintptr_t)0x102a31890 + (uintptr_t)sld) = (int32_t)gLastBattleDeckNo;
    }
    if (view != gArLastResultView) {
        gArLastResultView = view;
        gArCountedCurrentView = NO;
        gArRetrySent = NO;
        gArWaitingRefill = NO;
        gArResultTimer = 0.0f;
    }
    if (!gArEnabled || gArWaitingRefill) return;

    gArResultTimer += dt;
    if (gArResultTimer < 0.25f) return;
    gArResultTimer = 0.0f;

    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    void *animeCtrl = (uint8_t *)view + 0x828;
    uint64_t remainingAnims = *(uint64_t *)((uint8_t *)animeCtrl + 0x20);
    bool readyToRetry = (remainingAnims == 0);
    if (remainingAnims == 1) {
        void *headNode = *(void **)((uint8_t *)animeCtrl + 0x18);
        if (headNode && headNode != ((uint8_t *)animeCtrl + 0x10)) {
            void *headPlayer = *(void **)((uint8_t *)headNode + 0x10);
            if (headPlayer && *(uint8_t *)((uint8_t *)headPlayer + 0x34) != 0) {
                readyToRetry = true;
            }
        }
    }

    if (!readyToRetry) {
        typedef void (*get_name_fn)(std::string *, void *);
        typedef void (*anime_upd_fn)(void *, float);
        typedef void (*anime_skip_fn)(void *);
        std::string curName;
        ((get_name_fn)((uintptr_t)0x10111bbc8 + (uintptr_t)slide))(&curName, animeCtrl);
        if (curName == "wait") {
            ((anime_upd_fn)((uintptr_t)0x10111bd20 + (uintptr_t)slide))(animeCtrl, -1.0f);
        } else {
            ((anime_skip_fn)((uintptr_t)0x10111be04 + (uintptr_t)slide))(animeCtrl);
        }
        return;
    }

    if (gArRetrySent) return;

    void *keeper = *(void **)((uint8_t *)view + 0x310);
    if (!keeper) { AutoRepeatStopWithReason(@"Stopped: No Stage"); return; }
    void **keeperVt = *(void ***)keeper;
    void *battleInfo = ((void *(*)(void *))keeperVt[0x50 / 8])(keeper);
    if (!battleInfo) { AutoRepeatStopWithReason(@"Stopped: No Stage"); return; }
    void **infoVt = *(void ***)battleInfo;
    void *stage = ((void *(*)(void *))infoVt[0x80 / 8])(battleInfo);
    if (!stage) { AutoRepeatStopWithReason(@"Stopped: No Stage"); return; }

    int32_t laps = *(int32_t *)((uint8_t *)view + 0x350);
    if (laps < 1) laps = 1;
    int unitCost = ((int (*)(void *))((uintptr_t)0x100b96510 + (uintptr_t)slide))(stage);

    if (!gArCountedCurrentView) {
        gArCountedCurrentView = YES;
        gArCompleted = gArCompleted + 1;
        if (unitCost > 0) gArStaminaSpent = gArStaminaSpent + (unitCost * laps);
    }

    NSInteger done = gArCompleted;
    NSInteger target = gArTargetRuns;
    NSInteger stamSpent = gArStaminaSpent;
    NSInteger maxStam = gArMaxStamina;

    if (target > 0 && done >= target) {
        AutoRepeatStopWithReason(@"Done!");
        return;
    }

    int32_t desiredLaps = laps;
    if (maxStam > 0 && unitCost > 0) {
        NSInteger left = maxStam - stamSpent;
        if (left < unitCost) {
            AutoRepeatStopWithReason(@"Stamina Goal Reached");
            return;
        }
        int32_t budgetLaps = (int32_t)(left / unitCost);
        if (desiredLaps > budgetLaps) {
            if (gArStepDownLaps) desiredLaps = budgetLaps;
            else { AutoRepeatStopWithReason(@"Stamina Goal Reached"); return; }
        }
    }

    int32_t clearableTime = *(int32_t *)((uint8_t *)stage + 0x128);
    int32_t resetClearCount = *(int32_t *)((uint8_t *)stage + 0x134);
    if (clearableTime != -1) {
        int32_t dailyLeft = clearableTime - resetClearCount;
        if (dailyLeft <= 0) { AutoRepeatStopWithReason(@"Stopped: Daily Cap"); return; }
        if (desiredLaps > dailyLeft) desiredLaps = dailyLeft;
    }

    typedef void *(*player_inst_fn)(void);
    void *player = ((player_inst_fn)((uintptr_t)0x1013032f0 + (uintptr_t)slide))();
    int energy = player ? *(int32_t *)((uint8_t *)player + 0x840) : 0;
    int needed = unitCost * desiredLaps;

    if (unitCost > 0 && energy < needed) {
        BOOL canBucket = gArUseBuckets;
        NSInteger rubyBudgetLeft = gArMaxRubies - gArRubiesSpent;
        BOOL canRuby = gArUseRubies && (rubyBudgetLeft >= 100);
        if (canBucket || canRuby) {
            gArWaitingRefill = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                [JumputiAutoRepeatHud refreshUIWithStatus:@"Refilling Stamina..."];
                [JumputiAutoRepeatHud requestRefillNeeded:needed useBuckets:canBucket useRubies:canRuby maxRubiesLeft:(rubyBudgetLeft > 0 ? rubyBudgetLeft : 0)];
            });
            return;
        }
        int32_t affordableLaps = (unitCost > 0) ? (energy / unitCost) : 0;
        if (affordableLaps >= 1 && gArStepDownLaps) {
            desiredLaps = affordableLaps;
        } else {
            NSString *why = (gArUseRubies && rubyBudgetLeft < 100) ? @"Stopped: Ruby Limit" : @"Stopped: Low Stamina";
            AutoRepeatStopWithReason(why);
            return;
        }
    }

    if (desiredLaps != laps) {
        *(int32_t *)((uint8_t *)view + 0x350) = desiredLaps;
        ((void (*)(void *, int))infoVt[0x58 / 8])(battleInfo, desiredLaps);
    }

    // Defer (and auto-dismiss ModalDialogs like QuestRewardDialog) while any modal is open
    void ***modalVec = (void ***)((uintptr_t)0x102832920 + (uintptr_t)slide);
    void **mBegin = modalVec[0];
    void **mEnd = modalVec[1];
    if (mBegin && mEnd && mEnd > mBegin) {
        typedef void *(*get_parent_fn)(void *);
        typedef void *(*dyn_cast_fn)(void *, void *, void *, ptrdiff_t);
        typedef void (*dlg_close_fn)(void *);
        for (void **p = mEnd - 1; p >= mBegin; --p) {
            void *node = *p;
            if (!node) continue;
            void **nVt = *(void ***)node;
            if (!nVt) continue;
            void *parent = ((get_parent_fn)nVt[0x260 / 8])(node);
            if (!parent) continue;
            void *dlg = ((dyn_cast_fn)((uintptr_t)0x101e631e0 + (uintptr_t)slide))(
                node,
                (void *)((uintptr_t)0x102597d18 + (uintptr_t)slide),
                (void *)((uintptr_t)0x102594138 + (uintptr_t)slide),
                0);
            if (dlg) {
                void **dVt = *(void ***)dlg;
                if (dVt && dVt[0x6f8 / 8]) {
                    JLog(@"AR_MODAL_DISMISS %p", dlg);
                    ((dlg_close_fn)dVt[0x6f8 / 8])(dlg);
                    gArResultTimer = -0.35f;
                }
            } else {
                JLog(@"AR_MODAL_WAIT %p", node);
            }
            return;
        }
    }

    gArRetrySent = YES;
    JLog(@"AR_CHALLENGE_AGAIN %p laps=%d", view, desiredLaps);
    dispatch_async(dispatch_get_main_queue(), ^{
        [JumputiAutoRepeatHud refreshUIWithStatus:@"Play Again..."];
    });
    ((void (*)(void *))((uintptr_t)0x101176970 + (uintptr_t)slide))(view);
}

static void InstallAutoRepeatHooks(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t *vt = (uintptr_t *)((uintptr_t)0x102537c98 + (uintptr_t)slide);
    orig_ar_result_onExit = (ar_result_onexit_fn)vt[0x328 / 8];
    orig_ar_result_update = (ar_result_update_fn)vt[0x3d8 / 8];
    vt[0x328 / 8] = (uintptr_t)&hook_ar_result_onExit;
    vt[0x3d8 / 8] = (uintptr_t)&hook_ar_result_update;
    JLog(@"AutoRepeat BattleResultBugBonusView vtable hooks installed (+0x328/+0x3d8)");
}

@interface JumputiAutoRepeatModalVC : UIViewController
@end

static __weak JumputiAutoRepeatModalVC *gArModal = nil;

@interface JumputiAutoRepeatModalVC () <UITextFieldDelegate>
@property (nonatomic, strong) UILabel *badgeLbl;
@property (nonatomic, strong) UILabel *statusLbl;
@property (nonatomic, strong) UIButton *toggleBtn;
@property (nonatomic, strong) UIScrollView *bodyScroll;
@property (nonatomic, strong) UIScrollView *runsScroll;
@property (nonatomic, strong) UITextField *runsField;
@property (nonatomic, strong) UIScrollView *stamScroll;
@property (nonatomic, strong) UITextField *stamField;
@property (nonatomic, strong) UIButton *bucketBtn;
@property (nonatomic, strong) UIButton *rubyBtn;
@property (nonatomic, strong) UILabel *maxRubyLbl;
@property (nonatomic, strong) UIScrollView *rubyScroll;
@property (nonatomic, strong) UITextField *rubyField;
@property (nonatomic, strong) UILabel *optLbl;
@property (nonatomic, strong) UIButton *force4xBtn;
@property (nonatomic, strong) UIButton *stepBtn;
@property (nonatomic, strong) UIButton *awakeBtn;
@end

static UIImage *TealCheckImage(BOOL checked) {
    CGSize sz = CGSizeMake(20, 20);
    UIGraphicsBeginImageContextWithOptions(sz, NO, 0);
    CGRect r = CGRectInset(CGRectMake(0, 0, sz.width, sz.height), 1.0, 1.0);
    UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:4.0];
    if (checked) {
        [[UIColor colorWithRed:0x5E/255.0 green:0xEA/255.0 blue:0xD4/255.0 alpha:1.0] setFill];
        [box fill];
        UIBezierPath *tick = [UIBezierPath bezierPath];
        [tick moveToPoint:CGPointMake(5.0, 10.2)];
        [tick addLineToPoint:CGPointMake(8.6, 13.8)];
        [tick addLineToPoint:CGPointMake(15.2, 6.4)];
        tick.lineWidth = 2.3;
        tick.lineCapStyle = kCGLineCapRound;
        tick.lineJoinStyle = kCGLineJoinRound;
        [[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] setStroke];
        [tick stroke];
    } else {
        [[UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:0.95] setStroke];
        box.lineWidth = 1.6;
        [box stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static void ApplyTealCheckbox(UIButton *btn, BOOL on, NSString *label) {
    [btn setImage:TealCheckImage(on) forState:UIControlStateNormal];
    [btn setTitle:label forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.tintColor = UIColor.clearColor;
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    btn.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 0);
    btn.titleEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 0);
    btn.contentEdgeInsets = UIEdgeInsetsMake(2, 0, 2, 10);
}

@implementation JumputiAutoRepeatModalVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 20.0, 410.0);
    CGFloat H = MIN(self.view.bounds.size.height - 56.0, 720.0);
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    card.layer.cornerRadius = 16;
    card.layer.borderWidth = 1.5;
    card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, W - 90, 24)];
    title.text = JSTR(@"オート周回設定", @"Auto-Repeat Control");
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:17];
    [card addSubview:title];

    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(W - 62, 13, 48, 22)];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.font = [UIFont boldSystemFontOfSize:11];
    badge.layer.cornerRadius = 6;
    badge.layer.borderWidth = 1;
    badge.layer.masksToBounds = YES;
    [card addSubview:badge];
    self.badgeLbl = badge;

    UIView *stBox = [[UIView alloc] initWithFrame:CGRectMake(14, 44, W - 28, 34)];
    stBox.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    stBox.layer.cornerRadius = 8;
    stBox.layer.borderWidth = 1;
    stBox.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [card addSubview:stBox];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, W - 48, 34)];
    st.textColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [stBox addSubview:st];
    self.statusLbl = st;

    UIScrollView *body = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 84, W, H - 220)];
    body.alwaysBounceVertical = YES;
    [card addSubview:body];
    self.bodyScroll = body;

    CGFloat y = 4;
    UILabel *rLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, W - 28, 18)];
    rLbl.text = JSTR(@"目標周回数 (0 または ∞ = 無制限)", @"Target Runs (0 or ∞ = Unlimited)");
    rLbl.textColor = UIColor.whiteColor;
    rLbl.font = [UIFont boldSystemFontOfSize:12];
    [body addSubview:rLbl]; y += 22;

    UIScrollView *rs = [[UIScrollView alloc] initWithFrame:CGRectMake(14, y, W - 28, 32)];
    rs.showsHorizontalScrollIndicator = NO;
    [body addSubview:rs];
    self.runsScroll = rs; y += 38;

    UITextField *rf = [self makeFieldIn:body frame:CGRectMake(14, y, W - 28, 34) placeholder:JSTR(@"0 (無制限)", @"0 (Unlimited)")];
    [rf addTarget:self action:@selector(onRunsFieldChanged) forControlEvents:UIControlEventEditingChanged];
    self.runsField = rf; y += 44;

    UILabel *sLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, W - 28, 18)];
    sLbl.text = JSTR(@"使用スタミナ上限 (任意)", @"Max Stamina to Use (Optional)");
    sLbl.textColor = UIColor.whiteColor;
    sLbl.font = [UIFont boldSystemFontOfSize:12];
    [body addSubview:sLbl]; y += 22;

    UIScrollView *ss = [[UIScrollView alloc] initWithFrame:CGRectMake(14, y, W - 28, 32)];
    ss.showsHorizontalScrollIndicator = NO;
    [body addSubview:ss];
    self.stamScroll = ss; y += 38;

    UITextField *sf = [self makeFieldIn:body frame:CGRectMake(14, y, W - 28, 34) placeholder:JSTR(@"上限スタミナ (空欄/0 = OFF)", @"Custom max stamina (blank or 0 = OFF)")];
    [sf addTarget:self action:@selector(onStamFieldChanged) forControlEvents:UIControlEventEditingChanged];
    self.stamField = sf; y += 44;

    UILabel *rfLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, W - 28, 18)];
    rfLbl.text = JSTR(@"スタミナ自動回復", @"Auto-Refill Stamina");
    rfLbl.textColor = UIColor.whiteColor;
    rfLbl.font = [UIFont boldSystemFontOfSize:12];
    [body addSubview:rfLbl]; y += 22;

    self.bucketBtn = [self makeCheckRowIn:body y:y w:W - 28 action:@selector(onBucketTap)]; y += 30;
    self.rubyBtn = [self makeCheckRowIn:body y:y w:W - 28 action:@selector(onRubyTap)]; y += 36;

    UILabel *mrLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, W - 28, 18)];
    mrLbl.text = JSTR(@"回復に使用するルビー上限", @"Max Rubies to Spend on Refills");
    mrLbl.textColor = UIColor.whiteColor;
    mrLbl.font = [UIFont boldSystemFontOfSize:12];
    [body addSubview:mrLbl];
    self.maxRubyLbl = mrLbl;

    UIScrollView *rubs = [[UIScrollView alloc] initWithFrame:CGRectMake(14, y + 22, W - 28, 32)];
    rubs.showsHorizontalScrollIndicator = NO;
    [body addSubview:rubs];
    self.rubyScroll = rubs;

    UITextField *rubf = [self makeFieldIn:body frame:CGRectMake(14, y + 60, W - 28, 34) placeholder:JSTR(@"500", @"500")];
    [rubf addTarget:self action:@selector(onRubyFieldChanged) forControlEvents:UIControlEventEditingChanged];
    self.rubyField = rubf;

    UILabel *optLbl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, W - 28, 18)];
    optLbl.text = JSTR(@"オプション", @"Options");
    optLbl.textColor = UIColor.whiteColor;
    optLbl.font = [UIFont boldSystemFontOfSize:12];
    [body addSubview:optLbl];
    self.optLbl = optLbl;

    self.force4xBtn = [self makeCheckRowIn:body y:y + 22 w:W - 28 action:@selector(onForce4xTap)];
    self.stepBtn = [self makeCheckRowIn:body y:y + 52 w:W - 28 action:@selector(onStepTap)];
    self.awakeBtn = [self makeCheckRowIn:body y:y + 82 w:W - 28 action:@selector(onAwakeTap)];
    body.contentSize = CGSizeMake(W, y + 120);

    CGFloat ftrY = H - 130;
    UIButton *tBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    tBtn.frame = CGRectMake(14, ftrY, W - 28, 42);
    tBtn.layer.cornerRadius = 10;
    tBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [tBtn addTarget:self action:@selector(onStartStop) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:tBtn];
    self.toggleBtn = tBtn;

    CGFloat halfW = (W - 36) * 0.5;
    UIButton *rstBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    rstBtn.frame = CGRectMake(14, ftrY + 48, halfW, 34);
    [rstBtn setTitle:JSTR(@"ピル位置リセット", @"Reset Pill") forState:UIControlStateNormal];
    [rstBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    rstBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    rstBtn.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    rstBtn.layer.cornerRadius = 8;
    rstBtn.layer.borderWidth = 1;
    rstBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [rstBtn addTarget:self action:@selector(onResetPill) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:rstBtn];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.frame = CGRectMake(22 + halfW, ftrY + 48, halfW, 34);
    [closeBtn setTitle:JSTR(@"閉じる", @"Close") forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    closeBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    closeBtn.layer.cornerRadius = 8;
    closeBtn.layer.borderWidth = 1;
    closeBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [closeBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeBtn];

    UILabel *note = [[UILabel alloc] initWithFrame:CGRectMake(14, ftrY + 88, W - 28, 36)];
    note.numberOfLines = 2;
    note.text = JSTR(@"任意のステージに入る(または戦闘中に切替)後に開始を押してください。敗北・BOX上限・日次上限・設定上限に達すると自動停止します。", @"Enter any stage (or toggle mid-battle), then press Start. Auto-stops on Defeat, Box Full, Daily Cap, or when your run / stamina / Ruby limit is reached.");
    note.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    note.font = [UIFont systemFontOfSize:9.5];
    [card addSubview:note];

    [self reloadUI];
}

- (UITextField *)makeFieldIn:(UIView *)parent frame:(CGRect)f placeholder:(NSString *)ph {
    UITextField *tf = [[UITextField alloc] initWithFrame:f];
    tf.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    tf.textColor = UIColor.whiteColor;
    tf.font = [UIFont systemFontOfSize:12.5];
    tf.keyboardType = UIKeyboardTypeNumberPad;
    tf.layer.cornerRadius = 8;
    tf.layer.borderWidth = 1;
    tf.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, f.size.height)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:ph attributes:@{NSForegroundColorAttributeName: [UIColor colorWithRed:0x64/255.0 green:0x74/255.0 blue:0x8B/255.0 alpha:1.0]}];
    tf.delegate = self;
    [parent addSubview:tf];
    return tf;
}

- (UIButton *)makeCheckRowIn:(UIView *)parent y:(CGFloat)y w:(CGFloat)w action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(14, y, w, 26);
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.titleLabel.font = [UIFont systemFontOfSize:12.5];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}

- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onResetPill {
    if (gArPill) {
        CGRect f = gArPill.frame;
        f.origin = CGPointMake(246.0, 48.0);
        gArPill.frame = f;
        [NSUserDefaults.standardUserDefaults setDouble:246.0 forKey:@"JumputiArPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:48.0 forKey:@"JumputiArPillY"];
    }
}
- (void)onForce4xTap { [self reloadUI]; }
- (void)onAwakeTap {
    UIApplication.sharedApplication.idleTimerDisabled = !UIApplication.sharedApplication.idleTimerDisabled;
    [self reloadUI];
}
- (void)onRunsFieldChanged {
    gArTargetRuns = MAX(0, self.runsField.text.integerValue);
    [self reloadUI];
}
- (void)onStamFieldChanged {
    gArMaxStamina = MAX(0, self.stamField.text.integerValue);
    [self reloadUI];
}
- (void)onRubyFieldChanged {
    gArMaxRubies = MAX(0, self.rubyField.text.integerValue);
    [self reloadUI];
}
- (void)onRubyChip:(UIButton *)sender { gArMaxRubies = sender.tag; [self reloadUI]; }
- (BOOL)textFieldShouldReturn:(UITextField *)textField { [textField resignFirstResponder]; return YES; }
- (void)onStepTap { gArStepDownLaps = !gArStepDownLaps; [self reloadUI]; }
- (void)onBucketTap { gArUseBuckets = !gArUseBuckets; [self reloadUI]; }
- (void)onRubyTap { gArUseRubies = !gArUseRubies; [self reloadUI]; }

- (void)onStartStop {
    if (gArEnabled) {
        gArEnabled = NO;
        gArRetrySent = NO;
        gArWaitingRefill = NO;
        [JumputiAutoRepeatHud refreshUIWithStatus:@"Stopped"];
    } else {
        gArCompleted = 0;
        gArStaminaSpent = 0;
        gArBucketsUsed = 0;
        gArRubiesSpent = 0;
        gArCountedCurrentView = NO;
        gArRetrySent = NO;
        gArWaitingRefill = NO;
        gArResultTimer = 0.0f;
        gArEnabled = YES;
        [JumputiAutoRepeatHud refreshUIWithStatus:@"Armed (4X Auto)"];
    }
    [self reloadUI];
}

- (void)onRunChip:(UIButton *)sender { gArTargetRuns = sender.tag; [self reloadUI]; }
- (void)onStamChip:(UIButton *)sender { gArMaxStamina = sender.tag; [self reloadUI]; }

- (void)reloadUI {
    self.badgeLbl.text = gArEnabled ? @"ON" : @"OFF";
    self.badgeLbl.textColor = gArEnabled ? [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0]
                                         : [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
    self.badgeLbl.layer.borderColor = self.badgeLbl.textColor.CGColor;

    NSString *tgt = (gArTargetRuns == 0) ? @"∞" : [NSString stringWithFormat:@"%ld", (long)gArTargetRuns];
    self.statusLbl.text = [NSString stringWithFormat:JSTR(@"周回: %ld / %@  ·  消費スタミナ: %ld", @"Runs: %ld / %@  ·  Stamina: %ld"),
        (long)gArCompleted, tgt, (long)gArStaminaSpent];

    NSArray *runVals = @[@5, @10, @25, @50, @99, @0];
    for (UIView *v in [self.runsScroll.subviews copy]) [v removeFromSuperview];
    CGFloat rw = MAX(48.0, (self.runsScroll.bounds.size.width - 25.0) / 6.0);
    CGFloat x = 0;
    for (NSNumber *n in runVals) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *t = (n.integerValue == 0) ? @"∞" : n.stringValue;
        [b setTitle:t forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        b.frame = CGRectMake(x, 1, rw, 30);
        b.layer.cornerRadius = 7;
        b.layer.borderWidth = 1;
        BOOL sel = (gArTargetRuns == n.integerValue);
        b.backgroundColor = sel ? [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]
                                : [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
        b.layer.borderColor = sel ? b.backgroundColor.CGColor
                                  : [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
        [b setTitleColor:(sel ? [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] : UIColor.whiteColor) forState:UIControlStateNormal];
        b.tag = n.integerValue;
        [b addTarget:self action:@selector(onRunChip:) forControlEvents:UIControlEventTouchUpInside];
        [self.runsScroll addSubview:b];
        x += rw + 5;
    }
    self.runsScroll.contentSize = CGSizeMake(x, 30);
    if (!self.runsField.isFirstResponder) {
        self.runsField.text = (gArTargetRuns == 0) ? @"" : [NSString stringWithFormat:@"%ld", (long)gArTargetRuns];
    }

    NSArray *stamVals = @[@0, @100, @250, @500, @1000];
    for (UIView *v in [self.stamScroll.subviews copy]) [v removeFromSuperview];
    CGFloat sw = MAX(56.0, (self.stamScroll.bounds.size.width - 20.0) / 5.0);
    x = 0;
    for (NSNumber *n in stamVals) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        NSString *t = (n.integerValue == 0) ? @"OFF" : n.stringValue;
        [b setTitle:t forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        b.frame = CGRectMake(x, 1, sw, 30);
        b.layer.cornerRadius = 7;
        b.layer.borderWidth = 1;
        BOOL sel = (gArMaxStamina == n.integerValue);
        b.backgroundColor = sel ? [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]
                                : [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
        b.layer.borderColor = sel ? b.backgroundColor.CGColor
                                  : [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
        [b setTitleColor:(sel ? [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] : UIColor.whiteColor) forState:UIControlStateNormal];
        b.tag = n.integerValue;
        [b addTarget:self action:@selector(onStamChip:) forControlEvents:UIControlEventTouchUpInside];
        [self.stamScroll addSubview:b];
        x += sw + 5;
    }
    self.stamScroll.contentSize = CGSizeMake(x, 30);
    if (!self.stamField.isFirstResponder) {
        self.stamField.text = (gArMaxStamina == 0) ? @"" : [NSString stringWithFormat:@"%ld", (long)gArMaxStamina];
    }

    // Conditional "Max Rubies to Spend on Refills" section (Android parity)
    CGFloat sectY = CGRectGetMaxY(self.rubyBtn.frame) + 12.0;
    BOOL showRubyLimit = gArUseRubies;
    self.maxRubyLbl.hidden = !showRubyLimit;
    self.rubyScroll.hidden = !showRubyLimit;
    self.rubyField.hidden = !showRubyLimit;
    if (showRubyLimit) {
        self.maxRubyLbl.frame = CGRectMake(14, sectY, self.bodyScroll.bounds.size.width - 28, 18);
        self.rubyScroll.frame = CGRectMake(14, sectY + 22, self.bodyScroll.bounds.size.width - 28, 32);
        self.rubyField.frame = CGRectMake(14, sectY + 60, self.bodyScroll.bounds.size.width - 28, 34);
        NSArray *rubyVals = @[@100, @300, @500, @1000];
        for (UIView *v in [self.rubyScroll.subviews copy]) [v removeFromSuperview];
        CGFloat rbw = MAX(60.0, (self.rubyScroll.bounds.size.width - 15.0) / 4.0);
        CGFloat rx = 0;
        for (NSNumber *n in rubyVals) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            [b setTitle:n.stringValue forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
            b.frame = CGRectMake(rx, 1, rbw, 30);
            b.layer.cornerRadius = 7;
            b.layer.borderWidth = 1;
            BOOL sel = (gArMaxRubies == n.integerValue);
            b.backgroundColor = sel ? [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0]
                                    : [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
            b.layer.borderColor = sel ? b.backgroundColor.CGColor
                                      : [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
            [b setTitleColor:(sel ? [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] : UIColor.whiteColor) forState:UIControlStateNormal];
            b.tag = n.integerValue;
            [b addTarget:self action:@selector(onRubyChip:) forControlEvents:UIControlEventTouchUpInside];
            [self.rubyScroll addSubview:b];
            rx += rbw + 5;
        }
        self.rubyScroll.contentSize = CGSizeMake(rx, 30);
        if (!self.rubyField.isFirstResponder) {
            self.rubyField.text = [NSString stringWithFormat:@"%ld", (long)gArMaxRubies];
        }
        sectY += 106.0;
    }

    CGFloat optW = self.bodyScroll.bounds.size.width - 28.0;
    self.optLbl.frame = CGRectMake(14, sectY, optW, 18);
    self.force4xBtn.frame = CGRectMake(14, sectY + 22, optW, 28);
    self.stepBtn.frame = CGRectMake(14, sectY + 52, optW, 28);
    self.awakeBtn.frame = CGRectMake(14, sectY + 82, optW, 28);
    self.bodyScroll.contentSize = CGSizeMake(self.bodyScroll.bounds.size.width, sectY + 122.0);

    ApplyTealCheckbox(self.bucketBtn, gArUseBuckets, JSTR(@"スタミナドリンクを使用 (+50回復)", @"Use Stamina Buckets (+50 Stam each)"));
    ApplyTealCheckbox(self.rubyBtn, gArUseRubies, JSTR(@"ドリンク不足時はルビーで回復 (100個)", @"Use Rubies after Buckets (100 Rubies / refill)"));
    ApplyTealCheckbox(self.force4xBtn, YES, JSTR(@"戦闘中 4倍速を強制適用", @"Force 4X Speed during battle"));
    ApplyTealCheckbox(self.stepBtn, gArStepDownLaps, JSTR(@"スタミナ不足時に消費倍率(2x/3x/4x)を下げる", @"Step down 2x/3x/4x when low on stamina"));
    ApplyTealCheckbox(self.awakeBtn, UIApplication.sharedApplication.idleTimerDisabled, JSTR(@"周回中は画面スリープを防止", @"Keep screen awake while running"));

    if (gArEnabled) {
        self.toggleBtn.backgroundColor = [UIColor colorWithRed:0xDC/255.0 green:0x26/255.0 blue:0x26/255.0 alpha:1.0];
        [self.toggleBtn setTitle:JSTR(@"オート周回を停止", @"STOP AUTO-REPEAT") forState:UIControlStateNormal];
        [self.toggleBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    } else {
        self.toggleBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
        [self.toggleBtn setTitle:JSTR(@"オート周回を開始", @"START AUTO-REPEAT") forState:UIControlStateNormal];
        [self.toggleBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    }
}
@end

@implementation JumputiAutoRepeatHud
+ (void)installInWindow:(UIWindow *)win {
    if (!win || !win.rootViewController || gArPill) return;
    CGFloat x = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiArPillX"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiArPillX"] : 246.0;
    CGFloat y = [NSUserDefaults.standardUserDefaults objectForKey:@"JumputiArPillY"]
        ? [NSUserDefaults.standardUserDefaults doubleForKey:@"JumputiArPillY"] : 48.0;

    UIButton *pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.frame = CGRectMake(x, y, 134, 26);
    pill.backgroundColor = [UIColor colorWithRed:0.06 green:0.10 blue:0.16 alpha:0.88];
    [pill setTitle:JSTR(@"周回: OFF", @"REPEAT: OFF") forState:UIControlStateNormal];
    [pill setTitleColor:[UIColor colorWithRed:0.58 green:0.64 blue:0.72 alpha:1.0] forState:UIControlStateNormal];
    pill.titleLabel.font = [UIFont boldSystemFontOfSize:10.5];
    pill.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    pill.contentEdgeInsets = UIEdgeInsetsMake(0, 10, 0, 44);
    pill.layer.cornerRadius = 13;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithRed:0.25 green:0.33 blue:0.44 alpha:0.9].CGColor;
    [pill addTarget:self action:@selector(openModal) forControlEvents:UIControlEventTouchUpInside];

    UIButton *stopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    stopBtn.frame = CGRectMake(92, 3, 38, 20);
    stopBtn.backgroundColor = [UIColor colorWithRed:0xDC/255.0 green:0x26/255.0 blue:0x26/255.0 alpha:1.0];
    [stopBtn setTitle:JSTR(@"停止", @"STOP") forState:UIControlStateNormal];
    [stopBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    stopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:9.5];
    stopBtn.layer.cornerRadius = 10;
    [stopBtn addTarget:self action:@selector(onStopPillTap) forControlEvents:UIControlEventTouchUpInside];
    [pill addSubview:stopBtn];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    [win.rootViewController.view addSubview:pill];
    pill.hidden = YES;
    gArPill = pill;

    if (!gAtPillBtn) {
        CGRect b = (win.bounds.size.width > 100.0) ? win.bounds : UIScreen.mainScreen.bounds;
        CGFloat atW = MIN(b.size.width * 0.84, 340.0);
        UIButton *atBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        atBtn.frame = CGRectMake((b.size.width - atW) * 0.5, b.size.height * 0.625, atW, 38.0);
        atBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        atBtn.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.95];
        [atBtn setTitle:@"[ Advanced Options ]" forState:UIControlStateNormal];
        [atBtn setTitleColor:[UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0] forState:UIControlStateNormal];
        atBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
        atBtn.layer.cornerRadius = 6.0;
        atBtn.layer.borderWidth = 1.0;
        atBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:0.95].CGColor;
        atBtn.hidden = YES;
        [atBtn addTarget:[JumputiAutoTeamModalVC class] action:@selector(openFromPill) forControlEvents:UIControlEventTouchUpInside];
        [win.rootViewController.view addSubview:atBtn];
        gAtPillBtn = atBtn;
        JLog(@"AT_BTN_INIT frame=(%.1f, %.1f, %.1f, %.1f)", atBtn.frame.origin.x, atBtn.frame.origin.y, atBtn.frame.size.width, atBtn.frame.size.height);
    }
}

+ (void)onPan:(UIPanGestureRecognizer *)pan {
    UIView *v = pan.view;
    UIView *sup = v.superview;
    if (!v || !sup) return;
    CGPoint delta = [pan translationInView:sup];
    [pan setTranslation:CGPointMake(0, 0) inView:sup];
    CGRect f = v.frame;
    f.origin.x = MAX(8.0, MIN(sup.bounds.size.width - f.size.width - 8.0, f.origin.x + delta.x));
    f.origin.y = MAX(32.0, MIN(sup.bounds.size.height - f.size.height - 20.0, f.origin.y + delta.y));
    v.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.x forKey:@"JumputiArPillX"];
        [NSUserDefaults.standardUserDefaults setDouble:f.origin.y forKey:@"JumputiArPillY"];
    }
}

+ (void)onStopPillTap {
    AutoRepeatStopWithReason(JSTR(@"停止", @"Stopped"));
}

+ (void)refreshUIWithStatus:(NSString *)status {
    if (status) gArStatus = [status copy];
    if (gArPill) {
        gArPill.hidden = !gArEnabled;
        if (gArEnabled) {
            NSString *tgt = (gArTargetRuns == 0) ? @"∞" : [NSString stringWithFormat:@"%ld", (long)gArTargetRuns];
            [gArPill setTitle:[NSString stringWithFormat:JSTR(@"周回 %ld/%@", @"REPEAT %ld/%@"), (long)gArCompleted, tgt] forState:UIControlStateNormal];
            [gArPill setTitleColor:[UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0] forState:UIControlStateNormal];
            gArPill.layer.borderColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:0.95].CGColor;
        } else {
            [gArPill setTitle:JSTR(@"周回: OFF", @"REPEAT: OFF") forState:UIControlStateNormal];
            [gArPill setTitleColor:[UIColor colorWithRed:0.58 green:0.64 blue:0.72 alpha:1.0] forState:UIControlStateNormal];
            gArPill.layer.borderColor = [UIColor colorWithRed:0.25 green:0.33 blue:0.44 alpha:0.9].CGColor;
        }
    }
    if (gArModal) [gArModal reloadUI];
}

+ (void)requestRefillNeeded:(NSInteger)needed useBuckets:(BOOL)useBuckets useRubies:(BOOL)useRubies maxRubiesLeft:(NSInteger)maxRubiesLeft {
    [JumputiInventoryHud postToolAction:@"auto_refill_stamina"
                                 values:@{
                                     @"needed_stamina": @(needed),
                                     @"use_buckets": @(useBuckets),
                                     @"use_rubies": @(useRubies),
                                     @"max_rubies": @(maxRubiesLeft)
                                 }
                                   opId:nil
                             completion:^(NSDictionary *resp, NSString *errMsg) {
        gArWaitingRefill = NO;
        if (errMsg || ![resp[@"ok"] boolValue]) {
            NSString *why = errMsg ?: ([resp[@"reason"] isKindOfClass:[NSString class]] ? resp[@"reason"] : @"Low Stamina");
            AutoRepeatStopWithReason([NSString stringWithFormat:@"Stopped: %@", why]);
            return;
        }
        NSInteger newStam = [resp[@"stamina"] respondsToSelector:@selector(integerValue)] ? [resp[@"stamina"] integerValue] : -1;
        NSInteger bkts = [resp[@"buckets_used"] respondsToSelector:@selector(integerValue)] ? [resp[@"buckets_used"] integerValue] : 0;
        NSInteger rubs = [resp[@"rubies_spent"] respondsToSelector:@selector(integerValue)] ? [resp[@"rubies_spent"] integerValue] : 0;
        if (bkts > 0) gArBucketsUsed = gArBucketsUsed + bkts;
        if (rubs > 0) gArRubiesSpent = gArRubiesSpent + rubs;
        if (newStam >= 0) {
            intptr_t slide = _dyld_get_image_vmaddr_slide(0);
            void *player = ((void *(*)(void))((uintptr_t)0x1013032f0 + (uintptr_t)slide))();
            if (player) *(int32_t *)((uint8_t *)player + 0x840) = (int32_t)newStam;
        }
        gArResultTimer = 0.25f;
        [self refreshUIWithStatus:@"Stamina Refilled!"];
    }];
}

+ (void)openModal {
    UIViewController *vc = gLogWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc || [vc isKindOfClass:[JumputiAutoRepeatModalVC class]]) return;
    JumputiAutoRepeatModalVC *modal = [[JumputiAutoRepeatModalVC alloc] init];
    modal.modalPresentationStyle = UIModalPresentationOverFullScreen;
    modal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    gArModal = modal;
    [vc presentViewController:modal animated:YES completion:nil];
}
@end


static NSString *CrashLogPath(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.count > 0 ? [paths[0] stringByAppendingPathComponent:@"last_crash.txt"] : nil;
}

static void WriteCrashSync(NSString *msg) {
    NSString *p = CrashLogPath();
    if (p) [msg writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void SignalHandler(int sig, siginfo_t *info, void *ctx) {
    void *frames[24];
    int n = backtrace(frames, 24);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t fault = info ? (uintptr_t)info->si_addr : 0;
    int code = info ? info->si_code : 0;
    char buf[2048];
    int pos = snprintf(buf, sizeof(buf),
                       "CRASH_SIGNAL=%d code=%d fault=0x%lx slide=0x%lx t=%ld\n",
                       sig, code, (unsigned long)fault, (unsigned long)slide, (long)time(NULL));
    for (int i = 0; i < n && pos < (int)sizeof(buf) - 128; i++) {
        Dl_info di;
        memset(&di, 0, sizeof(di));
        if (dladdr(frames[i], &di) && di.dli_fname) {
            const char *base = strrchr(di.dli_fname, '/');
            base = base ? base + 1 : di.dli_fname;
            uintptr_t rel = (uintptr_t)frames[i] - (uintptr_t)di.dli_fbase;
            const char *sym = di.dli_sname ? di.dli_sname : "";
            uintptr_t symOff = di.dli_saddr ? ((uintptr_t)frames[i] - (uintptr_t)di.dli_saddr) : 0;
            if (sym[0]) {
                pos += snprintf(buf + pos, sizeof(buf) - pos, "  #%02d %s+0x%lx (%s+0x%lx)\n",
                                i, base, (unsigned long)rel, sym, (unsigned long)symOff);
            } else {
                pos += snprintf(buf + pos, sizeof(buf) - pos, "  #%02d %s+0x%lx\n",
                                i, base, (unsigned long)rel);
            }
        } else {
            pos += snprintf(buf + pos, sizeof(buf) - pos, "  #%02d YDS+0x%lx\n",
                            i, (unsigned long)((uintptr_t)frames[i] - (uintptr_t)slide));
        }
    }
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (paths.count > 0) {
        NSString *p = [paths[0] stringByAppendingPathComponent:@"last_crash.txt"];
        FILE *f = fopen(p.UTF8String, "a");
        if (f) { fputs("\n", f); fputs(buf, f); fclose(f); }
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void InstallCrashHandlers(void) {
    NSSetUncaughtExceptionHandler(&UncaughtExceptionHandler);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = SignalHandler;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGABRT, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGTRAP, &sa, NULL);
}

static void AtExitHandler(void) {
    WriteCrashSync(@"PROCESS_EXITED_NORMALLY (atexit)");
}

static void UncaughtExceptionHandler(NSException *ex) {
    WriteCrashSync([NSString stringWithFormat:@"NSException: %@ | %@ | %@", ex.name, ex.reason, ex.callStackSymbols]);
}

// --- fishhook exit / _exit / _Exit / abort / kill to stop LIAPP background kills ---
static void (*orig_exit)(int) = NULL;
static void (*orig_uexit)(int) = NULL;
static void (*orig_Exit)(int) = NULL;
static void (*orig_abort)(void) = NULL;
static int (*orig_kill)(pid_t, int) = NULL;

static uintptr_t UnslidAddr(void *addr) {
    return (uintptr_t)addr - (uintptr_t)_dyld_get_image_vmaddr_slide(0);
}

static void HandleBlockedTermination(const char *fn, int code, void *caller) {
    NSString *msg = [NSString stringWithFormat:@"BLOCKED %s(%d) from 0x%lx (main=%d)",
                     fn, code, (unsigned long)UnslidAddr(caller), [NSThread isMainThread] ? 1 : 0];
    JLog(@"%@", msg);
    if (![NSThread isMainThread]) {
        while (1) { sleep(3600); }
    }
    while (1) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
    }
}

static void hook_exit(int code) { HandleBlockedTermination("exit", code, __builtin_return_address(0)); }
static void hook_uexit(int code) { HandleBlockedTermination("_exit", code, __builtin_return_address(0)); }
static void hook_Exit(int code) { HandleBlockedTermination("_Exit", code, __builtin_return_address(0)); }
static void hook_abort(void) { HandleBlockedTermination("abort", -1, __builtin_return_address(0)); }
static int hook_kill(pid_t pid, int sig) {
    if (pid == getpid() || pid == 0) {
        NSString *msg = [NSString stringWithFormat:@"BLOCKED kill(%d, %d) from 0x%lx",
                         (int)pid, sig, (unsigned long)UnslidAddr(__builtin_return_address(0))];
        WriteCrashSync(msg);
        JLog(@"%@", msg);
        return 0;
    }
    return orig_kill ? orig_kill(pid, sig) : 0;
}

static void InstallExitHooks(void) {
    struct rebinding rebs[] = {
        {"exit", (void *)hook_exit, (void **)&orig_exit},
        {"_exit", (void *)hook_uexit, (void **)&orig_uexit},
        {"_Exit", (void *)hook_Exit, (void **)&orig_Exit},
        {"abort", (void *)hook_abort, (void **)&orig_abort},
        {"kill", (void *)hook_kill, (void **)&orig_kill},
    };
    rebind_main_image(rebs, sizeof(rebs) / sizeof(rebs[0]));
}

static IMP orig_nsThreadExit = NULL;
static void hook_nsThreadExit(id self, SEL _cmd) {
    HandleBlockedTermination("NSThread.exit", 0, __builtin_return_address(0));
}

// --- Phase 5: Auto Team Builder & Named Presets ---

template <typename T>
struct AtVec {
    T *begin;
    T *end;
    T *cap;
};

static AutoTeamSettingsV5 gAtCfg;
static BOOL gAtCfgInited = NO;
static void *gAtDialog = NULL;
static uint64_t gAtGeneration = 0;
static std::vector<std::pair<uint64_t, std::string>> gAtOwnedSeries;

static void EnsureAtCfgInit(void) {
    if (gAtCfgInited) return;
    auto_team_filter_clear_v5(&gAtCfg.main);
    auto_team_filter_clear_v5(&gAtCfg.support);
    gAtCfg.linked = true;
    gAtCfg.mono = false;
    gAtCfg.auto_legend = true;
    gAtCfg.scope = 1;
    gAtCfg.build_target = AT_TARGET_FULL;
    gAtCfg.sort_mode = AT_SORT_NATIVE;
    gAtCfg.element = 0;
    gAtCfgInited = YES;
}

static inline int64_t AtUnitGetId(void *u, intptr_t slide) {
    return ((int64_t (*)(void *))((uintptr_t)0x100dd098c + (uintptr_t)slide))(u);
}
static inline int64_t AtUnitGetBaseId(void *u, intptr_t slide) {
    return ((int64_t (*)(void *))((uintptr_t)0x100dc4d1c + (uintptr_t)slide))(u);
}
static inline int AtUnitGetLevel(void *u, intptr_t slide) {
    return ((int (*)(void *))((uintptr_t)0x100dc4ee0 + (uintptr_t)slide))(u);
}
static inline int AtUnitGetBug(void *u, intptr_t slide) {
    return ((int (*)(void *))((uintptr_t)0x100dd1f00 + (uintptr_t)slide))(u);
}
static inline int AtUnitGetHp(void *u, intptr_t slide) {
    return ((int (*)(void *, bool))((uintptr_t)0x100dda0a4 + (uintptr_t)slide))(u, true);
}
static inline int AtUnitGetAttack(void *u, intptr_t slide) {
    return ((int (*)(void *, bool))((uintptr_t)0x100dda100 + (uintptr_t)slide))(u, true);
}
static inline int AtUnitGetColor(void *u, intptr_t slide) {
    return ((int (*)(void *))((uintptr_t)0x100dd37c4 + (uintptr_t)slide))(u);
}
static inline std::string AtUnitGetPropStr(void *u, const char *k, intptr_t slide) {
    std::string key(k);
    std::string out;
    typedef void (*get_str_fn)(void *, const std::string &);
    // x8 sret ABI on ARM64
    void *fn = (void *)((uintptr_t)0x100732380 + (uintptr_t)slide);
    __asm__ volatile(
        "mov x8, %0\n"
        "mov x0, %1\n"
        "mov x1, %2\n"
        "blr %3\n"
        :
        : "r"(&out), "r"(u), "r"(&key), "r"(fn)
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x30", "memory");
    return out;
}

static bool AtUnitMatches(void *u, const AutoTeamFilterV5 *f, int is_support, intptr_t slide) {
    if (!u || !f) return true;
    uint32_t cid = (uint32_t)AtUnitGetId(u, slide);
    if (f->category_mask != 0) {
        std::string lcat = AtUnitGetPropStr(u, "charaLabelCategoryId", slide);
        uint32_t cm = auto_team_category_from_label(lcat.c_str(), cid);
        if ((cm & f->category_mask) == 0) return false;
    }
    if (f->role_mask != 0) {
        std::string utype = AtUnitGetPropStr(u, "type", slide);
        uint32_t rm = auto_team_role_from_id_or_type(cid, utype.c_str());
        if ((rm & f->role_mask) == 0) return false;
    }
    if (f->series_count > 0) {
        std::string tribe = AtUnitGetPropStr(u, "tribe", slide);
        std::string sub = AtUnitGetPropStr(u, "subTribe", slide);
        std::string tname = AtUnitGetPropStr(u, "tribeName", slide);
        if (!auto_team_matches_tribe_csv_v5(f, tribe.c_str(), sub.c_str()) &&
            !auto_team_matches_tribe_csv_v5(f, tname.c_str(), "")) return false;
    }
    if (auto_team_filter_has_mech_v5(f)) {
        if (!auto_team_unit_matches_mech_v5(cid, f, is_support)) return false;
    }
    return true;
}

static void AtCollectOwnedSeries(void) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    ((void (*)(void))((uintptr_t)0x1013033dc + (uintptr_t)slide))();
    AtVec<void *> *owned = (AtVec<void *> *)((uintptr_t)0x102a31d18 + (uintptr_t)slide);
    if (!owned || !owned->begin || owned->end <= owned->begin) return;
    std::vector<std::pair<uint64_t, std::string>> list;
    auto addName = [&](const std::string &name) {
        if (name.empty()) return;
        uint64_t h = auto_team_fnv1a64(name.c_str(), (uint32_t)name.size());
        for (auto &kv : list) if (kv.first == h) return;
        list.push_back({h, name});
    };
    for (void **p = owned->begin; p < owned->end; ++p) {
        if (!*p) continue;
        std::string t = AtUnitGetPropStr(*p, "tribeName", slide);
        if (t.empty()) t = AtUnitGetPropStr(*p, "tribe", slide);
        addName(t);
    }
    std::sort(list.begin(), list.end(), [](const auto &a, const auto &b) { return a.second < b.second; });
    gAtOwnedSeries = std::move(list);
}

static void AtRunOrigCandidatesFiltered(void *info, const std::vector<void *> &pool, AtVec<void *> *out, intptr_t slide) {
    memset(out, 0, sizeof(*out));
    if (pool.empty()) return;
    AtVec<void *> tmp = { const_cast<void **>(pool.data()), const_cast<void **>(pool.data() + pool.size()), const_cast<void **>(pool.data() + pool.size()) };
    AtVec<void *> *infoPool = (AtVec<void *> *)((uint8_t *)info + 0x40);
    AtVec<void *> orig = *infoPool;
    *infoPool = tmp;
    ((void (*)(AtVec<void *> *, void *))((uintptr_t)0x100e62f10 + (uintptr_t)slide))(out, info);
    *infoPool = orig;
}

static void AtApplyCustomSort(std::vector<void *> &vec, int sort_mode, intptr_t slide) {
    if (sort_mode == AT_SORT_NATIVE || vec.size() <= 1) return;
    std::stable_sort(vec.begin(), vec.end(), [&](void *a, void *b) {
        if (sort_mode == AT_SORT_POWER) {
            int64_t pa = (int64_t)AtUnitGetHp(a, slide) + (int64_t)AtUnitGetAttack(a, slide) * 5 + (int64_t)AtUnitGetLevel(a, slide) * 100;
            int64_t pb = (int64_t)AtUnitGetHp(b, slide) + (int64_t)AtUnitGetAttack(b, slide) * 5 + (int64_t)AtUnitGetLevel(b, slide) * 100;
            return pa > pb;
        }
        if (sort_mode == AT_SORT_LUCK) {
            return AtUnitGetBug(a, slide) > AtUnitGetBug(b, slide);
        }
        if (sort_mode == AT_SORT_BUDDY_CD) {
            uint8_t cda = auto_team_min_buddy_cd_v5((uint32_t)AtUnitGetId(a, slide));
            uint8_t cdb = auto_team_min_buddy_cd_v5((uint32_t)AtUnitGetId(b, slide));
            if (cda != cdb) return cda < cdb;
            return AtUnitGetHp(a, slide) > AtUnitGetHp(b, slide);
        }
        return false;
    });
}

static uint32_t gAtLastMM = 0, gAtLastMF = 0, gAtLastSM = 0, gAtLastSF = 0, gAtLastCap = 16, gAtLastOff = 0;

static void AtBuildTeamInternal(AtVec<void *> *out_vec, void *info, const AutoTeamSettingsV5 &cfg, bool dryRun) {
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    typedef void (*get_cand_fn)(AtVec<void *> *, void *);
    get_cand_fn orig_get_cand = (get_cand_fn)((uintptr_t)0x100e62f10 + (uintptr_t)slide);
    typedef void (*retain_fn)(void *);
    retain_fn cc_retain = (retain_fn)((uintptr_t)0x100521124 + (uintptr_t)slide);
    typedef void (*release_fn)(void *);
    release_fn cc_release = (release_fn)((uintptr_t)0x100521134 + (uintptr_t)slide);

    auto release_vec = [&](AtVec<void *> &v) {
        if (v.begin) {
            ((void (*)(void *))((uintptr_t)0x101e630d8 + (uintptr_t)slide))(v.begin);
        }
        memset(&v, 0, sizeof(v));
    };

    if (!dryRun &&
        auto_team_filter_is_empty_v5(&cfg.main) &&
        auto_team_filter_is_empty_v5(&cfg.support) &&
        !cfg.mono && cfg.sort_mode == AT_SORT_NATIVE &&
        cfg.build_target == AT_TARGET_FULL && cfg.element == 0) {
        orig_get_cand(out_vec, info);
        return;
    }

    ((void (*)(void))((uintptr_t)0x1013033dc + (uintptr_t)slide))();
    AtVec<void *> *owned = (AtVec<void *> *)((uintptr_t)0x102a31d18 + (uintptr_t)slide);
    AtVec<void *> *infoPool = (!dryRun && info) ? (AtVec<void *> *)((uint8_t *)info + 0x40) : nullptr;
    auto is_valid_ptr = [](void *p) -> bool {
        uintptr_t v = (uintptr_t)p;
        return v >= 0x100000000ULL && v < 0x1000000000ULL && (v & 7) == 0;
    };
    std::vector<void *> all_legal;
    if (infoPool && is_valid_ptr(infoPool->begin) && infoPool->end > infoPool->begin) {
        size_t cnt = (size_t)(infoPool->end - infoPool->begin);
        if (cnt > 20000) cnt = 0;
        for (size_t i = 0; i < cnt; ++i) if (is_valid_ptr(infoPool->begin[i])) all_legal.push_back(infoPool->begin[i]);
    } else if (owned && is_valid_ptr(owned->begin) && owned->end > owned->begin) {
        size_t cnt = (size_t)(owned->end - owned->begin);
        if (cnt > 20000) cnt = 0;
        for (size_t i = 0; i < cnt; ++i) if (is_valid_ptr(owned->begin[i])) all_legal.push_back(owned->begin[i]);
    }

    int supPerSlot = *(int32_t *)((uintptr_t)0x102a319f8 + (uintptr_t)slide);
    if (supPerSlot <= 0 || supPerSlot > 3) supPerSlot = 3;
    size_t capacity = (size_t)(4 + 4 * supPerSlot);
    gAtLastCap = (uint32_t)capacity;

    std::vector<void *> locked_mains, locked_supports;
    void *keeper = *(void **)((uint8_t *)info + 0x28);
    int64_t deckIdx = *(int32_t *)((uint8_t *)info + 0x0c);
    if (keeper && deckIdx >= 0) {
        int32_t deckType = *(int32_t *)((uint8_t *)keeper + 0x30);
        AtVec<void *> *teams = ((AtVec<void *> *(*)(int32_t))((uintptr_t)0x1011c54dc + (uintptr_t)slide))(deckType);
        if (teams && teams->begin && (size_t)deckIdx < (size_t)(teams->end - teams->begin)) {
            void *team = teams->begin[deckIdx];
            if (team) {
                void **members = *(void ***)((uint8_t *)team + 0x70);
                if (members) {
                    for (int i = 0; i < 4; ++i) {
                        void *m = members[i];
                        if (!m) continue;
                        void *mu = *(void **)((uint8_t *)m + 0x60);
                        if (mu) locked_mains.push_back(mu);
                        AtVec<void *> *sups = (AtVec<void *> *)((uint8_t *)m + 0x80);
                        if (sups && sups->begin) {
                            for (void **sp = sups->begin; sp < sups->end; ++sp) {
                                if (*sp) locked_supports.push_back(*sp);
                            }
                        }
                    }
                }
            }
        }
    }

    std::vector<void *> final_team;
    auto base_used = [&](int64_t bid) {
        for (void *u : final_team) if (AtUnitGetBaseId(u, slide) == bid) return true;
        return false;
    };
    auto rank_and_add = [&](const std::vector<void *> &pool, size_t max_sz, int sort_mode) {
        if (pool.empty() || final_team.size() >= max_sz) return;
        std::vector<void *> ordered;
        if (dryRun) {
            ordered = pool;
            AtApplyCustomSort(ordered, sort_mode, slide);
        } else {
            AtVec<void *> ranked{};
            AtRunOrigCandidatesFiltered(info, pool, &ranked, slide);
            std::unordered_set<void *> pool_set(pool.begin(), pool.end());
            std::unordered_set<void *> seen_set;
            for (void **p = ranked.begin; p && p < ranked.end; ++p) {
                if (*p && pool_set.count(*p) && seen_set.insert(*p).second) ordered.push_back(*p);
            }
            if (ordered.size() < pool.size()) {
                std::vector<void *> rest;
                for (void *u : pool) if (!seen_set.count(u)) rest.push_back(u);
                AtApplyCustomSort(rest, sort_mode == AT_SORT_NATIVE ? AT_SORT_POWER : sort_mode, slide);
                for (void *u : rest) ordered.push_back(u);
            }
            AtApplyCustomSort(ordered, sort_mode, slide);
            release_vec(ranked);
        }
        for (void *u : ordered) {
            if (final_team.size() >= max_sz) break;
            if (!base_used(AtUnitGetBaseId(u, slide))) final_team.push_back(u);
        }
    };

    JLog(@"AT_BUILD_START target=%d elem=%d sort=%d mono=%d legal=%zu lockedM=%zu lockedS=%zu", cfg.build_target, cfg.element, cfg.sort_mode, cfg.mono ? 1 : 0, all_legal.size(), locked_mains.size(), locked_supports.size());
    std::vector<void *> elem_legal;
    for (void *u : all_legal) {
        if (cfg.element == 0 || AtUnitGetColor(u, slide) == cfg.element) elem_legal.push_back(u);
    }

    gAtLastMM = gAtLastMF = gAtLastSM = gAtLastSF = gAtLastOff = 0;

    // 1. Mains (up to 4)
    if (cfg.build_target == AT_TARGET_SUPPORTS_ONLY && !locked_mains.empty()) {
        final_team = locked_mains;
        gAtLastMM = (uint32_t)locked_mains.size();
    } else {
        std::vector<void *> main_pool;
        for (void *u : elem_legal) {
            if (AtUnitMatches(u, &cfg.main, 0, slide)) main_pool.push_back(u);
        }
        rank_and_add(main_pool, 4, cfg.sort_mode);
        gAtLastMM = (uint32_t)final_team.size();
        size_t prev_fb = final_team.size();
        if (final_team.size() < 4 && cfg.element != 0) rank_and_add(elem_legal, 4, cfg.sort_mode);
        if (final_team.size() < 4) rank_and_add(all_legal, 4, cfg.sort_mode);
        gAtLastMF = (uint32_t)(final_team.size() - prev_fb);
    }

    // 2. Supports (4..capacity-1)
    size_t prev_sup = final_team.size();
    if (cfg.build_target == AT_TARGET_MAINS_ONLY && !locked_supports.empty()) {
        for (void *su : locked_supports) {
            if (final_team.size() < capacity && !base_used(AtUnitGetBaseId(su, slide))) {
                final_team.push_back(su);
            }
        }
        gAtLastSM = (uint32_t)(final_team.size() - prev_sup);
        size_t prev_fb = final_team.size();
        if (final_team.size() < capacity) rank_and_add(all_legal, capacity, cfg.sort_mode);
        gAtLastSF = (uint32_t)(final_team.size() - prev_fb);
    } else if (cfg.mono && final_team.size() == 4) {
        int64_t main_bases[4]; int main_colors[4];
        for (int i = 0; i < 4; ++i) {
            main_bases[i] = AtUnitGetBaseId(final_team[i], slide);
            main_colors[i] = AtUnitGetColor(final_team[i], slide);
        }
        std::vector<void *> models;
        std::vector<MonoCandidate> candidates;
        auto rank_stage = [&](int stage, int color) {
            std::vector<void *> pool;
            for (void *u : all_legal) {
                if (stage < 2 && AtUnitGetColor(u, slide) != color) continue;
                if ((stage == 0 || stage == 2) && !AtUnitMatches(u, &cfg.support, 1, slide)) continue;
                pool.push_back(u);
            }
            std::vector<void *> ordered;
            if (dryRun) {
                ordered = pool;
                AtApplyCustomSort(ordered, cfg.sort_mode, slide);
            } else {
                AtVec<void *> ranked{};
                AtRunOrigCandidatesFiltered(info, pool, &ranked, slide);
                std::unordered_set<void *> pool_set(pool.begin(), pool.end());
                std::unordered_set<void *> seen_set;
                for (void **p = ranked.begin; p && p < ranked.end; ++p) {
                    if (*p && pool_set.count(*p) && seen_set.insert(*p).second) ordered.push_back(*p);
                }
                if (ordered.size() < pool.size()) {
                    std::vector<void *> rest;
                    for (void *u : pool) if (!seen_set.count(u)) rest.push_back(u);
                    AtApplyCustomSort(rest, cfg.sort_mode == AT_SORT_NATIVE ? AT_SORT_POWER : cfg.sort_mode, slide);
                    for (void *u : rest) ordered.push_back(u);
                }
                AtApplyCustomSort(ordered, cfg.sort_mode, slide);
                release_vec(ranked);
            }
            for (void *u : ordered) {
                int idx = (int)models.size();
                models.push_back(u);
                candidates.push_back({ AtUnitGetBaseId(u, slide), AtUnitGetColor(u, slide), stage, idx });
            }
        };
        for (int stage = 0; stage < 2; ++stage) {
            for (int i = 0; i < 4; ++i) {
                bool seen = false;
                for (int j = 0; j < i; ++j) if (main_colors[j] == main_colors[i]) seen = true;
                if (!seen) rank_stage(stage, main_colors[i]);
            }
        }
        rank_stage(2, 0);
        rank_stage(3, 0);
        int selected[12];
        int n = auto_team_mono(candidates.data(), (int)candidates.size(), main_bases, main_colors, (int)capacity - 4, selected);
        for (int i = 0; i < n; ++i) {
            void *u = models[selected[i]];
            final_team.push_back(u);
            if (AtUnitMatches(u, &cfg.support, 1, slide)) ++gAtLastSM;
            else ++gAtLastSF;
            if (AtUnitGetColor(u, slide) != main_colors[i % 4]) ++gAtLastOff;
        }
    } else {
        std::vector<void *> sup_pool;
        for (void *u : elem_legal) {
            if (!base_used(AtUnitGetBaseId(u, slide)) && AtUnitMatches(u, &cfg.support, 1, slide)) {
                sup_pool.push_back(u);
            }
        }
        rank_and_add(sup_pool, capacity, cfg.sort_mode);
        gAtLastSM = (uint32_t)(final_team.size() - prev_sup);
        size_t prev_fb = final_team.size();
        if (final_team.size() < capacity && cfg.element != 0) rank_and_add(elem_legal, capacity, cfg.sort_mode);
        if (final_team.size() < capacity) rank_and_add(all_legal, capacity, cfg.sort_mode);
        gAtLastSF = (uint32_t)(final_team.size() - prev_fb);
    }

    if (dryRun) return;

    memset(out_vec, 0, sizeof(*out_vec));
    size_t n = final_team.size();
    if (n > 0) {
        void **buf = (void **)((void *(*)(size_t))((uintptr_t)0x101e63108 + (uintptr_t)slide))(n * sizeof(void *));
        for (size_t i = 0; i < n; ++i) {
            buf[i] = final_team[i];
        }
        out_vec->begin = buf;
        out_vec->end = buf + n;
        out_vec->cap = buf + n;
    }
    JLog(@"AT_BUILD target=%d elem=%d sort=%d mono=%d -> M=%u+%u S=%u+%u", cfg.build_target, cfg.element, cfg.sort_mode, cfg.mono ? 1 : 0, gAtLastMM, gAtLastMF, gAtLastSM, gAtLastSF);
}

static void hook_at_get_candidates(AtVec<void *> *out_vec, void *info) {
    EnsureAtCfgInit();
    AtBuildTeamInternal(out_vec, info, gAtCfg, false);
}

static void ShowAutoTeamModalFromPill(void);

typedef void (*at_node_onenter_fn)(void *);
typedef void (*at_node_onexit_fn)(void *);
typedef void (*at_open_dialog_fn)(void *, void *);
static at_node_onenter_fn orig_at_dialog_onenter = NULL;
static at_node_onexit_fn orig_at_dialog_onexit = NULL;
static at_open_dialog_fn orig_at_open_dialog = NULL;

static void AtShowPillForDialog(void *node, const char *tag) {
    EnsureAtCfgInit();
    gAtDialog = node;
    gAtGeneration++;
    AtCollectOwnedSeries();
    JLog(@"%s %p (btn=%p)", tag, node, gAtPillBtn);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gAtPillBtn) {
            gAtPillBtn.hidden = NO;
            [gAtPillBtn.superview bringSubviewToFront:gAtPillBtn];
        }
    });
}

static void hook_at_open_dialog(void *dialog, void *parent) {
    if (orig_at_open_dialog) orig_at_open_dialog(dialog, parent);
    AtShowPillForDialog(dialog, "AT_OPEN_DIALOG");
}

static void hook_at_dialog_onenter(void *node) {
    if (orig_at_dialog_onenter) orig_at_dialog_onenter(node);
    AtShowPillForDialog(node, "AT_DIALOG_ENTER");
}

static void hook_at_dialog_onexit(void *node) {
    if (orig_at_dialog_onexit) orig_at_dialog_onexit(node);
    if (node && node == gAtDialog) {
        gAtDialog = NULL;
        JLog(@"AT_DIALOG_EXIT %p", node);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gAtPillBtn) gAtPillBtn.hidden = YES;
        });
    }
}

typedef void (*sf_onenter_fn)(void *dlg);
static sf_onenter_fn orig_sf_onenter = nullptr;

static void hook_sf_onenter(void *dlg) {
    orig_sf_onenter(dlg);
    void *seriesSec = *(void **)((const uint8_t *)dlg + 0x638);
    if (!seriesSec) return;
    void **bBegin = *(void ***)((const uint8_t *)seriesSec + 0x2c8);
    void **bEnd = *(void ***)((const uint8_t *)seriesSec + 0x2d0);
    size_t n = (bBegin && bEnd >= bBegin) ? (size_t)(bEnd - bBegin) : 0;
    for (size_t i = 0; i < n && i < 32; i++) {
        void *b = bBegin[i];
        void *sub = b ? *(void **)((const uint8_t *)b + 0x2d0) : nullptr;
        if (!sub) continue;
        void **cBegin = *(void ***)((const uint8_t *)sub + 0x178);
        void **cEnd = *(void ***)((const uint8_t *)sub + 0x180);
        if (!cBegin || cEnd <= cBegin) continue;
        void *ctrl = cBegin[0];
        if (!ctrl) continue;
        void **vt2a8 = *(void ***)((uint8_t *)ctrl + 0x2a8);
        typedef void (*set_en_fn)(void *, uint8_t);
        ((set_en_fn)vt2a8[0x180 / 8])((uint8_t *)ctrl + 0x2a8, 1);
    }
}

static void InstallAutoTeamHooks(void) {
    EnsureAtCfgInit();
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    uintptr_t *slotPtr = (uintptr_t *)((uintptr_t)0x102a63ff0 + (uintptr_t)slide);
    *slotPtr = (uintptr_t)&hook_at_get_candidates;
    uintptr_t *vt = (uintptr_t *)((uintptr_t)0x1023a2da0 + (uintptr_t)slide);
    orig_at_dialog_onenter = (at_node_onenter_fn)vt[0x320 / 8];
    orig_at_dialog_onexit = (at_node_onexit_fn)vt[0x330 / 8];
    orig_at_open_dialog = (at_open_dialog_fn)vt[0x660 / 8];
    vt[0x320 / 8] = (uintptr_t)&hook_at_dialog_onenter;
    vt[0x330 / 8] = (uintptr_t)&hook_at_dialog_onexit;
    vt[0x660 / 8] = (uintptr_t)&hook_at_open_dialog;
    uintptr_t *sfDlgVt = (uintptr_t *)((uintptr_t)0x102480c30 + (uintptr_t)slide);
    orig_sf_onenter = (sf_onenter_fn)sfDlgVt[0x320 / 8];
    sfDlgVt[0x320 / 8] = (uintptr_t)&hook_sf_onenter;
    JLog(@"AutoTeam RecommendEditDialog open(+0x660)/onEnter(+0x320)/onExit(+0x330) + get_candidates hooks installed");
}

@implementation JumputiAutoTeamModalVC {
    AutoTeamSettingsV5 _draft;
    NSInteger _activeTab; // 0=General, 1=Classes, 2=Mechanics, 3=Series, 4=Presets
    NSInteger _mechGroup; // -1=All, 0..6=group
    NSString *_mechQuery;
    NSString *_seriesQuery;
    UIView *_card;
    UILabel *_scopeBadge;
    UILabel *_previewLbl;
    NSArray<UIButton *> *_targetBtns;
    NSArray<UIButton *> *_tabBtns;
    UIScrollView *_bodyScroll;
    UIStackView *_bodyStack;
}

+ (void)openFromPill {
    ShowAutoTeamModalFromPill();
}

- (AutoTeamFilterV5 *)activeFilter {
    return (_draft.scope == 2 && !_draft.linked) ? &_draft.support : &_draft.main;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    EnsureAtCfgInit();
    _draft = gAtCfg;
    _activeTab = 0;
    _mechGroup = -1;
    _mechQuery = @"";
    _seriesQuery = @"";
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];

    CGFloat W = MIN(self.view.bounds.size.width - 20.0, 420.0);
    CGFloat H = MIN(self.view.bounds.size.height - 64.0, 680.0);
    _card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - W) * 0.5, (self.view.bounds.size.height - H) * 0.5, W, H)];
    _card.backgroundColor = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:0.98];
    _card.layer.cornerRadius = 16;
    _card.layer.borderWidth = 1.5;
    _card.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [self.view addSubview:_card];

    UILabel *ttl = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, W - 150, 24)];
    ttl.text = JSTR(@"おまかせ編成オプション", @"Auto Team Options");
    ttl.font = [UIFont boldSystemFontOfSize:17];
    ttl.textColor = UIColor.whiteColor;
    [_card addSubview:ttl];

    _scopeBadge = [[UILabel alloc] initWithFrame:CGRectMake(W - 134, 12, 120, 24)];
    _scopeBadge.textAlignment = NSTextAlignmentCenter;
    _scopeBadge.font = [UIFont boldSystemFontOfSize:11];
    _scopeBadge.textColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    _scopeBadge.layer.cornerRadius = 12;
    _scopeBadge.layer.borderWidth = 1;
    _scopeBadge.layer.borderColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:0.9].CGColor;
    _scopeBadge.layer.masksToBounds = YES;
    [_card addSubview:_scopeBadge];

    UIView *prevBox = [[UIView alloc] initWithFrame:CGRectMake(14, 42, W - 28, 46)];
    prevBox.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    prevBox.layer.cornerRadius = 8;
    prevBox.layer.borderWidth = 1;
    prevBox.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    [_card addSubview:prevBox];

    _previewLbl = [[UILabel alloc] initWithFrame:CGRectMake(10, 4, W - 48, 38)];
    _previewLbl.numberOfLines = 2;
    _previewLbl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    _previewLbl.textColor = [UIColor colorWithRed:0x4A/255.0 green:0xDE/255.0 blue:0x80/255.0 alpha:1.0];
    [prevBox addSubview:_previewLbl];

    CGFloat tw = (W - 40) / 3.0;
    NSArray *tNames = JumputiIsJapaneseMode()
        ? @[@"全体編成", @"サポートのみ", @"メインのみ"]
        : @[@"Full Team", @"Supports Only", @"Mains Only"];
    NSMutableArray *tArr = [NSMutableArray new];
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14 + (tw + 6) * i, 94, tw, 32);
        b.tag = i;
        b.layer.cornerRadius = 8;
        b.layer.borderWidth = 1;
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [b setTitle:tNames[i] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(onTargetTap:) forControlEvents:UIControlEventTouchUpInside];
        [_card addSubview:b];
        [tArr addObject:b];
    }
    _targetBtns = tArr;

    UIScrollView *tabScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(14, 132, W - 28, 32)];
    tabScroll.showsHorizontalScrollIndicator = NO;
    [_card addSubview:tabScroll];
    NSMutableArray *tbArr = [NSMutableArray new];
    CGFloat tx = 0;
    NSArray *tabTitles = JumputiIsJapaneseMode()
        ? @[@"全般", @"区分・タイプ", @"ギミック", @"作品 (0)", @"プリセット"]
        : @[@"General", @"Classes", @"Mechanics", @"Series (0)", @"Presets"];
    for (NSInteger i = 0; i < 5; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        CGFloat bw = (i == 3) ? 88.0 : 76.0;
        b.frame = CGRectMake(tx, 1, bw, 30);
        b.tag = i;
        b.layer.cornerRadius = 8;
        b.layer.borderWidth = 1;
        b.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [b setTitle:tabTitles[i] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(onTabTap:) forControlEvents:UIControlEventTouchUpInside];
        [tabScroll addSubview:b];
        [tbArr addObject:b];
        tx += bw + 6;
    }
    tabScroll.contentSize = CGSizeMake(tx, 32);
    _tabBtns = tbArr;

    _bodyScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(14, 170, W - 28, H - 226)];
    _bodyScroll.alwaysBounceVertical = YES;
    [_card addSubview:_bodyScroll];

    _bodyStack = [UIStackView new];
    _bodyStack.translatesAutoresizingMaskIntoConstraints = NO;
    _bodyStack.axis = UILayoutConstraintAxisVertical;
    _bodyStack.spacing = 10;
    [_bodyScroll addSubview:_bodyStack];
    [NSLayoutConstraint activateConstraints:@[
        [_bodyStack.topAnchor constraintEqualToAnchor:_bodyScroll.topAnchor constant:4],
        [_bodyStack.leadingAnchor constraintEqualToAnchor:_bodyScroll.leadingAnchor],
        [_bodyStack.trailingAnchor constraintEqualToAnchor:_bodyScroll.trailingAnchor],
        [_bodyStack.bottomAnchor constraintEqualToAnchor:_bodyScroll.bottomAnchor constant:-8],
        [_bodyStack.widthAnchor constraintEqualToAnchor:_bodyScroll.widthAnchor],
    ]];

    CGFloat ftrY = H - 48;
    UIButton *rstBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    rstBtn.frame = CGRectMake(14, ftrY, 76, 36);
    [rstBtn setTitle:JSTR(@"リセット", @"Reset") forState:UIControlStateNormal];
    [rstBtn setTitleColor:[UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0] forState:UIControlStateNormal];
    rstBtn.backgroundColor = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    rstBtn.layer.cornerRadius = 8;
    rstBtn.layer.borderWidth = 1;
    rstBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    rstBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [rstBtn addTarget:self action:@selector(onReset) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:rstBtn];

    UIButton *canBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    canBtn.frame = CGRectMake(96, ftrY, 84, 36);
    [canBtn setTitle:JSTR(@"キャンセル", @"Cancel") forState:UIControlStateNormal];
    [canBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    canBtn.backgroundColor = [UIColor colorWithRed:0x1E/255.0 green:0x29/255.0 blue:0x3B/255.0 alpha:1.0];
    canBtn.layer.cornerRadius = 8;
    canBtn.layer.borderWidth = 1;
    canBtn.layer.borderColor = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0].CGColor;
    canBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [canBtn addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:canBtn];

    UIButton *appBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    appBtn.frame = CGRectMake(186, ftrY, W - 200, 36);
    [appBtn setTitle:JSTR(@"適用して完了", @"APPLY & DONE") forState:UIControlStateNormal];
    [appBtn setTitleColor:[UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0] forState:UIControlStateNormal];
    appBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    appBtn.layer.cornerRadius = 8;
    appBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [appBtn addTarget:self action:@selector(onApply) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:appBtn];

    [self refreshUI];
}

- (void)styleGoldBtn:(UIButton *)b selected:(BOOL)sel {
    UIColor *gold = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
    UIColor *dark = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0];
    UIColor *idle = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    UIColor *brd  = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0];
    b.backgroundColor = sel ? gold : idle;
    b.layer.borderColor = (sel ? gold : brd).CGColor;
    [b setTitleColor:(sel ? dark : UIColor.whiteColor) forState:UIControlStateNormal];
}

- (void)refreshUI {
    if (_draft.linked) _draft.support = _draft.main;
    AutoTeamFilterV5 *f = [self activeFilter];

    _scopeBadge.text = (!_draft.linked && _draft.scope == 2)
        ? JSTR(@"編集中: サポート", @"Editing: Support")
        : JSTR(@"編集中: メイン", @"Editing: Main");

    for (UIButton *b in _targetBtns) [self styleGoldBtn:b selected:(b.tag == _draft.build_target)];

    int mc = 0;
    for (uint32_t i = 0; i < kMechCountV5; i++) {
        if ((f->mech_bits[i >> 6] & (1ULL << (i & 63))) != 0) mc++;
    }
    [_tabBtns[2] setTitle:(mc > 0 ? [NSString stringWithFormat:JSTR(@"ギミック (%d)", @"Mechanics (%d)"), mc] : JSTR(@"ギミック", @"Mechanics")) forState:UIControlStateNormal];
    [_tabBtns[3] setTitle:(f->series_count > 0 ? [NSString stringWithFormat:JSTR(@"作品 (%u)", @"Series (%u)"), f->series_count] : JSTR(@"作品", @"Series")) forState:UIControlStateNormal];
    UIColor *cyan = [UIColor colorWithRed:0x38/255.0 green:0xBD/255.0 blue:0xF8/255.0 alpha:1.0];
    UIColor *dark = [UIColor colorWithRed:0x0F/255.0 green:0x17/255.0 blue:0x2A/255.0 alpha:1.0];
    UIColor *idle = [UIColor colorWithRed:0x0B/255.0 green:0x12/255.0 blue:0x20/255.0 alpha:1.0];
    UIColor *brd  = [UIColor colorWithRed:0x33/255.0 green:0x41/255.0 blue:0x55/255.0 alpha:1.0];
    for (UIButton *b in _tabBtns) {
        BOOL sel = (b.tag == _activeTab);
        b.backgroundColor = sel ? cyan : idle;
        b.layer.borderColor = (sel ? cyan : brd).CGColor;
        [b setTitleColor:(sel ? dark : UIColor.whiteColor) forState:UIControlStateNormal];
    }

    if (gAtDialog) {
        void *info = *(void **)((uint8_t *)gAtDialog + 0x5c8);
        if (info) {
            AtVec<void *> dummy{};
            AtBuildTeamInternal(&dummy, info, _draft, true);
        }
    }
    _previewLbl.text = [NSString stringWithFormat:JSTR(@"メイン: %u/4 · サポート: %u/%u · 予備: M %u, S %u · 別属性: %u\nレジェンド: %@", @"Main: %u/4 · Support: %u/%u · Fallback: M %u, S %u · Off-color: %u\nLegend: %@"),
                        gAtLastMM, gAtLastSM, (gAtLastCap > 4 ? gAtLastCap - 4 : 12), gAtLastMF, gAtLastSF, gAtLastOff,
                        _draft.auto_legend ? JSTR(@"自動最適", @"Auto-Best") : JSTR(@"現在を維持", @"Keep Current")];

    for (UIView *v in [_bodyStack.arrangedSubviews copy]) {
        [_bodyStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    auto addSecLbl = ^(NSString *txt) {
        UILabel *l = [UILabel new];
        l.text = txt;
        l.font = [UIFont boldSystemFontOfSize:12];
        l.textColor = [UIColor colorWithRed:0x94/255.0 green:0xA3/255.0 blue:0xB8/255.0 alpha:1.0];
        [_bodyStack addArrangedSubview:l];
    };
    auto addBtnRow = ^(NSArray<NSString *> *titles, NSInteger selMaskOrIdx, BOOL isMask, SEL sel) {
        UIStackView *row = [UIStackView new];
        row.distribution = UIStackViewDistributionFillEqually;
        row.spacing = 6;
        [row.heightAnchor constraintEqualToConstant:32].active = YES;
        for (NSUInteger i = 0; i < titles.count; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            b.tag = (NSInteger)i;
            b.layer.cornerRadius = 7;
            b.layer.borderWidth = 1;
            b.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
            [b setTitle:titles[i] forState:UIControlStateNormal];
            BOOL s = isMask ? (i == 0 ? (selMaskOrIdx == 0) : ((selMaskOrIdx & (1 << (i - 1))) != 0))
                            : ((NSInteger)i == selMaskOrIdx);
            [self styleGoldBtn:b selected:s];
            [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
            [row addArrangedSubview:b];
        }
        [_bodyStack addArrangedSubview:row];
    };
    auto addCheck = ^(BOOL on, NSString *title, SEL sel, NSInteger tag) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = tag;
        b.titleLabel.numberOfLines = 2;
        b.titleLabel.font = [UIFont systemFontOfSize:12.5];
        ApplyTealCheckbox(b, on, title);
        [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
        [_bodyStack addArrangedSubview:b];
    };

    if (_draft.build_target == 1 || _draft.build_target == 2) {
        UILabel *hint = [UILabel new];
        hint.numberOfLines = 2;
        hint.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        hint.textColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:0.95];
        hint.text = (_draft.build_target == 1)
            ? JSTR(@"サポートのみ: 現在のメイン4体を固定し、サポート12枠のみを再編成します。", @"Supports Only: Locks your current 4 Mains and rebuilds only the 12 Support slots.")
            : JSTR(@"メインのみ: 現在のサポートを維持し、メイン4枠のみを再編成します。", @"Mains Only: Keeps your current Supports and rebuilds only the 4 Main slots.");
        [_bodyStack addArrangedSubview:hint];
    }

    if (_activeTab == 0) {
        addSecLbl(JSTR(@"クイック属性フィルター", @"Quick Element Filter"));
        addBtnRow(JumputiIsJapaneseMode() ? @[@"全て", @"赤", @"緑", @"青", @"黄"] : @[@"All", @"Red", @"Green", @"Blue", @"Yellow"], _draft.element, NO, @selector(onElemTap:));

        addSecLbl(JSTR(@"編集中の枠", @"Filter Slot Being Edited"));
        UIStackView *scRow = [UIStackView new];
        scRow.distribution = UIStackViewDistributionFillEqually;
        scRow.spacing = 8;
        [scRow.heightAnchor constraintEqualToConstant:32].active = YES;
        UIButton *bm = [UIButton buttonWithType:UIButtonTypeSystem];
        bm.layer.cornerRadius = 7; bm.layer.borderWidth = 1; bm.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        [bm setTitle:JSTR(@"編集中: メイン", @"Editing: Main") forState:UIControlStateNormal];
        [self styleGoldBtn:bm selected:(_draft.linked || _draft.scope == 1)];
        [bm addTarget:self action:@selector(onScopeMain) forControlEvents:UIControlEventTouchUpInside];
        UIButton *bs = [UIButton buttonWithType:UIButtonTypeSystem];
        bs.layer.cornerRadius = 7; bs.layer.borderWidth = 1; bs.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        [bs setTitle:JSTR(@"編集中: サポート", @"Editing: Support") forState:UIControlStateNormal];
        [self styleGoldBtn:bs selected:(!_draft.linked && _draft.scope == 2)];
        [bs addTarget:self action:@selector(onScopeSup) forControlEvents:UIControlEventTouchUpInside];
        [scRow addArrangedSubview:bm]; [scRow addArrangedSubview:bs];
        [_bodyStack addArrangedSubview:scRow];

        addSecLbl(JSTR(@"オプション", @"Options"));
        addCheck(_draft.linked, JSTR(@"メインとサポートの条件を連動", @"Link Main & Support Filters"), @selector(onOptCheck:), 1);
        addCheck(_draft.mono, JSTR(@"同属性サポート (メインの色に合わせる)", @"Mono Support (match each Main's color)"), @selector(onOptCheck:), 2);
        addCheck(_draft.auto_legend, JSTR(@"最適レジェンド自動装備", @"Auto-Equip Best Legend Summon (stage & team synergy)"), @selector(onOptCheck:), 3);
        addCheck(f->smart_slot_skills != 0, JSTR(@"枠別スキル判定 (メイン:必殺+特性 / サポート:友情)", @"Smart Skill Slot (Ult+Passive for Main / Buddy Skill for Support)"), @selector(onOptCheck:), 4);
        addCheck(f->mech_match_all != 0, JSTR(@"選択した全ギミックに一致 (OFF=いずれか)", @"Require ALL selected Mechanics (off = match ANY)"), @selector(onOptCheck:), 5);

        addSecLbl(JSTR(@"優先順位", @"Sort Priority"));
        NSArray *sNames = JumputiIsJapaneseMode()
            ? @[@"標準スマート", @"戦力優先", @"運優先", @"友情ターン短縮"]
            : @[@"Native Smart", @"Highest Power", @"Highest Luck", @"Short Buddy CD"];
        for (int r = 0; r < 2; r++) {
            UIStackView *sr = [UIStackView new];
            sr.distribution = UIStackViewDistributionFillEqually;
            sr.spacing = 8;
            [sr.heightAnchor constraintEqualToConstant:34].active = YES;
            for (int c = 0; c < 2; c++) {
                NSInteger idx = r * 2 + c;
                UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
                b.tag = idx;
                b.layer.cornerRadius = 8; b.layer.borderWidth = 1; b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
                [b setTitle:sNames[idx] forState:UIControlStateNormal];
                [self styleGoldBtn:b selected:(_draft.sort_mode == idx)];
                [b addTarget:self action:@selector(onSortTap:) forControlEvents:UIControlEventTouchUpInside];
                [sr addArrangedSubview:b];
            }
            [_bodyStack addArrangedSubview:sr];
        }
    } else if (_activeTab == 1) {
        addSecLbl(JSTR(@"区分 / レアリティ", @"Category / Batch"));
        addBtnRow(JumputiIsJapaneseMode() ? @[@"全て", @"限定", @"無双", @"伝説"] : @[@"All", @"Limited", @"Musou", @"Densetsu"], f->category_mask, YES, @selector(onCatTap:));
        UIStackView *c2 = [UIStackView new];
        c2.distribution = UIStackViewDistributionFillEqually; c2.spacing = 6;
        [c2.heightAnchor constraintEqualToConstant:32].active = YES;
        NSArray *c2n = JumputiIsJapaneseMode() ? @[@"ヒーロー", @"イベント", @"季節", @"恒常"] : @[@"Hero", @"Event", @"Seasonal", @"Standard"];
        for (int i = 0; i < 4; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            b.tag = i + 4; b.layer.cornerRadius = 7; b.layer.borderWidth = 1; b.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
            [b setTitle:c2n[i] forState:UIControlStateNormal];
            [self styleGoldBtn:b selected:((f->category_mask & (1u << (i + 3))) != 0)];
            [b addTarget:self action:@selector(onCatTap:) forControlEvents:UIControlEventTouchUpInside];
            [c2 addArrangedSubview:b];
        }
        [_bodyStack addArrangedSubview:c2];

        addSecLbl(JSTR(@"キャラタイプ", @"Character Role"));
        addBtnRow(JumputiIsJapaneseMode() ? @[@"全て", @"攻撃", @"バランス"] : @[@"All", @"Attack", @"Balance"], f->role_mask, YES, @selector(onRoleTap:));
        UIStackView *r2 = [UIStackView new];
        r2.distribution = UIStackViewDistributionFillEqually; r2.spacing = 6;
        [r2.heightAnchor constraintEqualToConstant:32].active = YES;
        NSArray *r2n = JumputiIsJapaneseMode() ? @[@"回復", @"体力", @"テクニック"] : @[@"Heal", @"HP", @"Technical"];
        for (int i = 0; i < 3; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
            b.tag = i + 3; b.layer.cornerRadius = 7; b.layer.borderWidth = 1; b.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
            [b setTitle:r2n[i] forState:UIControlStateNormal];
            [self styleGoldBtn:b selected:((f->role_mask & (1u << (i + 2))) != 0)];
            [b addTarget:self action:@selector(onRoleTap:) forControlEvents:UIControlEventTouchUpInside];
            [r2 addArrangedSubview:b];
        }
        [_bodyStack addArrangedSubview:r2];
    } else if (_activeTab == 2) {
        UIStackView *sRow = [UIStackView new];
        sRow.spacing = 6;
        [sRow.heightAnchor constraintEqualToConstant:34].active = YES;
        UITextField *tf = [[UITextField alloc] init];
        tf.backgroundColor = idle; tf.layer.cornerRadius = 8; tf.layer.borderWidth = 1; tf.layer.borderColor = brd.CGColor;
        tf.textColor = UIColor.whiteColor; tf.font = [UIFont systemFontOfSize:12.5];
        NSString *mPh = [NSString stringWithFormat:JSTR(@"%uギミックを検索 (例: 出血, ガード, 虹)..", @"Search %u mechanics (e.g. Bleed, Guard, Rainbow).."), kMechCountV5];
        tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:mPh attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.55 alpha:1.0]}];
        tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 32)];
        tf.leftViewMode = UITextFieldViewModeAlways;
        tf.text = _mechQuery;
        tf.returnKeyType = UIReturnKeySearch;
        [tf addTarget:self action:@selector(onMechSearchChanged:) forControlEvents:UIControlEventEditingChanged];
        [tf addTarget:self action:@selector(onSearchSubmit:) forControlEvents:UIControlEventEditingDidEndOnExit];
        [sRow addArrangedSubview:tf];

        UIButton *clr = [UIButton buttonWithType:UIButtonTypeSystem];
        clr.backgroundColor = idle; clr.layer.cornerRadius = 8; clr.layer.borderWidth = 1; clr.layer.borderColor = brd.CGColor;
        clr.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [clr setTitle:[NSString stringWithFormat:JSTR(@"解除 (%d)", @"Clear (%d)"), mc] forState:UIControlStateNormal];
        [clr setTitleColor:[UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0] forState:UIControlStateNormal];
        [clr.widthAnchor constraintEqualToConstant:72].active = YES;
        [clr addTarget:self action:@selector(onClearMech) forControlEvents:UIControlEventTouchUpInside];
        [sRow addArrangedSubview:clr];
        [_bodyStack addArrangedSubview:sRow];

        UIScrollView *gScroll = [UIScrollView new];
        gScroll.showsHorizontalScrollIndicator = NO;
        [gScroll.heightAnchor constraintEqualToConstant:32].active = YES;
        CGFloat gx = 0;
        for (int g = -1; g < 7; g++) {
            NSString *gt = (g < 0) ? JSTR(@"全て", @"All Groups") : [NSString stringWithUTF8String:kMechGroupNamesV5[g]];
            CGFloat gw = MAX(60.0, gt.length * 7.2 + 20.0);
            UIButton *gb = [UIButton buttonWithType:UIButtonTypeSystem];
            gb.frame = CGRectMake(gx, 1, gw, 28);
            gb.tag = g;
            gb.layer.cornerRadius = 7; gb.layer.borderWidth = 1; gb.titleLabel.font = [UIFont boldSystemFontOfSize:11];
            [gb setTitle:gt forState:UIControlStateNormal];
            [self styleGoldBtn:gb selected:(_mechGroup == g)];
            [gb addTarget:self action:@selector(onMechGroupChip:) forControlEvents:UIControlEventTouchUpInside];
            [gScroll addSubview:gb];
            gx += gw + 6;
        }
        gScroll.contentSize = CGSizeMake(gx, 32);
        [_bodyStack addArrangedSubview:gScroll];

        NSString *mq = [_mechQuery ?: @"" lowercaseString];
        for (uint32_t i = 0; i < kMechCountV5; i++) {
            if (_mechGroup >= 0 && kMechMetaV5[i].group_idx != _mechGroup) continue;
            NSString *mn = [NSString stringWithUTF8String:kMechMetaV5[i].name];
            if (mq.length > 0 && ![mn.lowercaseString containsString:mq]) continue;
            BOOL on = ((f->mech_bits[i >> 6] & (1ULL << (i & 63))) != 0);
            addCheck(on, mn, @selector(onMechRowTap:), (NSInteger)i);
        }
    } else if (_activeTab == 3) {
        if (gAtOwnedSeries.empty()) AtCollectOwnedSeries();
        UIStackView *sRow = [UIStackView new];
        sRow.spacing = 6;
        [sRow.heightAnchor constraintEqualToConstant:34].active = YES;
        UITextField *tf = [[UITextField alloc] init];
        tf.backgroundColor = idle; tf.layer.cornerRadius = 8; tf.layer.borderWidth = 1; tf.layer.borderColor = brd.CGColor;
        tf.textColor = UIColor.whiteColor; tf.font = [UIFont systemFontOfSize:12.5];
        tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:JSTR(@"作品名を検索 (例: BLEACH, ONE PIECE)...", @"Search series (e.g. BLEACH, ONE PIECE)...") attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.55 alpha:1.0]}];
        tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 32)];
        tf.leftViewMode = UITextFieldViewModeAlways;
        tf.text = _seriesQuery;
        tf.returnKeyType = UIReturnKeySearch;
        [tf addTarget:self action:@selector(onSeriesSearchChanged:) forControlEvents:UIControlEventEditingChanged];
        [tf addTarget:self action:@selector(onSearchSubmit:) forControlEvents:UIControlEventEditingDidEndOnExit];
        [sRow addArrangedSubview:tf];

        UIButton *clr = [UIButton buttonWithType:UIButtonTypeSystem];
        clr.backgroundColor = idle; clr.layer.cornerRadius = 8; clr.layer.borderWidth = 1; clr.layer.borderColor = brd.CGColor;
        clr.titleLabel.font = [UIFont boldSystemFontOfSize:11.5];
        [clr setTitle:[NSString stringWithFormat:JSTR(@"解除 (%u/%zu)", @"Clear (%u/%zu)"), f->series_count, gAtOwnedSeries.size()] forState:UIControlStateNormal];
        [clr setTitleColor:[UIColor colorWithRed:0xF8/255.0 green:0x71/255.0 blue:0x71/255.0 alpha:1.0] forState:UIControlStateNormal];
        [clr.widthAnchor constraintEqualToConstant:88].active = YES;
        [clr addTarget:self action:@selector(onClearSeries) forControlEvents:UIControlEventTouchUpInside];
        [sRow addArrangedSubview:clr];
        [_bodyStack addArrangedSubview:sRow];

        NSString *sq = [_seriesQuery ?: @"" lowercaseString];
        for (size_t i = 0; i < gAtOwnedSeries.size(); i++) {
            uint64_t h = gAtOwnedSeries[i].first;
            NSString *sn = [NSString stringWithUTF8String:gAtOwnedSeries[i].second.c_str()];
            if (sq.length > 0 && ![sn.lowercaseString containsString:sq]) continue;
            BOOL on = (auto_team_filter_has_series_v5(f, h) != 0);
            addCheck(on, sn, @selector(onSeriesRowTap:), (NSInteger)i);
        }
    } else if (_activeTab == 4) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSArray *items = [ud arrayForKey:@"AutoTeamPresets_named_presets_v1"] ?: @[];
        UIButton *saveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        saveBtn.backgroundColor = [UIColor colorWithRed:0xF5/255.0 green:0xC5/255.0 blue:0x42/255.0 alpha:1.0];
        saveBtn.layer.cornerRadius = 8;
        [saveBtn.heightAnchor constraintEqualToConstant:36].active = YES;
        [saveBtn setTitle:[NSString stringWithFormat:JSTR(@"+ 現在の設定を保存 (%lu/10)", @"+ Save Current Settings (%lu/10)"), (unsigned long)items.count] forState:UIControlStateNormal];
        [saveBtn setTitleColor:dark forState:UIControlStateNormal];
        saveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12.5];
        [saveBtn addTarget:self action:@selector(onSavePreset) forControlEvents:UIControlEventTouchUpInside];
        [_bodyStack addArrangedSubview:saveBtn];
        for (NSUInteger i = 0; i < items.count; i++) {
            NSDictionary *it = items[i];
            UIButton *pb = [UIButton buttonWithType:UIButtonTypeSystem];
            pb.tag = (NSInteger)i;
            pb.backgroundColor = idle; pb.layer.cornerRadius = 8; pb.layer.borderWidth = 1; pb.layer.borderColor = brd.CGColor;
            [pb.heightAnchor constraintEqualToConstant:36].active = YES;
            [pb setTitle:(it[@"name"] ?: @"Preset") forState:UIControlStateNormal];
            [pb setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            pb.titleLabel.font = [UIFont boldSystemFontOfSize:12.5];
            [pb addTarget:self action:@selector(onPresetItemTap:) forControlEvents:UIControlEventTouchUpInside];
            [_bodyStack addArrangedSubview:pb];
        }
    }
}

- (void)onTabTap:(UIButton *)b { _activeTab = b.tag; [self refreshUI]; }
- (void)onScopeMain { _draft.scope = 1; [self refreshUI]; }
- (void)onScopeSup { _draft.linked = false; _draft.scope = 2; [self refreshUI]; }
- (void)onOptCheck:(UIButton *)b {
    AutoTeamFilterV5 *f = [self activeFilter];
    if (b.tag == 1) _draft.linked = !_draft.linked;
    else if (b.tag == 2) _draft.mono = !_draft.mono;
    else if (b.tag == 3) _draft.auto_legend = !_draft.auto_legend;
    else if (b.tag == 4) f->smart_slot_skills ^= 1;
    else if (b.tag == 5) f->mech_match_all ^= 1;
    if (_draft.linked) _draft.support = _draft.main;
    [self refreshUI];
}
- (void)onTargetTap:(UIButton *)b {
    _draft.build_target = (int)b.tag;
    if (b.tag == 1) { _draft.linked = false; _draft.scope = 2; }
    else if (b.tag == 2) { _draft.linked = false; _draft.scope = 1; }
    [self refreshUI];
}
- (void)onElemTap:(UIButton *)b { _draft.element = (int)b.tag; [self refreshUI]; }
- (void)onSortTap:(UIButton *)b { _draft.sort_mode = (int)b.tag; [self refreshUI]; }
- (void)onCatTap:(UIButton *)b {
    AutoTeamFilterV5 *f = [self activeFilter];
    if (b.tag == 0) f->category_mask = 0;
    else f->category_mask ^= (1u << (b.tag - 1));
    [self refreshUI];
}
- (void)onRoleTap:(UIButton *)b {
    AutoTeamFilterV5 *f = [self activeFilter];
    if (b.tag == 0) f->role_mask = 0;
    else f->role_mask ^= (1u << (b.tag - 1));
    [self refreshUI];
}
- (void)onClearMech { memset([self activeFilter]->mech_bits, 0, sizeof([self activeFilter]->mech_bits)); [self refreshUI]; }
- (void)onClearSeries { [self activeFilter]->series_count = 0; [self refreshUI]; }
- (void)onSeriesRowTap:(UIButton *)b {
    if (b.tag >= 0 && (size_t)b.tag < gAtOwnedSeries.size()) {
        auto_team_filter_toggle_series_v5([self activeFilter], gAtOwnedSeries[b.tag].first);
        [self refreshUI];
    }
}
- (void)onMechGroupChip:(UIButton *)b { _mechGroup = b.tag; [self refreshUI]; }
- (void)onMechSearchChanged:(UITextField *)tf { _mechQuery = tf.text ?: @""; }
- (void)onSeriesSearchChanged:(UITextField *)tf { _seriesQuery = tf.text ?: @""; }
- (void)onSearchSubmit:(UITextField *)tf { [tf resignFirstResponder]; [self refreshUI]; }
- (void)onMechRowTap:(UIButton *)b {
    if (b.tag >= 0 && (uint32_t)b.tag < kMechCountV5) {
        auto_team_filter_toggle_mech_v5([self activeFilter], (uint32_t)b.tag);
        [self refreshUI];
    }
}

- (void)onSavePreset {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *items = [([ud arrayForKey:@"AutoTeamPresets_named_presets_v1"] ?: @[]) mutableCopy];
    if (items.count >= 10) return;
    std::string curEnc = at_encode_v5(_draft);
    NSString *curStr = [NSString stringWithUTF8String:curEnc.c_str()];
    UIAlertController *prompt = [UIAlertController alertControllerWithTitle:JSTR(@"プリセット保存", @"Save Preset") message:JSTR(@"プリセット名を入力してください", @"Enter preset name") preferredStyle:UIAlertControllerStyleAlert];
    [prompt addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = JSTR(@"プリセット名", @"Preset name"); }];
    [prompt addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [prompt addAction:[UIAlertAction actionWithTitle:JSTR(@"保存", @"Save") style:UIAlertActionStyleDefault handler:^(UIAlertAction *b) {
        NSString *nm = [prompt.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (nm.length > 0) {
            [items addObject:@{@"name": nm, @"settings": curStr}];
            [ud setObject:items forKey:@"AutoTeamPresets_named_presets_v1"];
            [ud synchronize];
            [self refreshUI];
        }
    }]];
    [self presentViewController:prompt animated:YES completion:nil];
}

- (void)onPresetItemTap:(UIButton *)b {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *items = [([ud arrayForKey:@"AutoTeamPresets_named_presets_v1"] ?: @[]) mutableCopy];
    if (b.tag < 0 || (NSUInteger)b.tag >= items.count) return;
    NSDictionary *it = items[b.tag];
    NSString *nm = it[@"name"] ?: @"Preset";
    std::string curEnc = at_encode_v5(_draft);
    NSString *curStr = [NSString stringWithUTF8String:curEnc.c_str()];
    UIAlertController *sub = [UIAlertController alertControllerWithTitle:nm message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sub addAction:[UIAlertAction actionWithTitle:JSTR(@"読み込み", @"Load") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *val = it[@"settings"];
        AutoTeamSettingsV5 decoded;
        if (val && at_decode_v5(val.UTF8String, decoded)) {
            _draft = decoded;
            [self refreshUI];
        }
    }]];
    [sub addAction:[UIAlertAction actionWithTitle:JSTR(@"現在の設定で上書き", @"Overwrite with Current") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        items[b.tag] = @{@"name": nm, @"settings": curStr};
        [ud setObject:items forKey:@"AutoTeamPresets_named_presets_v1"];
        [ud synchronize];
        [self refreshUI];
    }]];
    [sub addAction:[UIAlertAction actionWithTitle:JSTR(@"削除", @"Delete") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [items removeObjectAtIndex:b.tag];
        [ud setObject:items forKey:@"AutoTeamPresets_named_presets_v1"];
        [ud synchronize];
        [self refreshUI];
    }]];
    [sub addAction:[UIAlertAction actionWithTitle:JSTR(@"キャンセル", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sub animated:YES completion:nil];
}

- (void)onReset {
    auto_team_filter_clear_v5(&_draft.main);
    auto_team_filter_clear_v5(&_draft.support);
    _draft.linked = true;
    _draft.mono = false;
    _draft.auto_legend = true;
    _draft.build_target = AT_TARGET_FULL;
    _draft.sort_mode = AT_SORT_NATIVE;
    _draft.element = 0;
    [self refreshUI];
}

- (void)onApply {
    if (_draft.linked) _draft.support = _draft.main;
    gAtCfg = _draft;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

static void ShowAutoTeamModalFromPill(void) {
    JLog(@"AT_MODAL_OPEN dialog=%p", gAtDialog);
    UIViewController *top = gLogWindow.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || [top isKindOfClass:[JumputiAutoTeamModalVC class]]) return;
    JumputiAutoTeamModalVC *vc = [JumputiAutoTeamModalVC new];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [top presentViewController:vc animated:YES completion:nil];
}

__attribute__((constructor))
static void JumputiENInit(void) {
    gLogQueue = dispatch_queue_create("com.jumputien.log", DISPATCH_QUEUE_SERIAL);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    for (NSString *k in @[@"CRBV", @"CRBV_R", @"PVP_CYCLE_STASHED_DATA",
                          @"70dbaf73c15096c5963fb6117d37b29d975499e56633d9722a19d44f1ae8e2b",
                          @"0ec2cef3b9d146773484ecee6c7c103dc70c48ec37cd182e0a086b7fb1de69b"]) {
        if ([ud objectForKey:k]) {
            [ud removeObjectForKey:k];
            JLog(@"CLEARED_UD %@", k);
        }
    }
    [ud synchronize];
    NSString *prevCrash = CrashLogPath() ? [NSString stringWithContentsOfFile:CrashLogPath() encoding:NSUTF8StringEncoding error:nil] : nil;
    if (prevCrash.length > 0) {
        gLastCrashSnapshot = [prevCrash copy];
        JLog(@"PREV_CRASH: %@", prevCrash);
        [[NSFileManager defaultManager] removeItemAtPath:CrashLogPath() error:nil];
    }
    InstallCrashHandlers();
    atexit(AtExitHandler);
    InstallExitHooks();

    NSArray *appLangs = JumputiIsJapaneseMode() ? @[@"ja"] : @[@"en"];
    [[NSUserDefaults standardUserDefaults] setObject:appLangs forKey:@"AppleLanguages"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    StubObjCClass("Liapp");
    StubObjCClass("LiappOrder");
    StubObjCClass("DC79211D00C077DCC2BBFD23A33D4BFB");

    Class sessCls = [NSURLSession class];
    SwizzleInstance(sessCls, @selector(dataTaskWithRequest:), (IMP)hook_dataTaskWithRequest, &orig_dataTaskWithRequest);
    SwizzleInstance(sessCls, @selector(dataTaskWithRequest:completionHandler:), (IMP)hook_dataTaskWithRequestCompletion, &orig_dataTaskWithRequestCompletion);
    SwizzleInstance(sessCls, @selector(dataTaskWithURL:), (IMP)hook_dataTaskWithURL, &orig_dataTaskWithURL);
    SwizzleInstance(sessCls, @selector(dataTaskWithURL:completionHandler:), (IMP)hook_dataTaskWithURLCompletion, &orig_dataTaskWithURLCompletion);
    SwizzleInstance(sessCls, @selector(downloadTaskWithRequest:), (IMP)hook_downloadTaskWithRequest, &orig_downloadTaskWithRequest);
    SwizzleInstance(sessCls, @selector(downloadTaskWithRequest:completionHandler:), (IMP)hook_downloadTaskWithRequestCompletion, &orig_downloadTaskWithRequestCompletion);
    SwizzleInstance(sessCls, @selector(downloadTaskWithURL:), (IMP)hook_downloadTaskWithURL, &orig_downloadTaskWithURL);
    SwizzleInstance(sessCls, @selector(downloadTaskWithURL:completionHandler:), (IMP)hook_downloadTaskWithURLCompletion, &orig_downloadTaskWithURLCompletion);

    Class connCls = [NSURLConnection class];
    SwizzleClass(connCls, @selector(sendAsynchronousRequest:queue:completionHandler:), (IMP)hook_sendAsync, &orig_sendAsync);
    SwizzleClass(connCls, @selector(sendSynchronousRequest:returningResponse:error:), (IMP)hook_sendSync, &orig_sendSync);
    SwizzleInstance(connCls, @selector(initWithRequest:delegate:), (IMP)hook_connInitDelegate, &orig_connInitDelegate);
    SwizzleInstance(connCls, @selector(initWithRequest:delegate:startImmediately:), (IMP)hook_connInitDelegateStart, &orig_connInitDelegateStart);
    SwizzleClass(connCls, @selector(connectionWithRequest:delegate:), (IMP)hook_connWithRequest, &orig_connWithRequest);

    SwizzleInstance([UIViewController class], @selector(presentViewController:animated:completion:), (IMP)hook_presentViewController, &orig_presentViewController);
    SwizzleClass([NSThread class], @selector(exit), (IMP)hook_nsThreadExit, &orig_nsThreadExit);

    Class neloCls = objc_getClass("NeloLog");
    if (neloCls) {
        SwizzleClass(neloCls, @selector(sendLog:withLogLevel:errorCode:withMessage:atLocation:), (IMP)hook_neloSendLog, &orig_neloSendLog);
        SwizzleClass(neloCls, @selector(errorWithInstance:withErrorCode:withMessage:atLocation:), (IMP)hook_neloErr, &orig_neloErr);
        SwizzleClass(neloCls, @selector(warnWithInstance:withErrorCode:withMessage:atLocation:), (IMP)hook_neloWarn, &orig_neloWarn);
    }

    InitCdnAssetCache();
    InstallFileUtilsHooks();
    InstallDiagHooks();
    InstallSSPlayerHooks();
    InstallAutoRepeatHooks();
    InstallAutoTeamHooks();
#if !defined(NO_RT_PVP)
    InstallRealtimePvpHooks();
    if (RtPvpEnabled()) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSURL *hu = [NSURL URLWithString:[EffectiveGameOrigin() stringByAppendingString:@"/health"]];
            if (hu) {
                NSMutableURLRequest *hr = [NSMutableURLRequest requestWithURL:hu cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:4.0];
                [[[NSURLSession sharedSession] dataTaskWithRequest:hr completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    NSInteger sc = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
                    JLog(@"RTPVP_HEALTH origin=%@ status=%ld err=%@", EffectiveGameOrigin(), (long)sc, e.localizedDescription ?: @"none");
                    (void)d;
                }] resume];
            }
        });
    }
#endif
    EnsureMasterDatabaseReady();
    JLog(@"JumputiEN v0.74 initialized (bundle=%@ rtpvp=%d)", NSBundle.mainBundle.bundleIdentifier, RtPvpEnabled() ? 1 : 0);
    for (int delaySec : {2, 5, 12}) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delaySec * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            InstallCrashHandlers();
        });
    }
    [JumputiLogOverlay install];
    StartForceKillMonitor();
#if !defined(NO_RT_PVP)
    [JumputiRtPvpHud installIfNeeded];
#endif
}
