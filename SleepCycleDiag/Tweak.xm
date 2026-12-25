// SleepCycleDiag — Phase 1 诊断插件（只读）
// 注入 Sleep Cycle 进程，只记录音频会话 / 路由 / 系统音量 / UI 动作 / 通知调度等事件，
// 不改任何音量、音频会话或 App 状态。所有 hook 均调用 %orig。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UserNotifications/UserNotifications.h>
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
static NSTimeInterval gLoadTime = 0;

// 优先持久路径（/tmp 会被 respring / 清理工具清空）；容器 Documents 兜底。
static void SCDEnsureLogPath(void) {
    if (gLogPath) return;
    NSArray<NSString *> *cands = @[
        @"/var/mobile/Library/Logs/SleepCycleDiag.log",
        @"/var/mobile/Documents/SleepCycleDiag.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SleepCycleDiag.log"],
        @"/tmp/SleepCycleDiag.log",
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
    // 容器内镜像一份，防止主路径被清理工具误删后丢数据
    NSString *containerPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/SleepCycleDiag.log"];
    if (![gLogPath isEqualToString:containerPath]) gLogMirror = containerPath;
}

static void SCDWriteLine(NSString *msg) {
    SCDEnsureLogPath();
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%m-%d %H:%M:%S", &tmv);
    double rel = gLoadTime > 0 ? (tv.tv_sec + tv.tv_usec / 1000000.0 - gLoadTime) : 0.0;
    NSString *line = [NSString stringWithFormat:@"%s.%03d +%9.2f p%d %@\n",
                      ts, (int)(tv.tv_usec / 1000), rel, getpid(), msg];
    FILE *f = fopen(gLogPath.fileSystemRepresentation, "a");
    if (f) {
        const char *c = line.UTF8String;
        fwrite(c, 1, strlen(c), f);
        fclose(f);
    }
    if (gLogMirror) {
        FILE *m = fopen(gLogMirror.fileSystemRepresentation, "a");
        if (m) {
            const char *c2 = line.UTF8String;
            fwrite(c2, 1, strlen(c2), m);
            fclose(m);
        }
    }
    NSLog(@"[SleepCycleDiag] %@", msg);
}

static void SCDLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    SCDWriteLine(msg);
}

#pragma mark - 音频状态

// AVSystemController 在 MediaPlayer(私有类) 里，运行时取，不链接。
static Class SCDAVSystemControllerClass(void) {
    Class c = objc_getClass("AVSystemController");
    if (!c) {
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
        c = objc_getClass("AVSystemController");
    }
    return c;
}

static id SCDSharedAVSystemController(void) {
    static id svc = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = SCDAVSystemControllerClass();
        SEL sel = NSSelectorFromString(@"sharedAVSystemController");
        if (cls && [cls respondsToSelector:sel]) {
            svc = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
        }
    });
    return svc;
}

// 读取当前媒体音量（Audio/Video 类别）
static BOOL SCDGetMediaVolume(float *outVol, NSString **outCat) {
    id svc = SCDSharedAVSystemController();
    if (!svc) return NO;
    SEL sel = NSSelectorFromString(@"getVolume:forCategory:");
    if (![svc respondsToSelector:sel]) return NO;
    float v = -1.0f;
    BOOL ok = ((BOOL (*)(id, SEL, float *, id))objc_msgSend)(svc, sel, &v, @"Audio/Video");
    if (!ok) return NO;
    if (outVol) *outVol = v;
    if (outCat) *outCat = @"Audio/Video";
    return YES;
}

static NSString *SCDPortDesc(AVAudioSessionPortDescription *p) {
    if (!p) return @"-";
    return [NSString stringWithFormat:@"%@/'%@'", p.portType, p.portName];
}

static NSString *SCDRouteDesc(AVAudioSessionRouteDescription *r) {
    if (!r) return @"(nil)";
    NSMutableArray<NSString *> *outs = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in r.outputs) [outs addObject:SCDPortDesc(p)];
    NSMutableArray<NSString *> *ins = [NSMutableArray array];
    for (AVAudioSessionPortDescription *p in r.inputs) [ins addObject:SCDPortDesc(p)];
    return [NSString stringWithFormat:@"out[%@] in[%@]",
            [outs componentsJoinedByString:@","], [ins componentsJoinedByString:@","]];
}

static NSString *SCDRouteReasonName(NSNumber *n) {
    if (!n) return @"?";
    switch ((AVAudioSessionRouteChangeReason)n.unsignedIntegerValue) {
        case AVAudioSessionRouteChangeReasonUnknown: return @"Unknown";
        case AVAudioSessionRouteChangeReasonNewDeviceAvailable: return @"NewDeviceAvailable";
        case AVAudioSessionRouteChangeReasonOldDeviceUnavailable: return @"OldDeviceUnavailable";
        case AVAudioSessionRouteChangeReasonCategoryChange: return @"CategoryChange";
        case AVAudioSessionRouteChangeReasonOverride: return @"Override";
        case AVAudioSessionRouteChangeReasonWakeFromSleep: return @"WakeFromSleep";
        case AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory: return @"NoSuitableRoute";
        case AVAudioSessionRouteChangeReasonRouteConfigurationChange: return @"RouteConfigChange";
        default: return [NSString stringWithFormat:@"%lu", (unsigned long)n.unsignedIntegerValue];
    }
}

static NSString *SCDStateLine(void) {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    float vol = -1;
    BOOL vok = SCDGetMediaVolume(&vol, NULL);
    return [NSString stringWithFormat:@"cat=%@ mode=%@ other=%d mediaVol=%@ route=%@",
            s.category ?: @"nil",
            s.mode ?: @"nil",
            (int)[s isOtherAudioPlaying],
            vok ? [NSString stringWithFormat:@"%.3f", vol] : @"?",
            SCDRouteDesc(s.currentRoute)];
}

#pragma mark - 事件观察

@interface SCDObserver : NSObject
+ (instancetype)shared;
- (void)start;
@end

@implementation SCDObserver {
    BOOL _started;
}

+ (instancetype)shared {
    static SCDObserver *o;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ o = [SCDObserver new]; });
    return o;
}

- (void)start {
    if (_started) return;
    _started = YES;

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserver:self selector:@selector(onRouteChange:) name:AVAudioSessionRouteChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    [nc addObserver:self selector:@selector(onSessionMisc:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [nc addObserver:self selector:@selector(onSessionMisc:) name:AVAudioSessionMediaServicesWereLostNotification object:nil];
    [nc addObserver:self selector:@selector(onSessionMisc:) name:AVAudioSessionSilenceSecondaryAudioHintNotification object:nil];

    [nc addObserver:self selector:@selector(onVolumeNote:) name:@"AVSystemController_SystemVolumeDidChangeNotification" object:nil];
    [nc addObserver:self selector:@selector(onVolumeNote:) name:@"AVSystemController_EffectiveVolumeDidChangeNotification" object:nil];

    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationDidFinishLaunchingNotification object:nil];
    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onAppEvent:) name:UIApplicationWillTerminateNotification object:nil];

    [nc addObserver:self selector:@selector(onProtectedData:) name:UIApplicationProtectedDataWillBecomeUnavailable object:nil];
    [nc addObserver:self selector:@selector(onProtectedData:) name:UIApplicationProtectedDataDidBecomeAvailable object:nil];

    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneWillConnectNotification object:nil];
    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneDidDisconnectNotification object:nil];
    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneWillDeactivateNotification object:nil];
    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneDidActivateNotification object:nil];
    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(onSceneEvent:) name:UISceneDidEnterBackgroundNotification object:nil];

    // 建 AVSystemController 客户端，才会收到系统音量通知
    SCDSharedAVSystemController();

    SCDLog(@"observers installed | %@", SCDStateLine());
}

- (void)onRouteChange:(NSNotification *)n {
    NSDictionary *u = n.userInfo ?: @{};
    SCDLog(@"ROUTE-CHANGE reason=%@ prev=%@ now=%@ | %@",
           SCDRouteReasonName(u[AVAudioSessionRouteChangeReasonKey]),
           SCDRouteDesc(u[AVAudioSessionRouteChangePreviousRouteKey]),
           SCDRouteDesc([AVAudioSession sharedInstance].currentRoute),
           SCDStateLine());
}

- (void)onInterruption:(NSNotification *)n {
    NSDictionary *u = n.userInfo ?: @{};
    NSUInteger type = [u[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    NSNumber *opt = u[AVAudioSessionInterruptionOptionKey];
    SCDLog(@"INTERRUPTION %@ options=%@ | %@",
           type == AVAudioSessionInterruptionTypeBegan ? @"Began" : @"Ended",
           opt, SCDStateLine());
}

- (void)onSessionMisc:(NSNotification *)n {
    SCDLog(@"SESSION-EVENT %@ | %@", n.name, SCDStateLine());
}

- (void)onVolumeNote:(NSNotification *)n {
    NSDictionary *u = n.userInfo ?: @{};
    NSNumber *vol = u[@"AVSystemController_AudioVolumeNotificationParameter"];
    NSString *cat = u[@"AVSystemController_AudioCategoryNotificationParameter"];
    NSString *reason = u[@"AVSystemController_AudioVolumeChangeReasonNotificationParameter"];
    SCDLog(@"VOLUME %@ vol=%@ cat=%@ reason=%@ | %@",
           n.name, vol, cat, reason ?: u.description, SCDStateLine());
}

- (void)onAppEvent:(NSNotification *)n {
    SCDLog(@"APP %@ state=%ld | %@",
           n.name, (long)[UIApplication sharedApplication].applicationState, SCDStateLine());
}

- (void)onProtectedData:(NSNotification *)n {
    BOOL avail = [n.name isEqualToString:UIApplicationProtectedDataDidBecomeAvailable];
    SCDLog(@"PROTECTED-DATA %@ (=device %@) | %@",
           avail ? @"available" : @"unavailable",
           avail ? @"unlocked" : @"locked", SCDStateLine());
}

- (void)onSceneEvent:(NSNotification *)n {
    SCDLog(@"SCENE %@ | %@", n.name, SCDStateLine());
}

@end

#pragma mark - UI 信号过滤

static BOOL SCDIsInteresting(NSString *s) {
    if (s.length == 0) return NO;
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"stop", @"snooze", @"dismiss", @"wake", @"alarm", @"sleep",
                 @"monitor", @"night", @"morning", @"bedtime", @"phase", @"track"];
    });
    NSString *lower = s.lowercaseString;
    // Sleep Cycle 主体是 Swift：GMApp.* / GMUICore.* / GoodMorning.* 全量记录
    if ([lower hasPrefix:@"gmapp."] || [lower hasPrefix:@"gmuicore."] || [lower hasPrefix:@"goodmorning."]) return YES;
    for (NSString *k in keys) {
        if ([lower containsString:k]) return YES;
    }
    return NO;
}

#pragma mark - Hooks：音频会话

%hook AVAudioSession

- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setActive(%d) ret=%d err=%@ | %@",
           (int)active, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setActive(%d,opt=%lu) ret=%d err=%@ | %@",
           (int)active, (unsigned long)options, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)setCategory:(NSString *)category error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setCategory(%@) ret=%d err=%@ | %@",
           category, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)setCategory:(NSString *)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setCategory(%@,opt=%lu) ret=%d err=%@ | %@",
           category, (unsigned long)options, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setCategory(%@,mode=%@,opt=%lu) ret=%d err=%@ | %@",
           category, mode, (unsigned long)options, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)setMode:(NSString *)mode error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION setMode(%@) ret=%d err=%@ | %@",
           mode, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

- (BOOL)overrideOutputAudioPort:(AVAudioSessionPortOverride)override error:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"SESSION overrideOutputAudioPort(%lu) ret=%d err=%@ | %@",
           (unsigned long)override, (int)ret, error ? *error : nil, SCDStateLine());
    return ret;
}

%end

#pragma mark - Hooks：录音 / 播放

%hook AVAudioRecorder

- (BOOL)record {
    BOOL ret = %orig;
    SCDLog(@"RECORDER record ret=%d", (int)ret);
    return ret;
}

- (BOOL)recordForDuration:(NSTimeInterval)duration {
    BOOL ret = %orig;
    SCDLog(@"RECORDER recordForDuration(%.1f) ret=%d", duration, (int)ret);
    return ret;
}

- (void)stop { %orig; SCDLog(@"RECORDER stop"); }
- (void)pause { %orig; SCDLog(@"RECORDER pause"); }

%end

%hook AVAudioEngine

- (BOOL)startAndReturnError:(NSError **)error {
    BOOL ret = %orig;
    SCDLog(@"ENGINE start ret=%d err=%@", (int)ret, error ? *error : nil);
    return ret;
}

- (void)stop { %orig; SCDLog(@"ENGINE stop"); }
- (void)pause { %orig; SCDLog(@"ENGINE pause"); }

%end

%hook AVAudioPlayer

- (BOOL)play {
    BOOL ret = %orig;
    SCDLog(@"PLAYER play ret=%d vol=%.2f dur=%.1f loops=%ld file=%@",
           (int)ret, self.volume, self.duration, (long)self.numberOfLoops,
           self.url.lastPathComponent);
    return ret;
}

- (BOOL)playAtTime:(NSTimeInterval)time {
    BOOL ret = %orig;
    SCDLog(@"PLAYER playAtTime(%.2f) ret=%d vol=%.2f file=%@",
           time, (int)ret, self.volume, self.url.lastPathComponent);
    return ret;
}

- (void)pause { %orig; SCDLog(@"PLAYER pause"); }
- (void)stop { %orig; SCDLog(@"PLAYER stop"); }

- (void)setVolume:(float)v {
    SCDLog(@"PLAYER setVolume(%.3f)", v);
    %orig;
}

%end

%hook AVPlayer

- (void)play { %orig; SCDLog(@"AVPLAYER play rate=%.2f", self.rate); }
- (void)pause { %orig; SCDLog(@"AVPLAYER pause"); }
- (void)setVolume:(float)v { SCDLog(@"AVPLAYER setVolume(%.3f)", v); %orig; }

%end

#pragma mark - Hooks：系统音量滑杆（MPVolumeView 内部）

static BOOL SCDSliderInsideMPVolumeView(UISlider *slider) {
    UIView *v = slider;
    for (int i = 0; i < 12 && v; i++) {
        if ([NSStringFromClass(v.class) containsString:@"MPVolumeView"]) return YES;
        v = v.superview;
    }
    return NO;
}

%hook UISlider

- (void)setValue:(float)value animated:(BOOL)animated {
    if (SCDSliderInsideMPVolumeView(self)) {
        SCDLog(@"MPVOLSLIDER setValue(%.3f, animated=%d) cls=%@",
               value, (int)animated, NSStringFromClass(self.class));
    }
    %orig;
}

- (void)setValue:(float)value {
    if (SCDSliderInsideMPVolumeView(self)) {
        SCDLog(@"MPVOLSLIDER setValue(%.3f) cls=%@", value, NSStringFromClass(self.class));
    }
    %orig;
}

%end

#pragma mark - Hooks：UI 动作 / 界面

%hook UIApplication

- (BOOL)sendAction:(SEL)action to:(id)target from:(id)sender forEvent:(UIEvent *)event {
    NSString *selStr = NSStringFromSelector(action);
    NSString *tgtCls = target ? NSStringFromClass([target class]) : @"nil";
    if (SCDIsInteresting(selStr) || SCDIsInteresting(tgtCls)) {
        SCDLog(@"UIAction sel=%@ target=<%@>", selStr, tgtCls);
    }
    return %orig;
}

- (void)setIdleTimerDisabled:(BOOL)disabled {
    SCDLog(@"APP idleTimerDisabled(%d)", (int)disabled);
    %orig;
}

%end

%hook UIViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    NSString *cn = NSStringFromClass([self class]);
    if (SCDIsInteresting(cn)) SCDLog(@"VC appear <%@>", cn);
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    NSString *cn = NSStringFromClass([self class]);
    if (SCDIsInteresting(cn)) SCDLog(@"VC disappear <%@>", cn);
}

%end

%hook UIControl

- (void)addTarget:(id)target action:(SEL)action forControlEvents:(UIControlEvents)controlEvents {
    NSString *selStr = NSStringFromSelector(action);
    NSString *tgtCls = target ? NSStringFromClass([target class]) : @"nil";
    if (SCDIsInteresting(selStr) || SCDIsInteresting(tgtCls)) {
        SCDLog(@"CONTROL addTarget sel=%@ target=<%@> cls=<%@>",
               selStr, tgtCls, NSStringFromClass(self.class));
    }
    %orig;
}

%end

%hook UIGestureRecognizer

- (void)addTarget:(id)target action:(SEL)action {
    NSString *selStr = NSStringFromSelector(action);
    if (SCDIsInteresting(selStr)) {
        SCDLog(@"GESTURE addTarget sel=%@ cls=<%@>",
               selStr, NSStringFromClass(self.class));
    }
    %orig;
}

%end

#pragma mark - Hooks：通知调度（可选组）

%group MediaPlayerHooks

%hook MPMusicPlayerController

- (void)setVolume:(float)v {
    SCDLog(@"MPPLAYER setVolume(%.3f)", v);
    %orig;
}

%end

%end

%group NotifHooks

%hook UNUserNotificationCenter

- (void)addNotificationRequest:(UNNotificationRequest *)request
         withCompletionHandler:(void (^)(NSError *error))completionHandler {
    SCDLog(@"UN add id=%@ content='%@|%@' sound=%@ trigger=%@",
           request.identifier, request.content.title, request.content.body,
           request.content.sound, request.trigger);
    %orig;
}

- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    SCDLog(@"UN removePending %@", identifiers);
    %orig;
}

- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    SCDLog(@"UN removeDelivered %@", identifiers);
    %orig;
}

%end

%end

#pragma mark - 入口

%ctor {
    @autoreleasepool {
        %init(_ungrouped);
        gLoadTime = [NSDate date].timeIntervalSince1970;
        SCDEnsureLogPath();

        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/UserNotifications.framework/UserNotifications", RTLD_LAZY);

        NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
        UIDevice *dev = [UIDevice currentDevice];
        SCDLog(@"===== SleepCycleDiag 0.1.1 | pid=%d bundle=%@ ver=%@(%@) device=%@ ios=%@ log=%@ mirror=%@",
               getpid(),
               info[@"CFBundleIdentifier"] ?: @"?",
               info[@"CFBundleShortVersionString"] ?: @"?",
               info[@"CFBundleVersion"] ?: @"?",
               dev.model, dev.systemVersion, gLogPath, gLogMirror ?: @"(none)");

        [[SCDObserver shared] start];

        if (NSClassFromString(@"MPMusicPlayerController")) %init(MediaPlayerHooks);
        if (NSClassFromString(@"UNUserNotificationCenter")) %init(NotifHooks);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SCDLog(@"STATE(launch+1.5s) | %@", SCDStateLine());
        });

        static dispatch_source_t heartbeat;
        heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(heartbeat,
                                  dispatch_time(DISPATCH_TIME_NOW, 120ull * NSEC_PER_SEC),
                                  120ull * NSEC_PER_SEC,
                                  10ull * NSEC_PER_SEC);
        dispatch_source_set_event_handler(heartbeat, ^{
            SCDLog(@"HEARTBEAT appState=%ld | %@",
                   (long)[UIApplication sharedApplication].applicationState,
                   SCDStateLine());
        });
        dispatch_resume(heartbeat);
    }
}
