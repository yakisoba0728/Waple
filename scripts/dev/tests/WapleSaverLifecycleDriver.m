// Runs the real saver callbacks; only AVFoundation's asynchronous decoder/seek boundary is controlled.
#import <objc/runtime.h>
#import <string.h>
#import "../../../Sources/WapleSaver/WapleSaverView.m"

@interface ProbeItem : AVPlayerItem
@property(nonatomic, copy) void (^pendingSeek)(BOOL);
@end
@implementation ProbeItem
- (AVPlayerItemStatus)status { return AVPlayerItemStatusReadyToPlay; }
- (void)seekToTime:(CMTime)time completionHandler:(void (^)(BOOL))completionHandler {
    self.pendingSeek = completionHandler;
}
@end

@interface ProbePlayer : AVPlayer
@property(nonatomic) NSUInteger plays;
@property(nonatomic) NSUInteger pauses;
@end
@implementation ProbePlayer
- (void)play { self.plays += 1; }
- (void)pause { self.pauses += 1; }
@end

static id makeItem(id receiver, SEL selector, NSURL *url) {
    return [[ProbeItem alloc] initWithURL:url];
}
static id makePlayer(id receiver, SEL selector, AVPlayerItem *item) {
    return [[ProbePlayer alloc] initWithPlayerItem:item];
}
@interface ProbeSaver : WapleSaverView
@property(nonatomic, copy) NSDictionary *configuration;
@property(nonatomic) CFTimeInterval now;
@property(nonatomic) NSUInteger reads;
@end
@implementation ProbeSaver
- (NSDictionary *)readConfiguration { self.reads += 1; return self.configuration ?: @{}; }
- (CFTimeInterval)configurationTime { return self.now; }
@end

static void check(BOOL condition, NSString *message) {
    if (!condition) { NSLog(@"FAIL: %@", message); exit(1); }
}
static void drain(void) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
}
static void finish(ProbeItem *item, BOOL success) {
    void (^completion)(BOOL) = item.pendingSeek;
    item.pendingSeek = nil;
    check(completion != nil, @"notification must start a seek");
    completion(success);
    drain();
}
static void end(ProbeItem *item) {
    [NSNotificationCenter.defaultCenter postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:item];
}

static void checkFailedDecode(NSString *path, BOOL english) {
    ProbeSaver *view = [[ProbeSaver alloc] initWithFrame:NSMakeRect(0, 0, 320, 180) isPreview:YES];
    view.configuration = @{@"videoPath": path};
    [view startAnimation];
    AVPlayer *first = view.player;
    check(first != nil, @"existing file with a supported extension reaches AVFoundation");
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (view.player && deadline.timeIntervalSinceNow > 0) {
        drain();
        [view animateOneFrame];
    }
    check(first.currentItem.status == AVPlayerItemStatusFailed && !view.player && !view.playerLayer,
          @"failed decoder and layer are released");
    NSString *message = view.messageLayer.string;
    check([message containsString:english ? @"Unable to play the video" : @"동영상을 재생할 수 없습니다"],
          @"decode failure displays localized guidance");
    view.now += 2.0;
    [view animateOneFrame];
    check(!view.player, @"polling does not keep retrying the same corrupt file");
    [view stopAnimation];
    [view startAnimation];
    check(view.player && view.player != first, @"restart attempts a fresh decode");
    [view stopAnimation];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        BOOL english = argc > 2 && strcmp(argv[2], "en") == 0;
        if (argc > 3 && strcmp(argv[3], "decode") == 0) {
            checkFailedDecode(@(argv[1]), english);
            NSLog(@"SAVER_DECODE_OK %@", english ? @"en" : @"ko");
            return 0;
        }
        method_setImplementation(class_getClassMethod(AVPlayerItem.class, @selector(playerItemWithURL:)), (IMP)makeItem);
        method_setImplementation(class_getClassMethod(AVPlayer.class, @selector(playerWithPlayerItem:)), (IMP)makePlayer);
        ProbeSaver *view = [[ProbeSaver alloc] initWithFrame:NSMakeRect(0, 0, 320, 180) isPreview:YES];
        NSString *message = view.messageLayer.string;
        check([message containsString:english ? @"No video to play" : @"재생할 동영상이 없습니다"], @"localized saver-bundle message");
        view.configuration = @{@"videoPath": @(argv[1]), @"videoFitMode": @"fit", @"videoPlaybackRate": @1.5};
        [view startAnimation];
        ProbePlayer *player = (ProbePlayer *)view.player;
        ProbeItem *item = (ProbeItem *)player.currentItem;
        check(player != nil && player.plays == 1, @"start uses the configured player");
        check([view.playerLayer.videoGravity isEqual:AVLayerVideoGravityResizeAspect], @"fit pass-through");
        check(fabsf(player.defaultRate - 1.5f) < 0.001f && player.muted, @"rate pass-through keeps mute policy");
        end(item);
        [view stopAnimation];
        NSUInteger plays = player.plays;
        finish(item, YES);
        check(player.plays == plays, @"late seek completion must not undo stopAnimation");
        [view startAnimation];
        end(item);
        [view stopAnimation];
        [view startAnimation];
        plays = player.plays;
        finish(item, YES);
        check(player.plays == plays, @"old seek must not cross stop/start generation");
        end(item);
        finish(item, YES);
        check(player.plays == plays + 1, @"current active loop resumes");
        end(item);
        plays = player.plays;
        finish(item, NO);
        check(player.plays == plays, @"failed seek must not resume");
        view.configuration = @{@"videoPath": @(argv[1]), @"videoFitMode": @"stretch", @"videoPlaybackRate": @9};
        NSUInteger reads = view.reads;
        for (int frame = 0; frame < 30; frame++) { [view animateOneFrame]; }
        check(reads == view.reads && player.defaultRate == 1.5, @"animation frames do not poll preferences continuously");
        view.now += 2.0;
        [view animateOneFrame];
        check(view.player == player, @"settings change reuses the decoder");
        check([view.playerLayer.videoGravity isEqual:AVLayerVideoGravityResize], @"stretch pass-through");
        check(player.defaultRate == 2, @"untrusted rate is bounded");
        NSString *other = [@(argv[1]) stringByAppendingString:@".mov"];
        check([@"video" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:nil], @"write second fixture");
        end(item);
        plays = player.plays;
        view.configuration = @{@"videoPath": other, @"videoPlaybackRate": @0.75};
        view.now += 2.0;
        [view animateOneFrame];
        ProbePlayer *replacement = (ProbePlayer *)view.player;
        check(replacement && replacement != player && replacement.plays == 1 && replacement.muted,
              @"path change replaces the player and starts playback while active");
        finish(item, YES);
        check(player.plays == plays, @"seek completion must not revive a replaced player");
        check([@"new video" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:nil], @"replace fixture");
        view.now += 2.0;
        [view animateOneFrame];
        check(view.player && view.player != replacement && view.player.defaultRate == 0.75, @"reload same-path replacement");
        NSString *still = [other stringByAppendingString:@".png"];
        NSBitmapImageRep *pixels = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:2 pixelsHigh:2
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
            bytesPerRow:0 bitsPerPixel:0];
        memset(pixels.bitmapData, 255, pixels.bytesPerRow * 2);
        NSData *png = [pixels representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        check([png writeToFile:still atomically:YES], @"write still fixture");
        view.configuration = @{@"videoPath": other, @"snapshotPath": still};
        view.now += 2.0;
        [view animateOneFrame];
        CALayer *picture = view.layer.sublayers.lastObject;
        check(!view.player && !view.messageLayer && picture.contents, @"explicit still replaces the previous video");
        [view setFrameSize:NSMakeSize(240, 120)];
        check(CGRectEqualToRect(picture.frame, view.bounds), @"snapshot resizes with the host");
        view.now += 2.0;
        [view animateOneFrame];
        check(picture == view.layer.sublayers.lastObject, @"unchanged image reuses the layer");
        check([png writeToFile:still atomically:YES], @"replace PNG in place");
        view.now += 2.0;
        [view animateOneFrame];
        check(picture != view.layer.sublayers.lastObject, @"same-path PNG replacement reloads");
        [view stopAnimation];
        view.configuration = @{@"videoPath": other};
        view.now += 2.0;
        [view animateOneFrame];
        check(!view.player, @"stopped instances never reactivate on a late timer");
        [view startAnimation];
        check(view.player && view.player.muted, @"disabling snapshots restores muted video");
        [view stopAnimation];
        NSLog(@"SAVER_LIFECYCLE_OK %@", english ? @"en" : @"ko");
    }
    return 0;
}
