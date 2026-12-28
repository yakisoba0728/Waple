#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenSaver/ScreenSaver.h>
#import <pwd.h>
#import <unistd.h>
#import <math.h>

// Waple 화면보호기: kr.yaki.waple.saver 도메인의 videoPath 동영상(mp4/mov/m4v)을
// AVPlayerLayer 로 무한 루프(음소거) 재생한다. 사용자가 허용한 장면·웹·이미지 스냅샷은
// 정지 화면으로 표시한다. 호스트에서는 외부 웹 콘텐츠나 프로젝트 스크립트를 실행하지 않는다.
//
// SPM 은 .saver 번들 타깃을 만들 수 없으므로 이 파일은 scripts/package-app.sh 에서
// clang -bundle 로 직접 컴파일된다(레거시 legacyScreenSaver 호환을 위해 ObjC).
@interface WapleSaverView : ScreenSaverView
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic, strong) AVPlayerLayer *playerLayer;
@property(nonatomic, strong) CATextLayer *messageLayer;
@property(nonatomic, strong) CALayer *snapshotLayer;
@property(nonatomic, copy) NSDictionary *loadedSnapshotIdentity;
@property(nonatomic, copy) NSDictionary *configurationValues;
@property(nonatomic, copy) NSDictionary *failedIdentity;
@property(nonatomic) CFTimeInterval nextConfigurationCheck;
@property(nonatomic, strong) id endObserver;
@property(nonatomic, copy) NSString *loadedVideoPath;
@property(nonatomic, copy) NSDictionary *loadedVideoIdentity;
@property(nonatomic) BOOL hasLoadedContent;
@property(nonatomic) BOOL animationActive;
@property(nonatomic) NSUInteger playbackGeneration;
@end

@implementation WapleSaverView

- (instancetype)initWithFrame:(NSRect)frame isPreview:(BOOL)isPreview {
    self = [super initWithFrame:frame isPreview:isPreview];
    if (self) {
        self.wantsLayer = YES;
        self.layer = [CALayer layer];
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self setAnimationTimeInterval:1.0 / 30.0];
        [self reloadContentIfNeeded];
    }
    return self;
}

- (void)dealloc {
    [self tearDownContent];
}

- (void)startAnimation {
    [super startAnimation];
    self.animationActive = YES;
    self.playbackGeneration += 1;
    // ScreenSaverEngine은 같은 인스턴스에 start/stop을 반복 호출한다. 설정이 그대로인데
    // player/observer/layer를 매번 버리면 재생 위치가 0으로 돌아가고 디코더도 재생성된다.
    self.failedIdentity = nil;
    [self reloadContentIfNeeded];
    [self applyVideoSettings];
    [self.player play];
}

- (void)stopAnimation {
    self.animationActive = NO;
    self.playbackGeneration += 1;
    [self.player pause];
    [super stopAnimation];
}

- (void)animateOneFrame {
    if (!self.animationActive) { return; }
    if (self.player.currentItem.status == AVPlayerItemStatusFailed) {
        self.failedIdentity = self.loadedVideoIdentity;
        [self tearDownContent];
        [self showMessage:@"Waple\n동영상을 재생할 수 없습니다. Waple에서 다른 동영상 배경을 적용한 뒤 다시 시도하세요."];
    }
    if ([self configurationTime] >= self.nextConfigurationCheck) {
        AVPlayer *previous = self.player;
        [self reloadContentIfNeeded];
        [self applyVideoSettings];
        if (self.player && self.player != previous) { [self.player play]; }
    }
    [self layoutContent];  // 화면 크기 변화 대응(프리뷰↔전체화면)
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self layoutContent];
}

// 앱(ScreenSaverController)이 CFPreferences 로 써 준 동영상 경로.
// legacyScreenSaver 는 샌드박스라 CFPreferences 조회가 자기 컨테이너로 리다이렉트될 수 있어,
// 실패 시 실제 홈의 ~/Library/Preferences/kr.yaki.waple.saver.plist 를 직접 읽어 폴백한다.
- (CFTimeInterval)configurationTime { return CACurrentMediaTime(); }

- (NSDictionary *)readConfiguration {
    CFStringRef domain = CFSTR("kr.yaki.waple.saver");
    CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSArray *keys = @[@"videoPath", @"videoFitMode", @"videoPlaybackRate", @"snapshotPath"];
    NSDictionary *values = CFBridgingRelease(CFPreferencesCopyMultiple(
        (__bridge CFArrayRef)keys, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    if (values.count > 0) { return values; }
    struct passwd *pw = getpwuid(getuid());
    if (!pw || !pw->pw_dir) { return @{}; }
    NSString *plistPath = [NSString stringWithFormat:
        @"%s/Library/Preferences/kr.yaki.waple.saver.plist", pw->pw_dir];
    return [NSDictionary dictionaryWithContentsOfFile:plistPath] ?: @{};
}

- (id)configuredValueForKey:(NSString *)key { return self.configurationValues[key]; }

- (NSString *)configuredVideoPath {
    id value = [self configuredValueForKey:@"videoPath"];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

- (void)applyVideoSettings {
    id fit = [self configuredValueForKey:@"videoFitMode"];
    self.playerLayer.videoGravity = [fit isEqual:@"fit"] ? AVLayerVideoGravityResizeAspect
        : [fit isEqual:@"stretch"] ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspectFill;
    id rateValue = [self configuredValueForKey:@"videoPlaybackRate"];
    float rate = [rateValue isKindOfClass:NSNumber.class] ? [rateValue floatValue] : 1.0f;
    if (!isfinite(rate)) { rate = 1.0f; }
    rate = fmaxf(0.1f, fminf(2.0f, rate));
    if (self.player && self.player.defaultRate != rate) {
        self.player.defaultRate = rate;
        if (self.animationActive) { self.player.rate = rate; }
    }
}

// 존재하는 파일 + AVFoundation 이 확실히 재생하는 컨테이너만 허용.
- (BOOL)isPlayableVideoPath:(NSString *)path {
    BOOL isDirectory = NO;
    if (!path.isAbsolutePath || ![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDirectory]
        || isDirectory) {
        return NO;
    }
    return [@[ @"mp4", @"mov", @"m4v" ] containsObject:path.pathExtension.lowercaseString];
}

// 같은 경로의 파일이 원자적으로 교체됐는지 판별한다. 워크숍 재임포트는 최종 경로를
// 유지한 채 새 디렉터리를 옮겨 놓으므로 경로 비교만으로는 이전 AVPlayer가 남을 수 있다.
- (NSDictionary *)videoFileIdentityForPath:(NSString *)path {
    if (path.length == 0) {
        return nil;
    }
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
        return nil;
    }
    NSMutableDictionary *identity = [NSMutableDictionary dictionary];
    for (NSFileAttributeKey key in @[
        NSFileSystemNumber,
        NSFileSystemFileNumber,
        NSFileSize,
        NSFileCreationDate,
        NSFileModificationDate,
    ]) {
        id value = attributes[key];
        if (value) {
            identity[key] = value;
        }
    }
    return identity.count > 0 ? [identity copy] : nil;
}

// The app only publishes fitted PNGs. Validate the raster budget before decoding a preference path.
- (BOOL)showConfiguredSnapshot {
    NSString *path = [self configuredValueForKey:@"snapshotPath"];
    if (![path isKindOfClass:NSString.class] || !path.isAbsolutePath ||
        ![path.pathExtension.lowercaseString isEqualToString:@"png"]) { return NO; }
    NSDictionary *identity = [self videoFileIdentityForPath:path];
    if (!identity) { return NO; }
    if (self.snapshotLayer && [self.loadedSnapshotIdentity isEqual:identity]) { return YES; }
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) { return NO; }
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    double width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue];
    double height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue];
    CGImageRef image = NULL;
    if (width >= 1 && height >= 1 && width <= 16384 && height <= 16384 && width * height <= 33554432) {
        image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    }
    CFRelease(source);
    if (!image) { return NO; }
    [self tearDownContent];
    self.snapshotLayer = [CALayer layer];
    self.snapshotLayer.contents = (__bridge id)image;
    CGImageRelease(image);
    self.snapshotLayer.contentsGravity = kCAGravityResizeAspect;
    self.loadedSnapshotIdentity = identity;
    [self.layer addSublayer:self.snapshotLayer];
    [self layoutContent];
    return YES;
}

- (void)reloadContentIfNeeded {
    self.nextConfigurationCheck = [self configurationTime] + 1.0;
    self.configurationValues = [self readConfiguration];
    if ([self showConfiguredSnapshot]) { return; }
    NSString *path = [self configuredVideoPath];
    BOOL samePath = (path == nil && self.loadedVideoPath == nil)
        || [path isEqualToString:self.loadedVideoPath];
    BOOL playable = [self isPlayableVideoPath:path];
    NSDictionary *videoIdentity = playable ? [self videoFileIdentityForPath:path] : nil;
    // Only a restart, a different file or a replacement can recover a rejected stream.
    if (self.messageLayer && [self.failedIdentity isEqual:videoIdentity]) { return; }
    self.failedIdentity = nil;
    BOOL sameIdentity = !playable || (videoIdentity != nil
        && [videoIdentity isEqual:self.loadedVideoIdentity]);
    BOOL contentMatchesState = (playable && self.player != nil
        && self.player.currentItem.status != AVPlayerItemStatusFailed)
        || (!playable && self.player == nil);
    if (self.hasLoadedContent && samePath && sameIdentity && contentMatchesState) {
        return;
    }
    [self loadContentForPath:path];
}

- (void)loadContentForPath:(NSString *)path {
    [self tearDownContent];
    self.loadedVideoPath = [path copy];
    self.loadedVideoIdentity = [self videoFileIdentityForPath:path];
    self.hasLoadedContent = YES;
    if (![self isPlayableVideoPath:path]) {
        [self showMessage:@"Waple\n재생할 동영상이 없습니다 — Waple 메뉴에서 동영상 배경을 적용한 뒤 다시 시도하세요."];
        return;
    }

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]];
    self.player = [AVPlayer playerWithPlayerItem:item];
    self.player.muted = YES;  // 화면보호기는 항상 음소거
    self.player.actionAtItemEnd = AVPlayerActionAtItemEndNone;

    self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
    self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [self.layer addSublayer:self.playerLayer];

    // 끝까지 재생되면 처음으로 되감아 무한 루프.
    __weak typeof(self) weakSelf = self;
    self.endObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                    object:item
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *notification) {
        WapleSaverView *view = weakSelf;
        if (!view.animationActive || view.player.currentItem != item) { return; }
        NSUInteger generation = view.playbackGeneration;
        [item seekToTime:kCMTimeZero completionHandler:^(BOOL finished) {
            // AVFoundation may complete on another queue, after stop or after a replacement/start.
            dispatch_async(dispatch_get_main_queue(), ^{
                WapleSaverView *current = weakSelf;
                if (finished && current.animationActive && current.playbackGeneration == generation
                    && current.player.currentItem == item) {
                    [current.player play];
                }
            });
        }];
    }];

    [self layoutContent];
    [self applyVideoSettings];
}

// 검은 배경 위 중앙 안내 텍스트.
- (void)showMessage:(NSString *)message {
    self.messageLayer = [CATextLayer layer];
    NSBundle *bundle = [NSBundle bundleForClass:WapleSaverView.class];
    self.messageLayer.string = [bundle localizedStringForKey:message value:message table:nil];
    self.messageLayer.alignmentMode = kCAAlignmentCenter;
    self.messageLayer.wrapped = YES;
    self.messageLayer.fontSize = 22.0;
    self.messageLayer.foregroundColor = NSColor.whiteColor.CGColor;
    CGFloat scale = self.window.screen.backingScaleFactor;
    self.messageLayer.contentsScale = scale > 0.0 ? scale : 1.0;
    [self.layer addSublayer:self.messageLayer];
    [self layoutContent];
}

- (void)layoutContent {
    self.playerLayer.frame = self.bounds;
    self.snapshotLayer.frame = self.bounds;
    self.messageLayer.frame = NSMakeRect(32.0, NSMidY(self.bounds) - 40.0,
                                         NSWidth(self.bounds) - 64.0, 80.0);
}

- (void)tearDownContent {
    self.playbackGeneration += 1;
    if (self.endObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.endObserver];
        self.endObserver = nil;
    }
    [self.player pause];
    self.player = nil;
    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    [self.messageLayer removeFromSuperlayer];
    self.messageLayer = nil;
    [self.snapshotLayer removeFromSuperlayer];
    self.snapshotLayer = nil;
    self.loadedSnapshotIdentity = nil;
    self.loadedVideoPath = nil;
    self.loadedVideoIdentity = nil;
    self.hasLoadedContent = NO;
}

@end
