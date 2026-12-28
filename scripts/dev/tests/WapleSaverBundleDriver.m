// Load the signed-on-disk principal class just like a bundle host, without installing or selecting it.
// Override the preference reader before initialization so no real saver settings or user files are read.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenSaver/ScreenSaver.h>
#import <objc/runtime.h>

static NSDictionary *fixture;
static NSDictionary *configuration(id instance, SEL selector) { return fixture; }
static void require(BOOL passed, NSString *reason) {
    if (!passed) { NSLog(@"Saver bundle error: %@", reason); exit(1); }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) { return 2; }
        [NSApplication sharedApplication];
        NSBundle *saver = [NSBundle bundleWithPath:@(argv[1])];
        NSError *error = nil;
        require([saver loadAndReturnError:&error], error.localizedDescription ?: @"bundle did not load");
        Class principal = saver.principalClass;
        require([principal isSubclassOfClass:ScreenSaverView.class] &&
                [NSStringFromClass(principal) isEqualToString:@"WapleSaverView"], @"wrong principal class");
        SEL reader = NSSelectorFromString(@"readConfiguration");
        Method method = class_getInstanceMethod(principal, reader);
        require(method != NULL, @"missing configuration reader");
        Class probe = objc_allocateClassPair(principal, "WapleIsolatedSaverHost", 0);
        require(probe && class_addMethod(probe, reader, (IMP)configuration, method_getTypeEncoding(method)),
                @"cannot isolate the preference reader");
        objc_registerClassPair(probe);
        fixture = @{};
        ScreenSaverView *view = [[probe alloc] initWithFrame:NSMakeRect(0, 0, 180, 120) isPreview:YES];
        [view startAnimation];
        [view animateOneFrame];
        CATextLayer *title = (CATextLayer *)view.layer.sublayers.lastObject;
        BOOL english = [@(argv[2]) isEqualToString:@"en"];
        require([title isKindOfClass:CATextLayer.class] &&
                [title.string containsString:english ? @"No video to play" : @"재생할 동영상이 없습니다"],
                [NSString stringWithFormat:@"missing localized status (%@, %@, expected %@, preferred %@)",
                     title, title.string, @(argv[2]), saver.preferredLocalizations]);
        [view stopAnimation];
        NSString *pngPath = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"still.png"];
        NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:2 pixelsHigh:2
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
            bytesPerRow:0 bitsPerPixel:0];
        memset(image.bitmapData, 255, image.bytesPerRow * 2);
        NSData *png = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        require([png writeToFile:pngPath options:NSDataWritingWithoutOverwriting error:nil], @"write private fixture");
        fixture = @{@"snapshotPath":pngPath};
        [view startAnimation];
        [view animateOneFrame];
        CALayer *snapshot = view.layer.sublayers.lastObject;
        require(snapshot.contents != nil && CGRectEqualToRect(snapshot.frame, view.bounds),
                @"actual bundle failed to display its snapshot");
        [view stopAnimation];
        puts("WAPLE_SAVER_BUNDLE_OK");
        return 0;
    }
}
