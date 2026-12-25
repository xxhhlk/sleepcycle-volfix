// SleepCycleVolFix — Phase 2
// 修复 Sleep Cycle (6.22.40, iOS 13) 停止闹钟后不还原媒体音量的 bug。
//
// 第一阶段已证实的行为：
//   - 响铃时 App 通过隐藏 MPVolumeSlider 把系统媒体音量设为 0.700
//   - 贪睡时 App 自己会还原到监测开始时的原音量
//   - 停止时 App 不还原；停止的可辨识信号是 GMApp.SleepViewController 消失
//     （伴随 GMApp.StartAlarmViewController 出现 / 播放停止 / 会话释放），
//     贪睡与解锁都不会触发页面切换
//
// 本插件逻辑：
//   1. 监测开始（会话激活 / SleepVC 出现）记录当前输出设备与媒体音量（按设备建表）
//   2. 监测中、响铃前的路由切换补记新设备的音量
//   3. 响铃/贪睡期间只观察，不干预
//   4. 停止（本次监测响过铃 + SleepVC 消失）时：
//        - 当前输出是内置扬声器 -> 媒体音量设 0
//        - 其他设备且有该设备的记录 -> 恢复记录值
//        - 无记录 / 无法确认输出 -> 不改
//   5. 处理完清空本次状态，防重复

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>
#import <stdarg.h>
#import <unistd.h>
#import <sys/time.h>
#import <dispatch/dispatch.h>

#pragma mark - 日志

static NSString *gLogPath = nil;
static NSString *gLogMirror = nil;

static void FIXEnsureLogPath(void) {
    if (gLogPath) return;
    NSArray<NSString *> *cands = @[
        @"/var/mobile/Library/Logs/SleepCycleVolFix.log",
        @"/var/mobile/Documents/SleepCycleVolFix.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SleepCycleVolFix.log"],
        @"/tmp/SleepCycleVolFix.log",
    ];
    for (NSString *p in cands) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        FILE *f = fopen(p.fileSystemRepresentation, "a");
        if (f) {
            fclose(f);
            gLogPath = p;
            break;
        }
    }
    if (!gLogPath) gLogPath = @"/dev/null";
    NSString *containerPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SleepCycleVolFix.log"];
    if (![gLogPath isEqualToString:containerPath]) gLogMirror = containerPath;
}

static void FIXLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    FIXEnsureLogPath();
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%m-%d %H:%M:%S", &tmv);
    NSString *line = [NSString stringWithFormat:@"%s.%03d p%d %@\n",
                      ts, (int)(tv.tv_usec / 1000), getpid(), msg];
    const char *c = line.UTF8String;
    FILE *f = fopen(gLogPath.fileSystemRepresentation, "a");
    if (f) { fwrite(c, 1, strlen(c), f); fclose(f); }
    if (gLogMirror) {
        FILE *m = fopen(gLogMirror.fileSystemRepresentation, "a");
        if (m) { fwrite(c, 1, strlen(c), m); fclose(m); }
    }
}

#pragma mark - AVSystemController（运行时取，不链接私有框架）

static Class FIXAVSystemControllerClass(void) {
    Class c = objc_getClass("AVSystemController");
    if (!c) {
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
        c = objc_getClass("AVSystemController");
    }
    return c;
}

static id FIXSharedAVSystemController(void) {
    static id svc = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = FIXAVSystemControllerClass();
        SEL sel = NSSelectorFromString(@"sharedAVSystemController");
        if (cls && [cls respondsToSelector:sel]) {
            svc = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
        }
    });
    return svc;
}

static BOOL FIXGetMediaVolume(float *outVol) {
    id svc = FIXSharedAVSystemController();
    if (!svc) return NO;
    SEL sel = NSSelectorFromString(@"getVolume:forCategory:");
    if (![svc respondsToSelector:sel]) return NO;
    float v = -1.0f;
    BOOL ok = ((BOOL (*)(id, SEL, float *, id))objc_msgSend)(svc, sel, &v, @"Audio/Video");
    if (!ok) return NO;
    if (outVol) *outVol = v;
    return YES;
}

static BOOL FIXSetMediaVolume(float v) {
    id svc = FIXSharedAVSystemController();
    if (!svc) return NO;
    SEL sel = NSSelectorFromString(@"setVolumeTo:forCategory:");
    if (![svc respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL, float, id))objc_msgSend)(svc, sel, v, @"Audio/Video");
}

#pragma mark - 会话状态（全部在主线程访问）

static NSMutableDictionary<NSString *, NSNumber *> *gRouteVolumes = nil; // 设备 -> 原音量
static NSString *gRouteType = nil;   // 最近已知输出 portType
static NSString *gRouteKey = nil;    // portType|UID
static BOOL gMonitoring = NO;        // 监测中（SleepVC 显示）
static BOOL gAlarmSeen = NO;         // 本次监测已响过铃（此后不再记录新设备音量）
static BOOL gHandled = NO;           // 本次停止已处理
static NSUInteger gSession = 0;      // 会话序号（作废过期的延迟回调）
static float gAlarmTarget = -1.0f;   // App 响铃时设置的目标音量（学习得到）
static float gLastSliderWrite = -1.0f; // 最近一次 App 主动写滑杆的值
static NSTimeInterval gLastSliderWriteAt = 0;
static BOOL gPostAlarm = NO;         // 停止时输出非扬声器：等路由回扬声器后收尾

static void FIXUpdateRoute(void) {
    AVAudioSessionPortDescription *out = [AVAudioSession sharedInstance].currentRoute.outputs.firstObject;
    if (!out) return; // 保留上次已知路由
    gRouteType = out.portType ?: @"";
    NSString *uid = out.UID.length ? out.UID : (out.portName ?: @"?");
    gRouteKey = [NSString stringWithFormat:@"%@|%@", gRouteType, uid];
}

static void FIXCaptureVolume(NSString *why) {
    FIXUpdateRoute();
    float v = -1;
    if (FIXGetMediaVolume(&v)) {
        if (gRouteKey) gRouteVolumes[gRouteKey] = @(v);
        FIXLog(@"CAPTURE(%@) route=%@ vol=%.3f", why, gRouteKey ?: @"?", v);
    } else {
        FIXLog(@"CAPTURE(%@) route=%@ vol=? (read failed)", why, gRouteKey ?: @"?");
    }
}

static void FIXResetSession(NSString *why) {
    FIXLog(@"RESET(%@)", why);
    [gRouteVolumes removeAllObjects];
    gRouteType = nil;
    gRouteKey = nil;
    gMonitoring = NO;
    gAlarmSeen = NO;
    gHandled = NO;
}

static void FIXPerformStopRestore(void) {
    if (gHandled) return;
    if (!gAlarmSeen) {
        FIXLog(@"STOP: no alarm in this session -> leave volume alone");
        FIXResetSession(@"stop-without-alarm");
        return;
    }
    gHandled = YES;

    if (!gRouteType.length) FIXUpdateRoute();
    BOOL speaker = [gRouteType isEqualToString:AVAudioSessionPortBuiltInSpeaker];
    float target = -1.0f;
    if (speaker) {
        target = 0.0f;
        FIXLog(@"STOP: output=Speaker -> target 0.000");
    } else if (gRouteKey && gRouteVolumes[gRouteKey]) {
        target = [gRouteVolumes[gRouteKey] floatValue];
        FIXLog(@"STOP: output=%@ -> restore recorded %.3f", gRouteKey, target);
    } else {
        FIXLog(@"STOP: output=%@ has no recorded volume -> leave unchanged", gRouteKey ?: @"?");
    }

    if (target >= 0.0f) {
        BOOL ok = FIXSetMediaVolume(target);
        float after = -1;
        FIXGetMediaVolume(&after);
        FIXLog(@"STOP: setMediaVolume(%.3f) ok=%d now=%.3f", target, (int)ok, after);
    }

    // 停止在非扬声器上：闹钟可能把自己的目标音量留在了扬声器路由的记忆里，
    // 断开设备后扬声器会带着这个值回来。挂一次性的收尾，等路由回扬声器时比对。
    if (!speaker && gAlarmTarget > 0.0f) {
        gPostAlarm = YES;
        FIXLog(@"POST-ALARM armed (target=%.3f), will sanitize speaker on next speaker route", gAlarmTarget);
    }

    FIXResetSession(@"stop-handled");
}

static void FIXScheduleFallbackStop(NSString *why, double delay) {
    if (!gAlarmSeen || gHandled) return;
    NSUInteger s = gSession;
    FIXLog(@"%@ -> fallback stop timer %.1fs", why, delay);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (s != gSession || !gAlarmSeen || gHandled) return;
        FIXPerformStopRestore();
    });
}

static void FIXOnSleepVCAppear(void) {
    gSession++;
    gMonitoring = YES;
    gAlarmSeen = NO;
    gHandled = NO;
    gAlarmTarget = -1.0f;
    gLastSliderWrite = -1.0f;
    gLastSliderWriteAt = 0;
    gPostAlarm = NO;
    [gRouteVolumes removeAllObjects];
    gRouteType = nil;
    gRouteKey = nil;
    FIXLog(@"MONITORING START (SleepViewController appear)");
    FIXCaptureVolume(@"monitoring-start");
}

static void FIXOnSleepVCDisappear(void) {
    if (!gMonitoring) return;
    gMonitoring = NO;
    FIXLog(@"SleepViewController disappear (alarmSeen=%d)", (int)gAlarmSeen);
    if (!gAlarmSeen) {
        FIXResetSession(@"monitoring-cancelled");
        return;
    }
    NSUInteger s = gSession;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (s != gSession || !gAlarmSeen || gHandled) return;
        FIXPerformStopRestore();
    });
}

static void FIXOnStartAlarmVCAppear(void) {
    if (!gAlarmSeen || gHandled) return;
    FIXScheduleFallbackStop(@"StartAlarmVC appear", 0.8);
}

#pragma mark - 观察者

@interface FIXObserver : NSObject
+ (instancetype)shared;
- (void)start;
@end

@implementation FIXObserver {
    BOOL _started;
}

+ (instancetype)shared {
    static FIXObserver *o;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ o = [FIXObserver new]; });
    return o;
}

- (void)start {
    if (_started) return;
    _started = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onRouteChange:)
                                                 name:AVAudioSessionRouteChangeNotification
                                               object:nil];
    FIXSharedAVSystemController();
}

- (void)onRouteChange:(NSNotification *)n {
    dispatch_async(dispatch_get_main_queue(), ^{
        FIXUpdateRoute();
        FIXLog(@"ROUTE-CHANGE -> %@", gRouteKey ?: @"?");
        if (gMonitoring && !gAlarmSeen && !gHandled) {
            FIXCaptureVolume(@"route-change");
            return;
        }
        // 停止后设备断开、路由回内置扬声器：若带出的是闹钟目标音量则归 0，其他值不动
        if (!gMonitoring && gPostAlarm && !gHandled &&
            [gRouteType isEqualToString:AVAudioSessionPortBuiltInSpeaker] && gAlarmTarget > 0.0f) {
            float v = -1;
            if (FIXGetMediaVolume(&v)) {
                if (fabsf(v - gAlarmTarget) <= 0.03f) {
                    BOOL ok = FIXSetMediaVolume(0.0f);
                    float after = -1;
                    FIXGetMediaVolume(&after);
                    FIXLog(@"POST-ALARM: speaker came back with %.3f (== alarm target) -> set 0.000 ok=%d now=%.3f",
                           v, (int)ok, after);
                } else {
                    FIXLog(@"POST-ALARM: speaker came back with %.3f (target %.3f mismatch) -> leave",
                           v, gAlarmTarget);
                }
                gPostAlarm = NO;
            }
        }
    });
}

@end

#pragma mark - Hooks

%hook AVAudioSession

- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    BOOL ret = %orig;
    FIXLog(@"SESSION setActive(%d) ret=%d", (int)active, (int)ret);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (active) {
            if (!gAlarmSeen) {
                gSession++;
                gHandled = NO;
                gMonitoring = NO;
                [gRouteVolumes removeAllObjects];
                FIXCaptureVolume(@"session-activated");
            }
        } else {
            FIXScheduleFallbackStop(@"SESSION deactivated", 1.2);
        }
    });
    return ret;
}

- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    BOOL ret = %orig;
    FIXLog(@"SESSION setActive(%d,opt=%lu) ret=%d", (int)active, (unsigned long)options, (int)ret);
    if (!active) {
        dispatch_async(dispatch_get_main_queue(), ^{
            FIXScheduleFallbackStop(@"SESSION deactivated", 1.2);
        });
    }
    return ret;
}

%end

%hook AVAudioEngine

- (BOOL)startAndReturnError:(NSError **)error {
    BOOL ret = %orig;
    FIXLog(@"ENGINE start ret=%d", (int)ret);
    return ret;
}

- (void)stop {
    %orig;
    FIXLog(@"ENGINE stop");
}

%end

%hook AVAudioPlayer

- (BOOL)play {
    BOOL ret = %orig;
    NSString *fn = self.url.lastPathComponent ?: @"";
    BOOL alarmLike = [[fn lowercaseString] containsString:@"alarm"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gMonitoring || alarmLike) {
            if (!gAlarmSeen) {
                // 响铃前 App 刚写过滑杆（如 0.7）→ 学习为闹钟目标音量
                NSTimeInterval now = [NSDate date].timeIntervalSince1970;
                if (gLastSliderWrite > 0.05f && now - gLastSliderWriteAt < 1.5) {
                    gAlarmTarget = gLastSliderWrite;
                    FIXLog(@"ALARM start file=%@ (monitoring=%d) target=%.3f", fn, (int)gMonitoring, gAlarmTarget);
                } else {
                    FIXLog(@"ALARM start file=%@ (monitoring=%d) target=?", fn, (int)gMonitoring);
                }
            }
            gAlarmSeen = YES;
        }
    });
    return ret;
}

- (void)stop {
    %orig;
    FIXLog(@"PLAYER stop (alarmSeen=%d handled=%d)", (int)gAlarmSeen, (int)gHandled);
}

%end

%hook UIViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NSString *cn = NSStringFromClass([self class]);
    if ([cn isEqualToString:@"GMApp.SleepViewController"]) {
        FIXOnSleepVCAppear();
    } else if ([cn isEqualToString:@"GMApp.StartAlarmViewController"]) {
        FIXOnStartAlarmVCAppear();
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    NSString *cn = NSStringFromClass([self class]);
    if ([cn isEqualToString:@"GMApp.SleepViewController"]) {
        FIXOnSleepVCDisappear();
    }
}

%end

static BOOL FIXSliderInsideMPVolumeView(UISlider *slider) {
    UIView *v = slider;
    for (int i = 0; i < 12 && v; i++) {
        if ([NSStringFromClass(v.class) containsString:@"MPVolumeView"]) return YES;
        v = v.superview;
    }
    return NO;
}

%hook UISlider

- (void)setValue:(float)value animated:(BOOL)animated {
    if (FIXSliderInsideMPVolumeView(self)) {
        FIXLog(@"MPVOLSLIDER setValue(%.3f, anim=%d)", value, (int)animated);
        if (!animated) {
            dispatch_async(dispatch_get_main_queue(), ^{
                gLastSliderWrite = value;
                gLastSliderWriteAt = [NSDate date].timeIntervalSince1970;
            });
        }
    }
    %orig;
}

- (void)setValue:(float)value {
    if (FIXSliderInsideMPVolumeView(self)) {
        FIXLog(@"MPVOLSLIDER setValue(%.3f)", value);
        dispatch_async(dispatch_get_main_queue(), ^{
            gLastSliderWrite = value;
            gLastSliderWriteAt = [NSDate date].timeIntervalSince1970;
        });
    }
    %orig;
}

%end

#pragma mark - 入口

%ctor {
    @autoreleasepool {
        %init(_ungrouped);
        FIXEnsureLogPath();
        gRouteVolumes = [NSMutableDictionary new];
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
        NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
        FIXLog(@"===== SleepCycleVolFix 0.1.1 | pid=%d bundle=%@ ver=%@(%@) log=%@ mirror=%@",
               getpid(),
               info[@"CFBundleIdentifier"] ?: @"?",
               info[@"CFBundleShortVersionString"] ?: @"?",
               info[@"CFBundleVersion"] ?: @"?",
               gLogPath, gLogMirror ?: @"(none)");
        [[FIXObserver shared] start];
    }
}
