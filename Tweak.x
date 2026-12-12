#import <UIKit/UIKit.h>
#import <ReplayKit/ReplayKit.h>
#import <AVFoundation/AVFoundation.h>
#import <rootless.h>

#define QC_PREFS ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.example.quickclip.plist")
// Sandboxed apps read the copy SpringBoard puts in their own Library folder
static NSDictionary *Prefs(void) {
    NSString *local = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/QuickClip.plist"];
    return [NSDictionary dictionaryWithContentsOfFile:local] ?: [NSDictionary dictionaryWithContentsOfFile:QC_PREFS];
}
static void Post(CFStringRef n) { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), n, NULL, NULL, YES); }

static const double kSegment = 5.0; // buffer is stored as small files

// Window that only catches touches on its own controls
@interface QCWindow : UIWindow @end
@implementation QCWindow
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return (v == self || v == self.rootViewController.view) ? nil : v;
}
@end

@interface QuickClip : NSObject
@end

@implementation QuickClip {
    dispatch_queue_t _q;
    dispatch_group_t _finishing;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_video, *_audio, *_mic;
    NSMutableArray<NSURL *> *_segments;
    CMTime _start;
    size_t _w, _h;
    BOOL _saving, _recording, _awaiting;
    QCWindow *_window;
    UIButton *_button;
}

+ (instancetype)shared {
    static QuickClip *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [QuickClip new]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    _q = dispatch_queue_create("quickclip", DISPATCH_QUEUE_SERIAL);
    _finishing = dispatch_group_create();
    _segments = [NSMutableArray new];
    return self;
}

- (NSInteger)length { return [Prefs()[@"length"] integerValue] ?: 30; }
- (BOOL)enabled {
    NSDictionary *p = Prefs();
    if (p[@"enabled"] && ![p[@"enabled"] boolValue]) return NO;
    return [p[@"apps"][NSBundle.mainBundle.bundleIdentifier ?: @""] boolValue];
}

- (void)apply {
    if (self.enabled) { [self setup]; [self start]; } else { [self stop]; }
    [self refresh];
}

- (void)saved:(BOOL)ok {
    if (!_awaiting) return;
    _awaiting = NO;
    [self toast:ok ? @"✓ Clip saved to Photos" : @"Photos save failed, kept in app Documents"];
}

- (NSURL *)tempURL {
    NSString *n = [NSString stringWithFormat:@"qc-%@.mp4", NSUUID.UUID.UUIDString];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:n]];
}

#pragma mark - Buffer (all on _q)

- (void)finishSegment {
    AVAssetWriter *w = _writer;
    if (!w) return;
    _writer = nil;
    if (w.status != AVAssetWriterStatusWriting) return;
    [_video markAsFinished];
    [_audio markAsFinished];
    [_mic markAsFinished];
    [_segments addObject:w.outputURL];
    dispatch_group_enter(_finishing);
    [w finishWritingWithCompletionHandler:^{ dispatch_group_leave(self->_finishing); }];

    NSUInteger keep = (NSUInteger)ceil(self.length / kSegment) + 1;
    while (!_saving && _segments.count > keep) {
        [NSFileManager.defaultManager removeItemAtURL:_segments[0] error:nil];
        [_segments removeObjectAtIndex:0];
    }
}

- (void)clearBuffer {
    [self finishSegment];
    if (_saving) return;
    for (NSURL *u in _segments) [NSFileManager.defaultManager removeItemAtURL:u error:nil];
    [_segments removeAllObjects];
}

- (void)append:(CMSampleBufferRef)sample type:(RPSampleBufferType)type {
    if (!CMSampleBufferDataIsReady(sample)) return;
    CMTime t = CMSampleBufferGetPresentationTimeStamp(sample);

    if (type == RPSampleBufferTypeVideo) {
        CVImageBufferRef img = CMSampleBufferGetImageBuffer(sample);
        if (!img) return;
        size_t w = CVPixelBufferGetWidth(img), h = CVPixelBufferGetHeight(img);
        if (w != _w || h != _h) { [self clearBuffer]; _w = w; _h = h; }
        if (_writer && CMTimeGetSeconds(CMTimeSubtract(t, _start)) >= kSegment) [self finishSegment];

        if (!_writer) {
            _writer = [AVAssetWriter assetWriterWithURL:[self tempURL] fileType:AVFileTypeMPEG4 error:nil];
            _video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
                AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(w), AVVideoHeightKey: @(h)}];
            _audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @128000}];
            _mic = !RPScreenRecorder.sharedRecorder.microphoneEnabled ? nil : [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @44100,
                AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @96000}];
            _mic.expectsMediaDataInRealTime = YES;
            _video.expectsMediaDataInRealTime = _audio.expectsMediaDataInRealTime = YES;
            [_writer addInput:_video];
            [_writer addInput:_audio];
            if (_mic) [_writer addInput:_mic];
            if (![_writer startWriting]) { _writer = nil; return; }
            [_writer startSessionAtSourceTime:t];
            _start = t;
        }
        if (_video.readyForMoreMediaData) [_video appendSampleBuffer:sample];
    } else if (type == RPSampleBufferTypeAudioApp && _writer && _audio.readyForMoreMediaData) {
        [_audio appendSampleBuffer:sample];
    } else if (type == RPSampleBufferTypeAudioMic && _writer && _mic.readyForMoreMediaData) {
        [_mic appendSampleBuffer:sample];
    }
}

#pragma mark - Capture

- (void)start {
    if (_recording || !self.enabled) return;
    _recording = YES;
    RPScreenRecorder *r = RPScreenRecorder.sharedRecorder;
    r.microphoneEnabled = [Prefs()[@"mic"] boolValue] &&
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"] != nil;
    [r startCaptureWithHandler:^(CMSampleBufferRef s, RPSampleBufferType type, NSError *err) {
        if (err || !s) return;
        CFRetain(s);
        dispatch_async(self->_q, ^{ [self append:s type:type]; CFRelease(s); });
    } completionHandler:^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err) { self->_recording = NO; [self toast:@"Recording not allowed or unavailable"]; }
            [self refresh];
        });
    }];
}

- (void)stop {
    if (!_recording) return;
    _recording = NO;
    [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:nil];
    dispatch_async(_q, ^{ [self clearBuffer]; });
    [self refresh];
}

#pragma mark - Saving

- (void)clip {
    if (!_recording) { [self toast:@"Buffer is off"]; [self start]; return; }
    NSInteger len = self.length;
    if (!Prefs()[@"haptic"] || [Prefs()[@"haptic"] boolValue])
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    [self toast:@"Clipping…"];
    dispatch_async(_q, ^{
        if (self->_saving) return;
        self->_saving = YES;
        [self finishSegment];
        NSArray *files = [self->_segments copy];
        dispatch_group_notify(self->_finishing, self->_q, ^{ [self export:files seconds:len]; });
    });
}

- (void)done:(NSString *)msg {
    dispatch_async(_q, ^{ self->_saving = NO; });
    [self toast:msg];
}

- (void)export:(NSArray<NSURL *> *)files seconds:(NSInteger)len {
    AVMutableComposition *mix = [AVMutableComposition composition];
    AVMutableCompositionTrack *v = [mix addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableCompositionTrack *a = [mix addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableCompositionTrack *m = [mix addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    CMTime cursor = kCMTimeZero;
    for (NSURL *u in files) {
        AVURLAsset *asset = [AVURLAsset assetWithURL:u];
        AVAssetTrack *sv = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!sv) continue;
        CMTimeRange range = sv.timeRange;
        [v insertTimeRange:range ofTrack:sv atTime:cursor error:nil];
        NSArray *sounds = [asset tracksWithMediaType:AVMediaTypeAudio];
        for (NSUInteger k = 0; k < sounds.count && k < 2; k++) {
            AVAssetTrack *sa = sounds[k];
            [(k ? m : a) insertTimeRange:CMTimeRangeGetIntersection(range, sa.timeRange) ofTrack:sa atTime:cursor error:nil];
        }
        cursor = CMTimeAdd(cursor, range.duration);
    }
    for (AVMutableCompositionTrack *tr in @[a, m]) if (!tr.segments.count) [mix removeTrack:tr];
    double total = CMTimeGetSeconds(cursor);
    if (total <= 0) { [self done:@"Nothing recorded yet"]; return; }

    AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:mix presetName:AVAssetExportPresetHighestQuality];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *name = [NSString stringWithFormat:@"QCPending-%ld.mp4", (long)NSDate.date.timeIntervalSince1970];
    ex.outputURL = [self tempURL];
    ex.outputFileType = AVFileTypeMPEG4;
    double take = MIN(total, (double)len);
    ex.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(total - take, 600), CMTimeMakeWithSeconds(take, 600));
    [ex exportAsynchronouslyWithCompletionHandler:^{
        // SpringBoard looks for this file name and moves it into Photos
        NSString *out = [docs stringByAppendingPathComponent:name];
        if (ex.status != AVAssetExportSessionStatusCompleted ||
            ![NSFileManager.defaultManager moveItemAtPath:ex.outputURL.path toPath:out error:nil]) {
            [self done:@"Clip failed"]; return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ self->_awaiting = YES; Post(CFSTR("com.example.quickclip.pending")); });
        dispatch_async(self->_q, ^{ self->_saving = NO; });
    }];
}

#pragma mark - UI

- (void)setup {
    if (_window) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) scene = (UIWindowScene *)s;
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (self.enabled) [self setup]; });
        return;
    }
    _window = [[QCWindow alloc] initWithWindowScene:scene];
    _window.windowLevel = UIWindowLevelAlert + 1;
    _window.rootViewController = [UIViewController new];
    _window.hidden = NO;

    _button = [UIButton buttonWithType:UIButtonTypeCustom];
    _button.frame = CGRectMake(16, 120, 52, 52);
    _button.layer.cornerRadius = 26;
    _button.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_button addTarget:self action:@selector(clip) forControlEvents:UIControlEventTouchUpInside];
    [_button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [_window.rootViewController.view addSubview:_button];
    NSString *pos = [NSUserDefaults.standardUserDefaults stringForKey:@"qc_pos"];
    if (pos) _button.center = CGPointFromString(pos);
    [self refresh];
}

- (void)refresh {
    _window.hidden = !self.enabled;
    CGFloat size = [Prefs()[@"size"] doubleValue] ?: 52;
    _button.bounds = CGRectMake(0, 0, size, size);
    _button.layer.cornerRadius = size / 2;
    _button.alpha = [Prefs()[@"opacity"] doubleValue] ?: 0.75;
    [self keepOnScreen];
    _button.backgroundColor = [(_recording ? UIColor.systemRedColor : UIColor.grayColor) colorWithAlphaComponent:1.0];
    [_button setTitle:[NSString stringWithFormat:@"%lds", (long)self.length] forState:UIControlStateNormal];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    _button.center = [g locationInView:_button.superview];
    [self keepOnScreen];
    if (g.state == UIGestureRecognizerStateEnded)
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(_button.center) forKey:@"qc_pos"];
}

- (void)keepOnScreen {
    CGSize s = _button.superview.bounds.size;
    CGFloat r = _button.bounds.size.width / 2;
    _button.center = CGPointMake(MAX(r, MIN(_button.center.x, s.width - r)), MAX(r, MIN(_button.center.y, s.height - r)));
}

- (void)toast:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *root = self->_window.rootViewController.view;
        [[root viewWithTag:7171] removeFromSuperview];
        UILabel *l = [UILabel new];
        l.tag = 7171;
        l.text = text;
        l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
        l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        l.textAlignment = NSTextAlignmentCenter;
        l.layer.cornerRadius = 10;
        l.clipsToBounds = YES;
        CGFloat w = l.intrinsicContentSize.width + 28, x = root.bounds.size.width;
        l.frame = CGRectMake(x, 80, w, 38);
        [root addSubview:l];
        [UIView animateWithDuration:0.25 animations:^{ l.frame = CGRectMake(x - w - 12, 80, w, 38); } completion:^(BOOL f) {
            [UIView animateWithDuration:0.25 delay:2 options:0 animations:^{ l.alpha = 0; } completion:^(BOOL f2) { [l removeFromSuperview]; }];
        }];
    });
}
@end

// If SpringBoard dies during our work, this file stays behind and the work is skipped next time
#define QC_GUARD @"/var/mobile/Library/QuickClip.%@.busy"
static BOOL Begin(NSString *job) {
    NSString *f = [NSString stringWithFormat:QC_GUARD, job];
    if ([NSFileManager.defaultManager fileExistsAtPath:f]) return NO;
    return [NSFileManager.defaultManager createFileAtPath:f contents:nil attributes:nil];
}
static void End(NSString *job) {
    [NSFileManager.defaultManager removeItemAtPath:[NSString stringWithFormat:QC_GUARD, job] error:nil];
}

// Runs inside SpringBoard: saves finished clips from any app to Photos
@interface QCSaver : NSObject @end
@implementation QCSaver {
    NSMutableDictionary *_busy;
}
+ (instancetype)shared {
    static QCSaver *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [QCSaver new]; s->_busy = [NSMutableDictionary new]; });
    return s;
}
- (void)scan {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = @"/var/mobile/Containers/Data/Application";
    NSMutableArray *dirs = [NSMutableArray arrayWithObject:@"/var/mobile/Documents"]; // unsandboxed TrollStore apps
    for (NSString *app in [fm contentsOfDirectoryAtPath:root error:nil])
        [dirs addObject:[NSString stringWithFormat:@"%@/%@/Documents", root, app]];
    for (NSString *dir in dirs) {
        for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![f hasPrefix:@"QCPending-"]) continue;
            NSString *src = [dir stringByAppendingPathComponent:f];
            NSString *copy = [NSTemporaryDirectory() stringByAppendingPathComponent:f];
            if (_busy.count) return;
            [fm removeItemAtPath:copy error:nil];
            if (![fm copyItemAtPath:src toPath:copy error:nil]) continue;
            if (!Begin(@"save")) { [fm removeItemAtPath:copy error:nil]; Post(CFSTR("com.example.quickclip.failed")); return; }
            _busy[copy] = src;
            UISaveVideoAtPathToSavedPhotosAlbum(copy, self, @selector(video:didFinishSavingWithError:contextInfo:), NULL);
        }
    }
}
- (void)video:(NSString *)path didFinishSavingWithError:(NSError *)error contextInfo:(void *)info {
    End(@"save");
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!error && _busy[path]) [fm removeItemAtPath:_busy[path] error:nil];
    [fm removeItemAtPath:path error:nil];
    [_busy removeObjectForKey:path];
    Post(error ? CFSTR("com.example.quickclip.failed") : CFSTR("com.example.quickclip.saved"));
}
@end

static void SyncPrefs(void) {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:QC_PREFS];
    if (!p || !Begin(@"sync")) return;
    NSString *root = @"/var/mobile/Containers/Data/Application";
    for (NSString *app in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil])
        [p writeToFile:[NSString stringWithFormat:@"%@/%@/Library/QuickClip.plist", root, app] atomically:YES];
    End(@"sync");
    Post(CFSTR("com.example.quickclip.synced"));
}

static void Notified(CFNotificationCenterRef c, void *o, CFStringRef name, const void *obj, CFDictionaryRef info) {
    NSString *n = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([n hasSuffix:@"pending"]) [QCSaver.shared scan];
        else if ([n hasSuffix:@"prefs"]) { End(@"sync"); End(@"save"); SyncPrefs(); }
        else if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        else if ([n hasSuffix:@"synced"]) [QuickClip.shared apply];
        else [QuickClip.shared saved:[n hasSuffix:@"saved"]];
    });
}

static void Listen(CFStringRef n) {
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, Notified, n, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

%ctor {
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.springboard"]) {
        Listen(CFSTR("com.example.quickclip.pending"));
        Listen(CFSTR("com.example.quickclip.prefs"));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ SyncPrefs(); });
        return;
    }
    // App Store, sideloaded and TrollStore apps all live here
    NSString *path = NSBundle.mainBundle.bundlePath;
    if (![path containsString:@"/containers/Bundle/Application/"] || ![path hasSuffix:@".app"]) return;
    Listen(CFSTR("com.example.quickclip.synced"));
    Listen(CFSTR("com.example.quickclip.saved"));
    Listen(CFSTR("com.example.quickclip.failed"));
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) {
        [QuickClip.shared apply];
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) {
        [QuickClip.shared stop];
    }];
}
