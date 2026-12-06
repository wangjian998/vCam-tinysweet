#import "image_utils.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <ImageIO/ImageIO.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// Shared with the SpringBoard menu through settings.plist.
typedef NS_ENUM(NSUInteger, VCamMode) {
    VCamModeNone = 0,
    VCamModeImage,
    VCamModeVideo,
    VCamModeFrames,
    VCamModeReader
};

static NSObject *sLock = nil;
static dispatch_once_t sLockOnce;
static CIContext *sRenderContext = nil;
static CGColorSpaceRef sRenderColorSpace = NULL;
static UIImage *sReplacementImage = nil;
static AVPlayer *sVideoPlayer = nil;
static AVPlayerItemVideoOutput *sVideoOutput = nil;
static id sVideoEndObserver = nil;
static CVPixelBufferRef sCurrentVideoBuffer = NULL;
static CGAffineTransform sVideoPreferredTransform = {1, 0, 0, 1, 0, 0};
static VCamMode sCurrentMode = VCamModeNone;
static BOOL sEnabled = NO;
static CGFloat sOffsetX = 0.0;
static CGFloat sOffsetY = 0.0;
static CGFloat sZoom = 1.0;
static NSInteger sRotation = 0;
static NSUInteger sRefreshTicks = 0;
static NSUInteger sLoadGeneration = 0;
static BOOL sHasReadSettings = NO;
static BOOL sIsLoading = NO;
static NSString *sRequestedPath = nil;
static NSString *sLoadedPath = nil;
static BOOL sHasLoggedFirstRender = NO;
static dispatch_queue_t sVideoFrameQueue = nil;
static dispatch_source_t sVideoFrameTimer = nil;
static BOOL sHasLoggedFirstVideoFrame = NO;
static CFTimeInterval sNextLoadRetryTime = 0.0;
static NSUInteger sLoadFailureCount = 0;
static CFTimeInterval sLastCameraFrameAt = 0.0;
static BOOL sVideoPlaybackPausedByUser = NO;
static BOOL sVideoPausedForCameraIdle = NO;
// Frame-sequence mode: the menu process pre-decodes the clip into JPEG frames, so
// the camera service only ever touches ImageIO (the path that already works for
// still photos) and never hosts an AVPlayer inside mediaserverd.
static NSArray<NSString *> *sFramePaths = nil;
static NSString *sLoadedFramesPath = nil;
static NSUInteger sFrameIndex = 0;
static UIImage *sFrameImage = nil;
static dispatch_source_t sFrameTimer = nil;
static const CGFloat sFrameInterval = 1.0 / 20.0;
// Decoder mode: AVAssetReader drives VideoToolbox directly and hands back
// IOSurface-backed pixel buffers, so frames reach the renderer as GPU textures
// with no JPEG decode and no per-frame CPU upload.
static NSObject *sReaderLock = nil;
static AVAssetReader *sReader = nil;
static AVAssetReaderOutput *sReaderOutput = nil;
static dispatch_source_t sReaderTimer = nil;
static NSString *sReaderPath = nil;
static NSString *sReaderFailedPath = nil;
static BOOL sReaderStarting = NO;
static CGAffineTransform sReaderPreferredTransform = {1, 0, 0, 1, 0, 0};
static CFTimeInterval sLastReaderRestartAt = 0.0;
static BOOL sReaderRestartPending = NO;
static NSInteger sReaderRestartFailures = 0;

static void VCamEnsureState(void) {
    dispatch_once(&sLockOnce, ^{
        sLock = [[NSObject alloc] init];
        sRenderContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO
        }];
        sRenderColorSpace = CGColorSpaceCreateDeviceRGB();
        sReaderLock = [[NSObject alloc] init];
        dispatch_queue_attr_t videoQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sVideoFrameQueue = dispatch_queue_create("com.tinysweet.vcam.video-frame-pump", videoQueueAttributes);
    });
}

static CGFloat VCamNumber(id value, CGFloat fallback) {
    return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
}

static void VCamStopVideoFramePumpLocked(void);
static void VCamStopVideoPlaybackLocked(void);

static void VCamStopVideoFramePumpLocked(void) {
    if (sVideoFrameTimer) {
        dispatch_source_cancel(sVideoFrameTimer);
        sVideoFrameTimer = nil;
    }
}

static void VCamStopFrameTimerLocked(void) {
    if (sFrameTimer) {
        dispatch_source_cancel(sFrameTimer);
        sFrameTimer = nil;
    }
}

static NSArray<NSString *> *VCamCollectFramePaths(NSString *directory) {
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        if ([name.pathExtension.lowercaseString isEqualToString:@"jpg"]) {
            [paths addObject:[directory stringByAppendingPathComponent:name]];
        }
    }
    return paths;
}

static UIImage *VCamDecodeFrameFile(NSString *path) {
    if (path.length == 0) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!imageRef) return nil;
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    return image;
}

static void VCamStartFrameSequenceLocked(void) {
    if (sFrameTimer || sFramePaths.count == 0 || !sEnabled) return;
    if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sFrameTimer = timer;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(sFrameInterval * (CGFloat)NSEC_PER_SEC),
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            NSString *nextPath = nil;
            @synchronized (sLock) {
                if (sCurrentMode != VCamModeFrames || !sEnabled || sFramePaths.count == 0) return;
                sFrameIndex = (sFrameIndex + 1) % sFramePaths.count;
                nextPath = sFramePaths[sFrameIndex];
            }
            UIImage *nextFrame = VCamDecodeFrameFile(nextPath);
            if (!nextFrame) return;
            @synchronized (sLock) {
                if (sCurrentMode != VCamModeFrames) return;
                sFrameImage = nextFrame;
            }
        }
    });
    dispatch_resume(timer);
}

// Reject placeholder / not-yet-decoded frames. A black frame accepted here is
// redrawn on every camera callback, which shows up as a fully black preview.
static BOOL VCamPixelBufferHasContent(CVPixelBufferRef buffer) {
    if (!buffer) return NO;
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return YES;
    BOOL hasContent = NO;
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buffer);
    if (base) {
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(buffer);
        size_t height = CVPixelBufferGetHeight(buffer);
        size_t width = CVPixelBufferGetWidth(buffer);
        uint64_t sum = 0;
        for (size_t y = height / 2; y < MIN(height, height / 2 + 8); y++) {
            uint8_t *row = base + y * bytesPerRow;
            for (size_t x = 0; x + 3 < MIN(width, 256); x += 4) sum += row[x] + row[x + 1] + row[x + 2];
        }
        hasContent = sum > 0;
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return hasContent;
}

// Pull decoded frames away from BWNodeOutput's real-time camera callback.
// The camera callback only consumes the newest cached pixel buffer; it never
// asks AVPlayer to decode or synchronize a frame itself.
static void VCamStartVideoFramePumpLocked(void) {
    if (sVideoFrameTimer || !sVideoPlayer || !sVideoOutput || !sEnabled) return;
    if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sVideoFrameTimer = timer;
    VCamSetRuntimeStatus(@"videoFramePump", @"starting");
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 30,
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
        AVPlayer *player = nil;
        AVPlayerItemVideoOutput *output = nil;
        @synchronized (sLock) {
            if (sCurrentMode != VCamModeVideo || !sEnabled || sVideoPlayer == nil || sVideoOutput == nil) return;
            // mediaserverd can keep the player alive after Camera is dismissed.
            // Stop decoding while no camera frames are flowing; it will resume
            // automatically when the camera pipeline starts calling us again.
            if (sLastCameraFrameAt > 0.0 && CACurrentMediaTime() - sLastCameraFrameAt > 2.0) {
                [sVideoPlayer pause];
                sVideoPausedForCameraIdle = YES;
                sHasLoggedFirstVideoFrame = NO;
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                return;
            }
            player = sVideoPlayer;
            output = sVideoOutput;
        }

        if (player.timeControlStatus != AVPlayerTimeControlStatusPlaying
            && ![VCamCopySetting(VCamVideoPausedKey) boolValue]) {
            [player play];
        }

        AVPlayerItem *activeItem = player.currentItem;
        if (player.status == AVPlayerStatusFailed || activeItem.status == AVPlayerItemStatusFailed) {
            NSString *failureDetail = activeItem.error.localizedDescription ?: player.error.localizedDescription ?: @"AVPlayer reported a playback failure";
            @synchronized (sLock) {
                if (sVideoPlayer == player) {
                    NSString *failedPath = [sLoadedPath copy];
                    VCamStopVideoPlaybackLocked();
                    sCurrentMode = VCamModeNone;
                    // Keep this path marked as handled so a failing codec does not
                    // trigger an endless reload loop on every camera frame.
                    sLoadedPath = failedPath;
                    VCamSetRuntimeStatus(@"videoFramePump", @"player-failed");
                    VCamSetRuntimeStatus(@"videoPlayerError", failureDetail);
                    VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                    VCamSetRuntimeStatus(@"mediaDetail", failureDetail);
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                }
            }
            return;
        }

        CMTime itemTime = [output itemTimeForHostTime:CACurrentMediaTime()];
        if (!CMTIME_IS_VALID(itemTime) || !CMTIME_IS_NUMERIC(itemTime)) itemTime = player.currentTime;
        if (![output hasNewPixelBufferForItemTime:itemTime]) return;

        CVPixelBufferRef nextBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        if (!nextBuffer) return;
        if (!VCamPixelBufferHasContent(nextBuffer)) { CVPixelBufferRelease(nextBuffer); return; }

        BOOL accepted = NO;
        @synchronized (sLock) {
            if (sCurrentMode == VCamModeVideo && sEnabled && sVideoPlayer == player && sVideoOutput == output) {
                CVPixelBufferRef previousBuffer = sCurrentVideoBuffer;
                sCurrentVideoBuffer = nextBuffer; // transfer the +1 reference returned by AVPlayerItemVideoOutput
                nextBuffer = NULL;
                if (previousBuffer) CVPixelBufferRelease(previousBuffer);
                accepted = YES;
            }
        }
        if (nextBuffer) CVPixelBufferRelease(nextBuffer);

        if (accepted) {
            @synchronized (sLock) {
                if (!sHasLoggedFirstVideoFrame && sCurrentVideoBuffer) {
                    sHasLoggedFirstVideoFrame = YES;
                    size_t width = CVPixelBufferGetWidth(sCurrentVideoBuffer);
                    size_t height = CVPixelBufferGetHeight(sCurrentVideoBuffer);
                    VCamSetRuntimeStatus(@"videoFramePump", @"active");
                    VCamSetRuntimeStatus(@"videoFrameSize", [NSString stringWithFormat:@"%zux%zu", width, height]);
                }
            }
        }
        }
    });
    dispatch_resume(timer);
}

// MARK: - Decoder path (AVAssetReader + VideoToolbox)

static void VCamCloseReaderLocked(void) {
    if (sReader) {
        [sReader cancelReading];
        sReader = nil;
    }
    sReaderOutput = nil;
}

static void VCamStopReaderLocked(void) {
    if (sReaderTimer) {
        dispatch_source_cancel(sReaderTimer);
        sReaderTimer = nil;
    }
    VCamCloseReaderLocked();
    sReaderPath = nil;
    sReaderRestartPending = NO;
    sReaderRestartFailures = 0;
}

static BOOL VCamBuildReaderLocked(NSString *path) {
    if (path.length == 0) return NO;
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    AVAssetTrack *track = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!track) {
        VCamSetRuntimeStatus(@"readerBuildError", @"视频中没有画面轨道");
        return NO;
    }
    if (!CMTIME_IS_NUMERIC(asset.duration) || CMTimeGetSeconds(asset.duration) <= 0.0) {
        VCamSetRuntimeStatus(@"readerBuildError", @"视频时长无效或文件不可读");
        return NO;
    }

    CGAffineTransform preferred = track.preferredTransform;
    // Keep the decoder output in the track's stored (unrotated) orientation and let
    // the renderer apply preferredTransform, exactly like the photo path. Baking the
    // rotation into the composition made preview and still capture disagree.
    CGFloat width = fabs(track.naturalSize.width);
    CGFloat height = fabs(track.naturalSize.height);
    if (width < 2.0 || height < 2.0) return NO;

    CGFloat scale = MIN(1.0, 1280.0 / MAX(width, height));
    CGFloat outputWidth = floor(width * scale / 2.0) * 2.0;
    CGFloat outputHeight = floor(height * scale / 2.0) * 2.0;
    if (outputWidth < 2.0 || outputHeight < 2.0) return NO;

    AVMutableVideoComposition *composition = [AVMutableVideoComposition videoComposition];
    composition.renderSize = CGSizeMake(outputWidth, outputHeight);
    composition.frameDuration = CMTimeMake(1, 30);
    AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
    AVMutableVideoCompositionLayerInstruction *layerInstruction =
        [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:track];
    [layerInstruction setTransform:CGAffineTransformIdentity atTime:kCMTimeZero];
    instruction.layerInstructions = @[layerInstruction];
    composition.instructions = @[instruction];
    sReaderPreferredTransform = preferred;

    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader || error) return NO;

    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    AVAssetReaderVideoCompositionOutput *output =
        [[AVAssetReaderVideoCompositionOutput alloc] initWithVideoTracks:@[track] videoSettings:settings];
    output.videoComposition = composition;
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return NO;
    [reader addOutput:output];
    if (![reader startReading]) return NO;

    sReader = reader;
    sReaderOutput = output;
    sReaderPath = [path copy];
    return YES;
}

static BOOL VCamStoreSampleBufferLocked(CMSampleBufferRef sampleBuffer) {
    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return NO;
    CVPixelBufferRetain(pixelBuffer);
    @synchronized (sLock) {
        CVPixelBufferRef previous = sCurrentVideoBuffer;
        sCurrentVideoBuffer = pixelBuffer;
        if (previous) CVPixelBufferRelease(previous);
    }
    return YES;
}

static void VCamStartReaderPumpLocked(void) {
    if (sReaderTimer || !sEnabled) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sReaderTimer = timer;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 30,
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) return;

            CFTimeInterval idle = 0.0;
            @synchronized (sLock) {
                if (sCurrentMode != VCamModeReader || !sEnabled) return;
                if (sLastCameraFrameAt > 0.0) idle = CACurrentMediaTime() - sLastCameraFrameAt;
            }
            if (idle > 2.0) return;

            CMSampleBufferRef sampleBuffer = NULL;
            BOOL needRestart = NO;
            @synchronized (sReaderLock) {
                if (!sReaderOutput) {
                    needRestart = YES;
                } else {
                    sampleBuffer = [sReaderOutput copyNextSampleBuffer];
                    if (!sampleBuffer) needRestart = YES;
                }
            }

            if (sampleBuffer) {
                BOOL stored = VCamStoreSampleBufferLocked(sampleBuffer);
                CFRelease(sampleBuffer);
                if (stored) {
                    static BOOL loggedDecoderFrame = NO;
                    if (!loggedDecoderFrame) {
                        loggedDecoderFrame = YES;
                        VCamSetRuntimeStatus(@"videoFramePump", @"decoder");
                        VCamSetRuntimeStatus(@"videoFrameSize", @"解码直出 30 帧");
                    }
                }
                return;
            }

            if (needRestart) {
                // Rebuilding the reader means a fresh AVAssetReader + composition, which
                // costs tens of milliseconds. Doing that inline on the 30fps pump stalls
                // frame delivery long enough for the Camera app to time out, so throttle
                // it and hand the work to the queue without blocking this tick.
                CFTimeInterval nowAt = CACurrentMediaTime();
                if (sReaderRestartPending || nowAt - sLastReaderRestartAt < 0.5) return;
                NSString *path = nil;
                @synchronized (sReaderLock) { path = [sReaderPath copy]; }
                if (path.length == 0) return;

                sLastReaderRestartAt = nowAt;
                sReaderRestartPending = YES;
                dispatch_async(sVideoFrameQueue, ^{
                    @autoreleasepool {
                        BOOL rebuilt = NO;
                        AVAssetReader *previousReader = nil;
                        AVAssetReaderOutput *previousOutput = nil;
                        NSString *previousPath = nil;
                        @synchronized (sReaderLock) {
                            if (sEnabled && sCurrentMode == VCamModeReader) {
                                // Build the next pass first and swap afterwards: tearing the old
                                // reader down up front releases the IOSurfaces the still-displayed
                                // frame came from, which renders black until the new pass starts.
                                previousReader = sReader;
                                previousOutput = sReaderOutput;
                                previousPath = sReaderPath;
                                sReader = nil;
                                sReaderOutput = nil;
                                rebuilt = VCamBuildReaderLocked(path);
                                if (!rebuilt) {
                                    sReader = previousReader;
                                    sReaderOutput = previousOutput;
                                    sReaderPath = previousPath;
                                }
                            }
                        }
                        if (rebuilt) {
                            if (previousReader) [previousReader cancelReading];
                            sReaderRestartFailures = 0;
                            sReaderRestartPending = NO;
                            VCamSetRuntimeStatus(@"videoFramePump", @"decoder");
                            return;
                        }

                        // Never drop out of reader mode here: leaving the last decoded frame on
                        // screen is far better than going black. Just back off before retrying.
                        sReaderRestartFailures++;
                        sReaderRestartPending = NO;
                        if (sReaderRestartFailures >= 4) {
                            sReaderRestartFailures = 0;
                            sLastReaderRestartAt = CACurrentMediaTime() + 1.5;
                            VCamSetRuntimeStatus(@"mediaDetail", @"视频循环重试中，画面停在上一帧");
                        }
                    }
                });
            }
        }
    });
    dispatch_resume(timer);
}

static void VCamStopVideoPlaybackLocked(void) {
    VCamStopVideoFramePumpLocked();
    if (sVideoEndObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:sVideoEndObserver];
        sVideoEndObserver = nil;
    }
    [sVideoPlayer pause];
    [sVideoPlayer replaceCurrentItemWithPlayerItem:nil];
    sVideoPlayer = nil;
    sVideoOutput = nil;
    if (sCurrentVideoBuffer) {
        CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = NULL;
    }
    sVideoPreferredTransform = CGAffineTransformIdentity;
    sHasLoggedFirstVideoFrame = NO;
    sVideoPlaybackPausedByUser = NO;
    sVideoPausedForCameraIdle = NO;
    VCamSetRuntimeStatus(@"videoFramePump", @"stopped");
}

static BOOL VCamDecodeImage(NSString *path, UIImage **imageOut) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!imageSource) {
        VCamSetRuntimeStatus(@"mediaState", @"image-open-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"无法从共享素材目录打开所选照片");
        return NO;
    }

    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, NULL));
    NSUInteger width = [properties[(NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    NSUInteger maxDimension = MAX(width, height);
    if (maxDimension == 0) maxDimension = 32768;

    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDimension),
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, (__bridge CFDictionaryRef)options);
    CFRelease(imageSource);
    if (!imageRef) {
        VCamSetRuntimeStatus(@"mediaState", @"image-decode-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"无法按原始像素解码所选照片");
        return NO;
    }

    size_t decodedWidth = CGImageGetWidth(imageRef);
    size_t decodedHeight = CGImageGetHeight(imageRef);
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    if (imageOut) *imageOut = image;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"照片已解码（%zux%zu，原始像素）", decodedWidth, decodedHeight]);
    return YES;
}

static BOOL VCamPrepareVideo(NSString *path,
                             AVPlayer **playerOut,
                             AVPlayerItemVideoOutput **outputOut,
                             id *observerOut,
                             CGAffineTransform *preferredTransformOut) {
    if (playerOut) *playerOut = nil;
    if (outputOut) *outputOut = nil;
    if (observerOut) *observerOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    if (!videoTrack) {
        VCamSetRuntimeStatus(@"mediaState", @"video-track-missing");
        VCamSetRuntimeStatus(@"mediaDetail", @"所选文件没有可读取的视频轨");
        return NO;
    }

    NSDictionary *pixelAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    AVPlayerItemVideoOutput *videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:pixelAttributes];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    [item addOutput:videoOutput];
    // Keep a small decode-ahead window. The camera render callback consumes
    // cached frames from a separate queue, so AVPlayer can use normal stall recovery.
    item.preferredForwardBufferDuration = 0.25;

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.volume = 0.0;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = YES;

    __weak AVPlayer *weakPlayer = player;
    id endObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                        object:item
                                                                         queue:nil
                                                                    usingBlock:^(NSNotification *notification) {
        AVPlayer *activePlayer = weakPlayer;
        if (!activePlayer || activePlayer.currentItem != notification.object) return;
        [activePlayer seekToTime:kCMTimeZero
                 toleranceBefore:kCMTimeZero
                  toleranceAfter:kCMTimeZero
               completionHandler:^(BOOL finished) {
            if ((finished || activePlayer.currentItem) && ![VCamCopySetting(VCamVideoPausedKey) boolValue]) {
                [activePlayer play];
            }
        }];
    }];

    if (playerOut) *playerOut = player;
    if (outputOut) *outputOut = videoOutput;
    if (observerOut) *observerOut = endObserver;
    if (preferredTransformOut) *preferredTransformOut = videoTrack.preferredTransform;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
    VCamSetRuntimeStatus(@"mediaDetail", @"视频已就绪；导入视频已归一化为相机友好的 1080p/30 帧");
    return YES;
}

static BOOL VCamOpenSelectedMediaForRead(NSString *path) {
    if (path.length == 0) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", @"所选素材路径为空");
        return NO;
    }

    // The selected media is copied by SpringBoard into /tmp/VCamMedia.
    // This intentionally uses the same direct filesystem access pattern as
    // the original working /tmp/test.png implementation, without sandbox tokens.
    errno = 0;
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (descriptor < 0) {
        int savedErrno = errno;
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaFileOpenErrno", @(savedErrno));
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"打开失败（errno %d: %s）；路径 %@", savedErrno, strerror(savedErrno), path]);
        return NO;
    }

    struct stat fileInfo;
    BOOL regularFile = fstat(descriptor, &fileInfo) == 0 && S_ISREG(fileInfo.st_mode);
    int statErrno = errno;
    close(descriptor);
    if (!regularFile) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"invalid-file");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"所选路径不是常规文件（errno %d: %s）", statErrno, strerror(statErrno)]);
        return NO;
    }

    VCamSetRuntimeStatus(@"mediaFileAccess", @"readable");
    VCamSetRuntimeStatus(@"mediaFileOpenErrno", @0);
    VCamSetRuntimeStatus(@"mediaFileSize", @((unsigned long long)fileInfo.st_size));
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"相机服务可读取（%llu 字节）", (unsigned long long)fileInfo.st_size]);
    return YES;
}

static BOOL VCamDecodeMedia(NSString *path,
                            UIImage **imageOut,
                            AVPlayer **playerOut,
                            AVPlayerItemVideoOutput **videoOutputOut,
                            id *observerOut,
                            CGAffineTransform *preferredTransformOut) {
    if (imageOut) *imageOut = nil;
    if (playerOut) *playerOut = nil;
    if (videoOutputOut) *videoOutputOut = nil;
    if (observerOut) *observerOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    if (!VCamOpenSelectedMediaForRead(path)) return NO;

    NSString *extension = path.pathExtension.lowercaseString;
    NSSet *videoExtensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    if ([mediaType isEqualToString:@"video"] || [videoExtensions containsObject:extension]) {
        return VCamPrepareVideo(path, playerOut, videoOutputOut, observerOut, preferredTransformOut);
    }
    return VCamDecodeImage(path, imageOut);
}

void loadReplacementMedia(void) {
    VCamEnsureState();

    NSString *newPath = nil;
    NSUInteger generation = 0;
    BOOL shouldStartLoad = NO;

    @synchronized (sLock) {
        sLastCameraFrameAt = CACurrentMediaTime();
        sRefreshTicks++;
        if (sHasReadSettings && (sRefreshTicks % 10) != 0) return;
        sHasReadSettings = YES;

        id enabledValue = VCamCopySetting(VCamEnabledKey);
        if (enabledValue) {
            sEnabled = [enabledValue boolValue];
            VCamSetRuntimeStatus(@"enabledSettingRead", @"confirmed");
        } else {
            // notify_get_state can briefly fail while SpringBoard is publishing
            // the value. A transient miss must not restore the live camera feed.
            // Preserve the last confirmed Enabled value instead of defaulting OFF.
            VCamSetRuntimeStatus(@"enabledSettingRead", @"transient-miss-kept-last-value");
        }
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));
        sOffsetX = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetXKey), 0.0)));
        sOffsetY = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetYKey), 0.0)));
        sZoom = MAX(0.1, MIN(10.0, VCamNumber(VCamCopySetting(VCamZoomKey), 1.0)));
        sRotation = (NSInteger)VCamNumber(VCamCopySetting(VCamRotationKey), 0);
        BOOL videoPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];

        id pathValue = VCamCopySetting(VCamMediaPathKey);
        NSString *observedPath = [pathValue isKindOfClass:[NSString class]] ? [(NSString *)pathValue copy] : nil;
        NSString *observedType = VCamCopySetting(VCamMediaTypeKey);
        id framesValue = VCamCopySetting(VCamFramesPathKey);
        NSString *framesPath = [framesValue isKindOfClass:[NSString class]] ? [(NSString *)framesValue copy] : nil;
        if (framesPath.length == 0 && sLoadedFramesPath) sLoadedFramesPath = nil;
        VCamSetRuntimeStatus(@"mediaSelectionReceived", @(observedPath.length > 0));
        VCamSetRuntimeStatus(@"mediaSelectionTransport", @"Darwin Notify");
        VCamSetRuntimeStatus(@"mediaSelectionFilename", observedPath.lastPathComponent ?: @"");
        VCamSetRuntimeStatus(@"mediaSelectionType", observedType ?: @"unknown");

        if (!sEnabled) {
            if (sCurrentMode == VCamModeVideo) {
                [sVideoPlayer pause];
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            if (sFrameTimer) {
                VCamStopFrameTimerLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            if (sReaderTimer) {
                dispatch_source_cancel(sReaderTimer);
                sReaderTimer = nil;
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"disabled");
            VCamSetRuntimeStatus(@"mediaDetail", @"画面替换已关闭");
            return;
        }
        if (![pathValue isKindOfClass:[NSString class]] || [(NSString *)pathValue length] == 0) {
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"no-selection");
            VCamSetRuntimeStatus(@"mediaDetail", @"相机服务尚未收到所选素材路径");
            return;
        }

        // Prefer the decoder path: AVAssetReader drives hardware decode straight into
        // IOSurface-backed buffers, so frames are GPU textures with no JPEG decode
        // and no per-frame CPU upload. Falls back to the frame sequence if unavailable.
        BOOL isVideoSelection = [observedType isEqualToString:@"video"] ||
            [@[@"mp4", @"mov", @"m4v", @"qt", @"3gp", @"3g2", @"avi", @"mts", @"m2ts"] containsObject:observedPath.pathExtension.lowercaseString];
        if (isVideoSelection && sCurrentMode != VCamModeReader
            && ![observedPath isEqualToString:sReaderPath]
            && ![observedPath isEqualToString:sReaderFailedPath]
            && !sReaderStarting) {
            sReaderStarting = YES;
            NSString *videoPath = [observedPath copy];
            sLoadGeneration++;
            NSUInteger readerGeneration = sLoadGeneration;
            dispatch_async(sVideoFrameQueue, ^{
                @autoreleasepool {
                    BOOL started = NO;
                    @synchronized (sReaderLock) {
                        VCamStopReaderLocked();
                        started = VCamBuildReaderLocked(videoPath);
                    }

                    BOOL stale = NO;
                    @synchronized (sLock) {
                        sReaderStarting = NO;
                        stale = (readerGeneration != sLoadGeneration);
                        if (!stale) {
                            if (!started) {
                                sReaderFailedPath = [videoPath copy];
                                VCamSetRuntimeStatus(@"videoDecodeMode", @"frame-sequence");
                            } else {
                                VCamStopFrameTimerLocked();
                                sFramePaths = nil;
                                sFrameImage = nil;
                                sLoadedFramesPath = nil;
                                VCamStopVideoPlaybackLocked();
                                sVideoPreferredTransform = sReaderPreferredTransform;
                                sCurrentMode = VCamModeReader;
                                VCamSetRuntimeStatus(@"videoDecodeMode", @"hardware-decoder");
                                VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                                VCamSetRuntimeStatus(@"mediaDetail", @"视频已就绪（硬件解码 30 帧）");
                                VCamSetRuntimeStatus(@"videoFramePump", @"decoder-starting");
                                VCamStartReaderPumpLocked();
                            }
                        }
                    }

                    if (stale) {
                        @synchronized (sReaderLock) { VCamStopReaderLocked(); }
                    }
                }
            });
        }

        // The JPEG frame sequence is only a fallback. For a video selection the decoder
        // path above is started in this same pass, and preparing the frame sequence here
        // bumps sLoadGeneration, which makes that decoder job consider itself stale and
        // tear itself down. So skip the frame sequence while the decoder can still handle
        // this clip; it takes over only after the decoder has actually failed for it.
        BOOL decoderOwnsVideo = isVideoSelection &&
            (observedPath.length > 0) &&
            ![observedPath isEqualToString:sReaderFailedPath];
        if (framesPath.length > 0 && sCurrentMode != VCamModeReader && !decoderOwnsVideo) {
            if (![framesPath isEqualToString:sLoadedFramesPath]) {
                sLoadedFramesPath = [framesPath copy];
                sLoadedPath = nil;
                sCurrentMode = VCamModeNone;
                sReplacementImage = nil;
                VCamStopVideoPlaybackLocked();
                VCamStopFrameTimerLocked();
                sFramePaths = nil;
                sFrameImage = nil;
                VCamSetRuntimeStatus(@"replacementRendered", @NO);
                VCamSetRuntimeStatus(@"mediaState", @"loading");
                VCamSetRuntimeStatus(@"mediaDetail", @"正在加载视频帧序列");
                VCamSetRuntimeStatus(@"videoFramePump", @"frames-loading");
                sLoadGeneration++;
                NSUInteger frameGeneration = sLoadGeneration;
                NSString *directory = [framesPath copy];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool {
                        NSArray<NSString *> *paths = VCamCollectFramePaths(directory);
                        UIImage *firstFrame = paths.count ? VCamDecodeFrameFile(paths.firstObject) : nil;
                        @synchronized (sLock) {
                            if (frameGeneration != sLoadGeneration) return;
                            if (![directory isEqualToString:sLoadedFramesPath]) return;
                            if (paths.count == 0 || !firstFrame) {
                                sLoadedFramesPath = nil;
                                VCamSetRuntimeStatus(@"mediaState", @"load-failed");
                                VCamSetRuntimeStatus(@"mediaDetail", @"视频帧序列为空，已回退到视频解码");
                                VCamSetRuntimeStatus(@"videoFramePump", @"frames-failed");
                                return;
                            }
                            sFramePaths = paths;
                            sFrameIndex = 0;
                            sFrameImage = firstFrame;
                            sCurrentMode = VCamModeFrames;
                            sIsLoading = NO;
                            VCamSetRuntimeStatus(@"mediaState", @"loaded-frames");
                            VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"视频帧序列已就绪（%lu 帧）", (unsigned long)paths.count]);
                            if ([VCamCopySetting(VCamVideoPausedKey) boolValue]) {
                                VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                            } else {
                                VCamSetRuntimeStatus(@"videoFramePump", @"frames");
                                VCamStartFrameSequenceLocked();
                            }
                        }
                    }
                });
                return;
            }

            if (sCurrentMode == VCamModeFrames) {
                if (videoPaused) {
                    if (sFrameTimer) {
                        VCamStopFrameTimerLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else if (!sFrameTimer) {
                    VCamStartFrameSequenceLocked();
                    VCamSetRuntimeStatus(@"videoFramePump", @"frames");
                }
                return;
            }
            return;
        }

        newPath = observedPath;
        if ([newPath isEqualToString:sLoadedPath]) {
            if (sCurrentMode == VCamModeVideo && sVideoPlayer) {
                if (videoPaused) {
                    if (!sVideoPlaybackPausedByUser) {
                        sVideoPlaybackPausedByUser = YES;
                        [sVideoPlayer pause];
                        VCamStopVideoFramePumpLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else if (sVideoPlaybackPausedByUser || sVideoPausedForCameraIdle || !sVideoFrameTimer) {
                    sVideoPlaybackPausedByUser = NO;
                    sVideoPausedForCameraIdle = NO;
                    [sVideoPlayer play];
                    VCamStartVideoFramePumpLocked();
                }
            }
            return;
        }
        if (sIsLoading && [newPath isEqualToString:sRequestedPath]) return;
        if (sNextLoadRetryTime > CACurrentMediaTime() && [newPath isEqualToString:sRequestedPath]) return;

        sLoadGeneration++;
        generation = sLoadGeneration;
        if (sRequestedPath && ![newPath isEqualToString:sRequestedPath]) {
            sLoadFailureCount = 0;
        }
        sRequestedPath = [newPath copy];
        sNextLoadRetryTime = 0.0;
        sIsLoading = YES;
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        VCamStopVideoPlaybackLocked();
        sHasLoggedFirstRender = NO;
        VCamSetRuntimeStatus(@"replacementRendered", @NO);
        VCamSetRuntimeStatus(@"replacementRenderedAt", nil);
        VCamSetRuntimeStatus(@"renderError", nil);
        VCamSetRuntimeStatus(@"mediaState", @"loading");
        VCamSetRuntimeStatus(@"mediaDetail", @"正在相机服务中打开素材");
        shouldStartLoad = YES;
    }

    if (!shouldStartLoad) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *image = nil;
            AVPlayer *player = nil;
            AVPlayerItemVideoOutput *videoOutput = nil;
            id endObserver = nil;
            CGAffineTransform preferredTransform = CGAffineTransformIdentity;
            BOOL success = VCamDecodeMedia(newPath, &image, &player, &videoOutput, &endObserver, &preferredTransform);

            @synchronized (sLock) {
                if (generation != sLoadGeneration) {
                    [player pause];
                    if (endObserver) [[NSNotificationCenter defaultCenter] removeObserver:endObserver];
                    return;
                }
                sIsLoading = NO;
                if (!success) {
                    sLoadedPath = nil;
                    sRequestedPath = [newPath copy];
                    sLoadFailureCount++;
                    CFTimeInterval retryDelay = MIN(30.0, 3.0 * (double)sLoadFailureCount);
                    sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
                    VCamSetRuntimeStatus(@"mediaRetryCount", @(sLoadFailureCount));
                    VCamSetRuntimeStatus(@"mediaRetryAfterSeconds", @(retryDelay));
                    VCamSetRuntimeStatus(@"mediaState", @"load-failed");
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    sCurrentMode = VCamModeNone;
                    sReplacementImage = nil;
                    VCamStopVideoPlaybackLocked();
                    return;
                }
                sLoadedPath = [newPath copy];
                sRequestedPath = nil;
                sLoadFailureCount = 0;
                sNextLoadRetryTime = 0.0;
                VCamSetRuntimeStatus(@"mediaRetryCount", @0);
                if (image) {
                    sReplacementImage = image;
                    sCurrentMode = VCamModeImage;
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"照片已就绪（%zux%zu）", CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)]);
                } else {
                    sVideoPlayer = player;
                    sVideoOutput = videoOutput;
                    sVideoEndObserver = endObserver;
                    sVideoPreferredTransform = preferredTransform;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sVideoPlaybackPausedByUser = [VCamCopySetting(VCamVideoPausedKey) boolValue];
                    sVideoPausedForCameraIdle = NO;
                    if (!sEnabled || sVideoPlaybackPausedByUser) {
                        [sVideoPlayer pause];
                        if (sVideoPlaybackPausedByUser) VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    } else {
                        [sVideoPlayer play];
                        VCamStartVideoFramePumpLocked();
                    }
                }
            }
        }
    });
}

void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer) {
    if (!targetBuffer) return;
    VCamEnsureState();

    UIImage *replacementImage = nil;
    UIImage *frameSequenceImage = nil;
    CVPixelBufferRef videoBuffer = NULL;
    CGAffineTransform videoTransform = CGAffineTransformIdentity;
    VCamMode mode = VCamModeNone;
    CGFloat offsetXValue = 0.0;
    CGFloat offsetYValue = 0.0;
    CGFloat zoomValue = 1.0;
    NSInteger rotationValue = 0;
    CIContext *renderContext = nil;
    CGColorSpaceRef renderColorSpace = NULL;

    @synchronized (sLock) {
        if (!sEnabled || sCurrentMode == VCamModeNone || !sRenderContext) return;
        mode = sCurrentMode;
        replacementImage = sReplacementImage;
        frameSequenceImage = sFrameImage;
        videoTransform = sVideoPreferredTransform;
        offsetXValue = sOffsetX;
        offsetYValue = sOffsetY;
        zoomValue = sZoom;
        rotationValue = sRotation;
        renderContext = sRenderContext;
        renderColorSpace = sRenderColorSpace;
        if ((mode == VCamModeVideo || mode == VCamModeReader) && sCurrentVideoBuffer) {
            videoBuffer = sCurrentVideoBuffer;
            CVPixelBufferRetain(videoBuffer);
        }
    }

    CIImage *source = nil;
    if (mode == VCamModeImage && replacementImage.CGImage) {
        source = [CIImage imageWithCGImage:replacementImage.CGImage];
    } else if (mode == VCamModeFrames && frameSequenceImage.CGImage) {
        source = [CIImage imageWithCGImage:frameSequenceImage.CGImage];
    } else if (mode == VCamModeVideo || mode == VCamModeReader) {
        if (videoBuffer) {
            source = [CIImage imageWithCVPixelBuffer:videoBuffer];
            // AVPlayerItemVideoOutput hands back 32BGRA frames whose alpha is not
            // guaranteed to be 1. Premultiplied compositing over the black backdrop
            // then renders a fully black frame, so force the source opaque here.
            // Decoder output is well-formed BGRA, so that extra filter is skipped
            // there to keep the per-frame GPU cost down.
            if (mode == VCamModeVideo) {
                source = [source imageByApplyingFilter:@"CIColorMatrix"
                                    withInputParameters:@{
                    @"inputRVector":    [CIVector vectorWithX:1 Y:0 Z:0 W:0],
                    @"inputGVector":    [CIVector vectorWithX:0 Y:1 Z:0 W:0],
                    @"inputBVector":    [CIVector vectorWithX:0 Y:0 Z:1 W:0],
                    @"inputAVector":    [CIVector vectorWithX:0 Y:0 Z:0 W:0],
                    @"inputBiasVector": [CIVector vectorWithX:0 Y:0 Z:0 W:1]
                }];
                // CIColorMatrix returns an infinite-extent image; crop back to the real
                // frame so the fit/zoom math below still works on the video extent.
                source = [source imageByCroppingToRect:CGRectMake(0, 0,
                    CVPixelBufferGetWidth(videoBuffer), CVPixelBufferGetHeight(videoBuffer))];
            }
            if (!CGAffineTransformIsIdentity(videoTransform)) {
                source = [source imageByApplyingTransform:videoTransform];
            }
            CGRect videoExtent = source.extent;
            if (videoExtent.size.width <= 0 || videoExtent.size.height <= 0) {
                CVPixelBufferRelease(videoBuffer);
                return;
            }
            source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-videoExtent.origin.x, -videoExtent.origin.y)];
        }
    }

    if (!source) {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
        return;
    }

    size_t targetWidth = CVPixelBufferGetWidth(targetBuffer);
    size_t targetHeight = CVPixelBufferGetHeight(targetBuffer);
    if (targetWidth == 0 || targetHeight == 0) {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
        return;
    }
    CGRect targetRect = CGRectMake(0, 0, targetWidth, targetHeight);

    CGRect sourceExtent = source.extent;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                                -sourceExtent.origin.y)];
    CGFloat radians = ((CGFloat)(rotationValue % 360)) * (CGFloat)M_PI / 180.0;
    if (fabs(radians) > 0.0001) source = [source imageByApplyingTransform:CGAffineTransformMakeRotation(radians)];

    CGRect rotatedExtent = source.extent;
    // Preview frames and still-capture frames do not share an orientation convention:
    // the preview buffer is shown as delivered, while the still buffer is rotated a
    // quarter turn when it is saved. So the live preview wants portrait content and
    // the still capture wants sensor-native (landscape) content. Pick the rotation
    // from the buffer we are drawing into instead of from the media itself.
    BOOL previewBuffer = ((double)targetWidth * (double)targetHeight) <= 4000000.0;
    BOOL wantLandscape = !previewBuffer;
    BOOL contentLandscape = rotatedExtent.size.width > rotatedExtent.size.height;
    if (contentLandscape != wantLandscape) {
        source = [source imageByApplyingTransform:CGAffineTransformMakeRotation((CGFloat)M_PI_2)];
        rotatedExtent = source.extent;
        source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-rotatedExtent.origin.x,
                                                                                  -rotatedExtent.origin.y)];
        rotatedExtent = source.extent;
    }

    CGFloat fitScale = MAX((CGFloat)targetWidth / MAX(rotatedExtent.size.width, 1.0),
                           (CGFloat)targetHeight / MAX(rotatedExtent.size.height, 1.0));
    CGFloat scale = fitScale * zoomValue;
    source = [source imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = source.extent;

    CGFloat translateX = ((CGFloat)targetWidth - scaledExtent.size.width) / 2.0 - scaledExtent.origin.x;
    CGFloat translateY = ((CGFloat)targetHeight - scaledExtent.size.height) / 2.0 - scaledExtent.origin.y;
    // Offsets are stored in screen coordinates (UIKit: +X right, +Y down).
    // Core Image uses a Y-up coordinate system, so invert only Y at render time.
    translateX += offsetXValue * (CGFloat)targetWidth;
    translateY -= offsetYValue * (CGFloat)targetHeight;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(translateX, translateY)];

    CIImage *background = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                          imageByCroppingToRect:targetRect];
    CIImage *finalImage = [[source imageByCompositingOverImage:background] imageByCroppingToRect:targetRect];
    [renderContext render:finalImage toCVPixelBuffer:targetBuffer bounds:targetRect colorSpace:renderColorSpace];

    if (videoBuffer) CVPixelBufferRelease(videoBuffer);

    if (!sHasLoggedFirstRender) {
        @synchronized (sLock) {
            if (!sHasLoggedFirstRender) {
                sHasLoggedFirstRender = YES;
                VCamSetRuntimeStatus(@"replacementRendered", @YES);
                VCamSetRuntimeStatus(@"replacementRenderedAt", [NSDate date]);
                VCamSetRuntimeStatus(@"renderedFrameSize", [NSString stringWithFormat:@"%zux%zu", targetWidth, targetHeight]);
            }
        }
    }
}
