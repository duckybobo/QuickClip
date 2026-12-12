#import <UIKit/UIKit.h>
#import <ReplayKit/ReplayKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>

@interface QC : NSObject
@end
@implementation QC {
    dispatch_queue_t q; dispatch_group_t g;
    AVAssetWriter *writer; AVAssetWriterInput *video, *audio;
    NSMutableArray *parts;
    CMTime began; NSInteger length;
    BOOL on, busy;
    UILongPressGestureRecognizer *toggle;
    UIButton *button; UILabel *label;
}
+ (QC *)shared { static QC *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [QC new]; }); return s; }
- (instancetype)init {
    self = [super init];
    q = dispatch_queue_create("qc", DISPATCH_QUEUE_SERIAL); g = dispatch_group_create();
    parts = [NSMutableArray new]; length = 30;
    return self;
}
- (NSURL *)file:(NSString *)name { return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]]; }

- (void)say:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *w = button.superview; if (!w) return;
        [label removeFromSuperview];
        UILabel *l = label = [UILabel new];
        l.text = text; l.numberOfLines = 0; l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8]; l.font = [UIFont boldSystemFontOfSize:13];
        CGSize s = [l sizeThatFits:CGSizeMake(260, 200)];
        l.frame = CGRectMake(w.bounds.size.width - s.width - 12, 60, s.width, s.height);
        [w addSubview:l];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
    });
}

// Puts the button on the app's own window, and keeps it on top
- (void)attach {
    UIWindow *w = UIApplication.sharedApplication.keyWindow ?: UIApplication.sharedApplication.windows.firstObject;
    if (!w) return;
    // three-finger hold chooses whether this app uses QuickClip
    if (!toggle) {
        toggle = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(toggleApp:)];
        toggle.numberOfTouchesRequired = 3;
        toggle.cancelsTouchesInView = NO;
    }
    if (toggle.view != w) [w addGestureRecognizer:toggle];
    if (![self chosen]) { button.hidden = YES; return; }
    button.hidden = NO;
    BOOL first = !button;
    if (first) {
        button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = CGRectMake(20, 100, 52, 52);
        button.layer.cornerRadius = 26;
        [button addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
        [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
        [button addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(hold:)]];
        [self paint];
    }
    if (button.superview != w) [w addSubview:button];
    [w bringSubviewToFront:button];
    if (first) [self say:@"QuickClip loaded"];
}
- (BOOL)chosen { return [NSUserDefaults.standardUserDefaults boolForKey:@"qc_on"]; }
- (void)toggleApp:(UILongPressGestureRecognizer *)h {
    if (h.state != UIGestureRecognizerStateBegan) return;
    BOOL now = ![self chosen];
    [NSUserDefaults.standardUserDefaults setBool:now forKey:@"qc_on"];
    if (!now) [self stop];
    [self attach];
    if (now) [self say:@"QuickClip on for this app"];
}
- (void)paint {
    button.backgroundColor = on ? UIColor.systemRedColor : UIColor.grayColor;
    [button setTitle:[NSString stringWithFormat:@"%lds", (long)length] forState:UIControlStateNormal];
}
- (void)drag:(UIPanGestureRecognizer *)p { button.center = [p locationInView:button.superview]; }
- (void)hold:(UILongPressGestureRecognizer *)h {
    if (h.state != UIGestureRecognizerStateBegan) return;
    length = length == 15 ? 30 : length == 30 ? 60 : 15;
    [self paint];
}

- (void)finish {
    AVAssetWriter *w = writer; writer = nil;
    if (!w || w.status != AVAssetWriterStatusWriting) return;
    [video markAsFinished]; [audio markAsFinished];
    [parts addObject:w.outputURL];
    dispatch_group_enter(g);
    [w finishWritingWithCompletionHandler:^{ dispatch_group_leave(g); }];
    while (!busy && parts.count > length / 5 + 1) {
        [NSFileManager.defaultManager removeItemAtURL:parts[0] error:nil];
        [parts removeObjectAtIndex:0];
    }
}

- (void)add:(CMSampleBufferRef)b type:(RPSampleBufferType)type {
    CMTime t = CMSampleBufferGetPresentationTimeStamp(b);
    if (type == RPSampleBufferTypeAudioApp) {
        if (writer && audio.readyForMoreMediaData) [audio appendSampleBuffer:b];
        return;
    }
    if (type != RPSampleBufferTypeVideo) return;
    CVImageBufferRef img = CMSampleBufferGetImageBuffer(b);
    if (!img) return;
    if (writer && CMTimeGetSeconds(CMTimeSubtract(t, began)) >= 5) [self finish];
    if (!writer) {
        writer = [AVAssetWriter assetWriterWithURL:[self file:[NSUUID.UUID.UUIDString stringByAppendingString:@".mp4"]] fileType:AVFileTypeMPEG4 error:nil];
        video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(CVPixelBufferGetWidth(img)), AVVideoHeightKey: @(CVPixelBufferGetHeight(img))}];
        audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC),
            AVSampleRateKey: @44100, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @128000}];
        video.expectsMediaDataInRealTime = audio.expectsMediaDataInRealTime = YES;
        [writer addInput:video]; [writer addInput:audio];
        if (![writer startWriting]) { writer = nil; return; }
        [writer startSessionAtSourceTime:t];
        began = t;
    }
    if (video.readyForMoreMediaData) [video appendSampleBuffer:b];
}

- (void)start {
    on = YES; [self paint];
    [RPScreenRecorder.sharedRecorder startCaptureWithHandler:^(CMSampleBufferRef b, RPSampleBufferType type, NSError *e) {
        if (e || !b || !CMSampleBufferDataIsReady(b)) return;
        CFRetain(b);
        dispatch_async(q, ^{
            // show the error on screen instead of crashing the app
            @try { [self add:b type:type]; }
            @catch (NSException *x) { writer = nil; [self say:x.reason]; }
            CFRelease(b);
        });
    } completionHandler:^(NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (e) { on = NO; [self paint]; [self say:e.localizedDescription]; }
            else [self say:@"Recording. Tap again to clip"];
        });
    }];
}
- (void)stop {
    if (!on) return;
    on = NO; [self paint];
    [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:nil];
    dispatch_async(q, ^{ [self finish]; [parts removeAllObjects]; });
}

- (void)tap {
    if (!on) { [self start]; return; }
    NSInteger secs = length;
    [self say:@"Clipping..."];
    dispatch_async(q, ^{
        if (busy) return;
        busy = YES;
        [self finish];
        NSArray *files = [parts copy];
        dispatch_group_notify(g, q, ^{ [self export:files seconds:secs]; });
    });
}
- (void)done:(NSString *)msg { dispatch_async(q, ^{ busy = NO; }); [self say:msg]; }

- (void)export:(NSArray *)files seconds:(NSInteger)secs {
    AVMutableComposition *mix = [AVMutableComposition composition];
    CMTime end = kCMTimeZero;
    for (NSURL *u in files) {
        AVURLAsset *a = [AVURLAsset assetWithURL:u];
        if (CMTimeGetSeconds(a.duration) <= 0) continue;
        [mix insertTimeRange:CMTimeRangeMake(kCMTimeZero, a.duration) ofAsset:a atTime:end error:nil];
        end = CMTimeAdd(end, a.duration);
    }
    double total = CMTimeGetSeconds(end), take = MIN(total, (double)secs);
    if (total <= 0) { [self done:@"Nothing recorded yet"]; return; }
    AVAssetExportSession *ex = [AVAssetExportSession exportSessionWithAsset:mix presetName:AVAssetExportPresetHighestQuality];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSURL *out = [NSURL fileURLWithPath:[docs stringByAppendingFormat:@"/Clip-%ld.mp4", (long)NSDate.date.timeIntervalSince1970]];
    ex.outputURL = out; ex.outputFileType = AVFileTypeMPEG4;
    ex.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(total - take, 600), CMTimeMakeWithSeconds(take, 600));
    [ex exportAsynchronouslyWithCompletionHandler:^{
        if (ex.status != AVAssetExportSessionStatusCompleted) { [self done:@"Clip failed"]; return; }
        // asking for Photos without this key would kill the app
        if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"]) { [self done:@"Saved to app Documents"]; return; }
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{ [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:out]; }
            completionHandler:^(BOOL ok, NSError *e) { [self done:ok ? @"Saved to Photos" : @"Saved to app Documents"]; }];
    }];
}
@end

%ctor {
    if (![NSBundle.mainBundle.bundlePath containsString:@"/containers/Bundle/Application/"] || ![NSBundle.mainBundle.bundlePath hasSuffix:@".app"]) return;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) { [QC.shared attach]; }];
        });
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(id n) { [QC.shared stop]; }];
}
