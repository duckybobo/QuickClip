#import <UIKit/UIKit.h>
#import <ReplayKit/ReplayKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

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
    AVAssetWriterInput *_video, *_audio;
    NSMutableArray<NSURL *> *_segments;
    CMTime _start;
    size_t _w, _h;
    BOOL _saving, _recording;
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
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"qc_len": @30, @"qc_on": @YES}];
    return self;
}

- (NSInteger)length { return [[NSUserDefaults standardUserDefaults] integerForKey:@"qc_len"]; }
- (BOOL)enabled { return [[NSUserDefaults standardUserDefaults] boolForKey:@"qc_on"]; }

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
            _video.expectsMediaDataInRealTime = _audio.expectsMediaDataInRealTime = YES;
            [_writer addInput:_video];
            [_writer addInput:_audio];
            if (![_writer startWriting]) { _writer = nil; return; }
            [_writer startSessionAtSourceTime:t];
            _start = t;
        }
        if (_video.readyForMoreMediaData) [_video appendSampleBuffer:sample];
    } else if (type == RPSampleBufferTypeAudioApp && _writer && _audio.readyForMoreMediaData) {
        [_audio appendSampleBuffer:sample];
    }
}

#pragma mark - Capture

- (void)start {
    if (_recording || !self.enabled) return;
    _recording = YES;
    RPScreenRecorder *r = RPScreenRecorder.sharedRecorder;
    r.microphoneEnabled = NO;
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
    CMTime cursor = kCMTimeZero;
    for (NSURL *u in files) {
        AVURLAsset *asset = [AVURLAsset assetWithURL:u];
        AVAssetTrack *sv = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!sv) continue;
        CMTimeRange range = sv.timeRange;
        [v insertTimeRange:range ofTrack:sv atTime:cursor error:nil];
        AVAssetTrack *sa = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (sa) [a insertTimeRange:CMTimeRangeGetIntersection(range, sa.timeRange) ofTrack:sa atTime:cursor error:nil];
        cursor = CMTimeAdd(cursor, range.duration);
    }
    double total = CMTimeGetSeconds(cursor);
    if (total <= 0) { [self done:@"Nothing recorded yet"]; return; }

    AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:mix presetName:AVAssetExportPresetHighestQuality];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *name = [NSString stringWithFormat:@"Clip-%ld.mp4", (long)NSDate.date.timeIntervalSince1970];
    ex.outputURL = [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:name]];
    ex.outputFileType = AVFileTypeMPEG4;
    double take = MIN(total, (double)len);
    ex.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(total - take, 600), CMTimeMakeWithSeconds(take, 600));
    [ex exportAsynchronouslyWithCompletionHandler:^{
        if (ex.status != AVAssetExportSessionStatusCompleted) { [self done:@"Clip failed"]; return; }
        [self saveToPhotos:ex.outputURL seconds:(int)round(take)];
    }];
}

- (void)saveToPhotos:(NSURL *)url seconds:(int)secs {
    NSString *kept = [NSString stringWithFormat:@"Saved %ds to app Documents", secs];
    // iOS kills an app that asks for Photos without this key
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"]) {
        [self done:kept]; return;
    }
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus s) {
        if (s != PHAuthorizationStatusAuthorized) { [self done:kept]; return; }
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
        } completionHandler:^(BOOL ok, NSError *e) {
            if (ok) [NSFileManager.defaultManager removeItemAtURL:url error:nil];
            [self done:ok ? [NSString stringWithFormat:@"✓ Clipped last %ds", secs] : kept];
        }];
    }];
}

#pragma mark - UI

- (void)setup {
    if (_window) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) scene = (UIWindowScene *)s;
    if (!scene) return;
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
    [_button addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(menu:)]];
    [_window.rootViewController.view addSubview:_button];
    [self refresh];
}

- (void)refresh {
    _button.backgroundColor = [(_recording ? UIColor.systemRedColor : UIColor.grayColor) colorWithAlphaComponent:0.75];
    [_button setTitle:[NSString stringWithFormat:@"%lds", (long)self.length] forState:UIControlStateNormal];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    _button.center = [g locationInView:_button.superview];
}

- (void)menu:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || _window.rootViewController.presentedViewController) return;
    UIAlertController *m = [UIAlertController alertControllerWithTitle:@"QuickClip" message:@"Clip length" preferredStyle:UIAlertControllerStyleAlert];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSNumber *n in @[@15, @30, @60, @120]) {
        [m addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%@ seconds", n] style:UIAlertActionStyleDefault handler:^(id x) {
            [d setObject:n forKey:@"qc_len"];
            [self refresh];
        }]];
    }
    [m addAction:[UIAlertAction actionWithTitle:self.enabled ? @"Turn buffer off" : @"Turn buffer on" style:UIAlertActionStyleDestructive handler:^(id x) {
        [d setBool:!self.enabled forKey:@"qc_on"];
        self.enabled ? [self start] : [self stop];
    }]];
    [m addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [_window.rootViewController presentViewController:m animated:YES completion:nil];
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

%ctor {
    // User-installed apps only: skips SpringBoard, system apps and extensions
    NSString *path = NSBundle.mainBundle.bundlePath;
    if (![path containsString:@"/containers/Bundle/Application/"] || ![path hasSuffix:@".app"]) return;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) {
        [QuickClip.shared setup];
        [QuickClip.shared start];
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) {
        [QuickClip.shared stop];
    }];
}
