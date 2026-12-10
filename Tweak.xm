#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>

#include <atomic>
#include <math.h>
#include <stdlib.h>

#define XTLog(fmt, ...) NSLog(@"[XTranslate] " fmt, ##__VA_ARGS__)

typedef NS_ENUM(NSInteger, XTState) {
    XTStateIdle = 0,
    XTStatePreparing,
    XTStateExtracting,
    XTStateTranscribing,
    XTStateTranslating
};

static NSString *const XTKeychainService = @"com.mody.xtranslate";
static NSString *const XTKeychainAccount = @"groq";
static NSString *const XTLegacyKeyDefaults = @"XTGroqKey";
static NSString *const XTFallbackKeyDefaults = @"XTGroqKeyFallback";
static NSString *const XTButtonCenterDefaults = @"XTButtonCenter";
static NSString *const XTButtonRelativeDefaults = @"XTButtonRelative";
static NSString *const XTSubtitleDelayDefaults = @"XTSubtitleDelay";
static NSString *const XTEnableSpeakersDefaults = @"XTEnableSpeakers";
static NSString *const XTCacheVersion = @"9";

static const NSTimeInterval XTChunkSeconds = 480.0;      // 8 minutes -> ~15 MB WAV
static const NSUInteger XTSampleRate = 16000;
static const NSUInteger XTTranslateBatchSize = 20;
static const NSInteger XTMaxRetries = 3;
static const NSTimeInterval XTAssetLoadTimeout = 30.0;
static const NSTimeInterval XTTranscribeTimeout = 300.0;
static const NSTimeInterval XTTranslateTimeout = 120.0;
static const NSTimeInterval XTValidateTimeout = 25.0;
static const NSTimeInterval XTExtractTimeout = 1800.0;   // hard cap
static const NSTimeInterval XTSubtitleDelay = 0.25;     // delay display to match speech

static std::atomic<bool> gCancelRequested(false);
static std::atomic<int> gGeneration(0);

// Forward declarations shared between the engine and the overlay.
static void XTStartTranslation(void);
static void XTCancelWork(void);
static void XTShowKeyAlert(void);
static void XTShowMenu(void);
static void XTPlaceButtonDefault(void);
static void XTEnsureOverlay(void);
static void XTStatus(NSString *text);
static void XTAlert(NSString *title, NSString *message, NSArray<UIAlertAction *> *actions);
static UIWindow *XTActiveWindow(void);
static NSArray<UIWindow *> *XTAllWindows(void);

#pragma mark - Small helpers

static NSError *XTError(NSString *message) {
    return [NSError errorWithDomain:@"XTranslate" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"خطأ غير معروف"}];
}

static NSTimeInterval XTSubtitleDelayValue(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:XTSubtitleDelayDefaults];
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : XTSubtitleDelay;
}

static BOOL XTEnableSpeakersValue(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:XTEnableSpeakersDefaults];
    return value ? [value boolValue] : YES;
}

static NSString *XTTrim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL XTContainsArabic(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x0600 && c <= 0x06FF) return YES;
    }
    return NO;
}

static BOOL XTContainsLatin(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) return YES;
    }
    return NO;
}

static NSUInteger XTCountArabicLetters(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return 0;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= 0x0600 && c <= 0x06FF) count++;
    }
    return count;
}

static NSUInteger XTCountLatinLetters(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return 0;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) count++;
    }
    return count;
}

static BOOL XTNeedsArabicRetry(NSString *source, NSString *dest) {
    if (![source isKindOfClass:NSString.class]) return NO;
    if (XTContainsArabic(source) || !XTContainsLatin(source)) return NO;
    if (![dest isKindOfClass:NSString.class] || !dest.length) return YES;
    if ([dest isEqualToString:source]) return YES;
    if (!XTContainsArabic(dest)) return YES;
    return XTCountLatinLetters(dest) >= 3 && XTCountArabicLetters(dest) < 2;
}

static UIColor *XTSpeakerColor(NSInteger speaker) {
    switch (speaker % 4) {
        case 0: return UIColor.whiteColor;
        case 1: return [UIColor colorWithRed:1.0 green:0.82 blue:0.25 alpha:1.0];
        case 2: return [UIColor colorWithRed:0.45 green:0.85 blue:1.0 alpha:1.0];
        default: return [UIColor colorWithRed:0.55 green:1.0 blue:0.60 alpha:1.0];
    }
}

static NSString *XTNormalizeKey(NSString *key) {
    if (!key) return nil;
    NSArray<NSString *> *parts = [key componentsSeparatedByCharactersInSet:
                                  NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [parts componentsJoinedByString:@""];
}

static void XTMain(dispatch_block_t block) {
    if (!block) return;
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static NSString *XTSHA256(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

static NSString *XTCacheDirectory(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [base stringByAppendingPathComponent:@"XTranslate"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *XTTempDirectory(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"XTranslate"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *XTMakeTempDirectory(void) {
    NSString *dir = [XTTempDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void XTRemoveDirectory(NSString *path) {
    if (path.length) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

static void XTCleanTempDirectory(void) {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *directory = XTTempDirectory();
    for (NSString *name in [manager contentsOfDirectoryAtPath:directory error:nil]) {
        [manager removeItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
    }
}

#pragma mark - Keychain

static NSMutableDictionary *XTKeychainQuery(void) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: XTKeychainService,
        (__bridge id)kSecAttrAccount: XTKeychainAccount
    } mutableCopy];
}

static NSString *XTKeychainGet(void) {
    NSString *fallback = [NSUserDefaults.standardUserDefaults stringForKey:XTFallbackKeyDefaults];
    if (fallback.length) return fallback;

    NSMutableDictionary *query = XTKeychainQuery();
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) return nil;
    NSData *data = (__bridge_transfer NSData *)result;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static BOOL XTKeychainDelete(void) {
    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)XTKeychainQuery());
    [NSUserDefaults.standardUserDefaults removeObjectForKey:XTFallbackKeyDefaults];
    return status == errSecSuccess || status == errSecItemNotFound;
}

static BOOL XTKeychainSet(NSString *value) {
    value = XTNormalizeKey(value);
    if (!value.length) return XTKeychainDelete();

    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableDictionary *query = XTKeychainQuery();
    NSDictionary *attributes = @{(__bridge id)kSecValueData: data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
                                    (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        query[(__bridge id)kSecValueData] = data;
        query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
        status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    }
    if (status == errSecSuccess) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:XTFallbackKeyDefaults];
        return YES;
    }
    XTLog(@"keychain save failed: %d; using defaults fallback", (int)status);
    [NSUserDefaults.standardUserDefaults setObject:value forKey:XTFallbackKeyDefaults];
    return YES;
}

static void XTMigrateLegacyKey(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *legacy = [defaults stringForKey:XTLegacyKeyDefaults];
    if (legacy.length) {
        if (!XTKeychainGet().length) XTKeychainSet(legacy);
        [defaults removeObjectForKey:XTLegacyKeyDefaults];
        XTLog(@"migrated legacy key to keychain");
    }
}

#pragma mark - Subtitle cache

static NSDictionary *XTCacheLoad(NSString *key) {
    if (!key.length) return nil;
    NSString *path = [XTCacheDirectory() stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return nil;
    if (![json[@"v"] isEqual:XTCacheVersion]) return nil;
    if (![json[@"subs"] isKindOfClass:NSArray.class]) return nil;
    return json;
}

static void XTCacheSave(NSString *key, NSDictionary *payload) {
    if (!key.length) return;
    NSString *path = [XTCacheDirectory() stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"json"]];
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (data) [data writeToFile:path options:NSDataWritingAtomic error:nil];
}

static void XTCacheClear(void) {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *directory = XTCacheDirectory();
    for (NSString *name in [manager contentsOfDirectoryAtPath:directory error:nil]) {
        [manager removeItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
    }
    XTLog(@"cache cleared");
}

#pragma mark - WAV chunk extraction

@interface XTChunk : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) NSTimeInterval start;
@property (nonatomic, assign) NSTimeInterval duration;
@end

@implementation XTChunk
@end

static NSData *XTWavHeader(uint32_t dataSize) {
    uint32_t riffSize = 36 + dataSize;
    uint32_t byteRate = (uint32_t)(XTSampleRate * 2);
    uint32_t sampleRate = (uint32_t)XTSampleRate;
    uint16_t blockAlign = 2;
    uint16_t bitsPerSample = 16;
    uint16_t channels = 1;
    uint16_t format = 1; // PCM
    uint32_t fmtSize = 16;

    NSMutableData *data = [NSMutableData dataWithCapacity:44];
    void (^put)(const void *, NSUInteger) = ^(const void *bytes, NSUInteger length) {
        [data appendBytes:bytes length:length];
    };

    put("RIFF", 4);
    uint32_t le32 = CFSwapInt32HostToLittle(riffSize); put(&le32, 4);
    put("WAVE", 4);
    put("fmt ", 4);
    le32 = CFSwapInt32HostToLittle(fmtSize); put(&le32, 4);
    uint16_t le16 = CFSwapInt16HostToLittle(format); put(&le16, 2);
    le16 = CFSwapInt16HostToLittle(channels); put(&le16, 2);
    le32 = CFSwapInt32HostToLittle(sampleRate); put(&le32, 4);
    le32 = CFSwapInt32HostToLittle(byteRate); put(&le32, 4);
    le16 = CFSwapInt16HostToLittle(blockAlign); put(&le16, 2);
    le16 = CFSwapInt16HostToLittle(bitsPerSample); put(&le16, 2);
    put("data", 4);
    le32 = CFSwapInt32HostToLittle(dataSize); put(&le32, 4);
    return data;
}

static NSData *XTSampleBufferData(CMSampleBufferRef sampleBuffer) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!block) return nil;
    size_t length = CMBlockBufferGetDataLength(block);
    if (!length) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    OSStatus status = CMBlockBufferCopyDataBytes(block, 0, length, data.mutableBytes);
    return status == kCMBlockBufferNoErr ? data : nil;
}

static XTChunk *XTWriteChunk(NSMutableData *pcm,
                             NSTimeInterval start,
                             NSString *directory,
                             NSUInteger index,
                             NSError **error) {
    if (!pcm.length) return nil;
    XTChunk *chunk = [XTChunk new];
    chunk.path = [directory stringByAppendingPathComponent:
                  [NSString stringWithFormat:@"chunk-%03lu.wav", (unsigned long)index]];
    chunk.start = start;
    chunk.duration = (double)pcm.length / (double)(XTSampleRate * 2);

    NSMutableData *wav = [XTWavHeader((uint32_t)pcm.length) mutableCopy];
    [wav appendData:pcm];
    NSError *writeError = nil;
    if (![wav writeToFile:chunk.path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = writeError ?: XTError(@"تعذر حفظ ملف الصوت المؤقت.");
        return nil;
    }
    return chunk;
}

// Reads the audio track of the *playing asset* and writes mono 16 kHz PCM WAV
// chunks. This works for MP4, HLS, TS and local files, and inherits the headers
// and cookies that AVFoundation already used for the player.
static NSArray<XTChunk *> *XTExtractAudioChunks(AVAsset *asset,
                                                AVAssetTrack *audioTrackOverride,
                                                NSString *directory,
                                                NSError **error,
                                                BOOL (^isCancelled)(void),
                                                void (^progress)(double)) {
    if (!asset) {
        if (error) *error = XTError(@"لا يوجد فيديو.");
        return nil;
    }
    if (asset.hasProtectedContent) {
        if (error) *error = XTError(@"هذا المحتوى محمي (DRM) ولا يمكن استخراج صوته.");
        return nil;
    }

    AVAssetTrack *audioTrack = audioTrackOverride ?: [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!audioTrack) {
        if (error) *error = XTError(@"هذا الفيديو لا يحتوي على مسار صوتي.");
        return nil;
    }
    AVAsset *readerAsset = audioTrack.asset ?: asset;
    if (readerAsset.hasProtectedContent) {
        if (error) *error = XTError(@"هذا المحتوى محمي (DRM) ولا يمكن استخراج صوته.");
        return nil;
    }

    double duration = CMTimeGetSeconds(readerAsset.duration);
    if (!isfinite(duration) || duration <= 0.01) duration = CMTimeGetSeconds(asset.duration);
    if (!isfinite(duration) || duration <= 0.01) {
        if (error) *error = XTError(@"البث المباشر أو المدة غير المعروفة غير مدعوم. استخدم فيديو مسجلاً.");
        return nil;
    }

    NSError *readerError = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:readerAsset error:&readerError];
    if (!reader) {
        if (error) *error = readerError ?: XTError(@"تعذر قراءة الفيديو.");
        return nil;
    }

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(XTSampleRate),
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:audioTrack
                                                                      outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) {
        if (error) *error = XTError(@"تعذر إعداد استخراج الصوت.");
        return nil;
    }
    [reader addOutput:output];
    if (![reader startReading]) {
        if (error) *error = reader.error ?: XTError(@"تعذر بدء قراءة الصوت.");
        return nil;
    }

    NSMutableArray<XTChunk *> *chunks = [NSMutableArray array];
    NSMutableData *pcm = [NSMutableData data];
    NSUInteger samplesInChunk = 0;
    NSTimeInterval chunkStart = 0;
    BOOL chunkStarted = NO;
    NSUInteger chunkIndex = 0;
    CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();
    NSTimeInterval lastReported = -1;

    while (reader.status == AVAssetReaderStatusReading) {
        if (isCancelled && isCancelled()) {
            [reader cancelReading];
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        if (CFAbsoluteTimeGetCurrent() - startedAt > XTExtractTimeout) {
            [reader cancelReading];
            if (error) *error = XTError(@"استغرق استخراج الصوت وقتاً طويلاً.");
            return nil;
        }

        BOOL gotSample = NO;
        @autoreleasepool {
            CMSampleBufferRef sampleBuffer = [output copyNextSampleBuffer];
            if (sampleBuffer) {
                gotSample = YES;
                NSTimeInterval timestamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer));
                if (!chunkStarted) {
                    chunkStart = timestamp;
                    chunkStarted = YES;
                }

                NSData *data = XTSampleBufferData(sampleBuffer);
                if (data.length) {
                    [pcm appendData:data];
                    samplesInChunk = pcm.length / 2; // 16-bit mono
                }

                if (progress && timestamp - lastReported >= 1.0) {
                    lastReported = timestamp;
                    double fraction = duration > 0 ? MIN(1.0, MAX(0.0, timestamp / duration)) : 0;
                    progress(fraction);
                }

                if (samplesInChunk >= XTSampleRate * (NSUInteger)XTChunkSeconds) {
                    NSError *writeError = nil;
                    XTChunk *chunk = XTWriteChunk(pcm, chunkStart, directory, chunkIndex++, &writeError);
                    if (!chunk) {
                        CFRelease(sampleBuffer);
                        [reader cancelReading];
                        if (error) *error = writeError;
                        return nil;
                    }
                    [chunks addObject:chunk];
                    pcm = [NSMutableData data];
                    samplesInChunk = 0;
                    chunkStarted = NO;
                }
                CFRelease(sampleBuffer);
            }
        }
        if (!gotSample) break;
    }

    if (reader.status == AVAssetReaderStatusFailed && !chunks.count && !pcm.length) {
        if (error) *error = reader.error ?: XTError(@"تعذر قراءة الصوت.");
        return nil;
    }

    if (pcm.length) {
        NSError *writeError = nil;
        XTChunk *chunk = XTWriteChunk(pcm, chunkStart, directory, chunkIndex, &writeError);
        if (!chunk) {
            if (error) *error = writeError;
            return nil;
        }
        [chunks addObject:chunk];
    }

    if (!chunks.count) {
        if (error) *error = XTError(@"لم يُعثر على صوت في الفيديو.");
        return nil;
    }
    if (progress) progress(1.0);
    XTLog(@"extracted %lu audio chunks", (unsigned long)chunks.count);
    return chunks;
}

#pragma mark - Groq HTTP

static NSString *XTResponseSnippet(NSData *data) {
    if (!data.length) return @"";
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return @"";
    text = XTTrim(text);
    if (text.length > 300) text = [text substringToIndex:300];
    return text;
}

static NSURLSession *XTNewSession(NSTimeInterval timeout) {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = timeout;
    config.timeoutIntervalForResource = MAX(timeout * 3.0, 300.0);
    config.HTTPShouldSetCookies = NO;
    config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
    return [NSURLSession sessionWithConfiguration:config];
}

static NSData *XTPerformRequest(NSURLRequest *request,
                                NSTimeInterval timeout,
                                BOOL (^isCancelled)(void),
                                NSHTTPURLResponse **outResponse,
                                NSError **outError) {
    __block NSData *resultData = nil;
    __block NSHTTPURLResponse *resultResponse = nil;
    __block NSError *resultError = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    NSURLSession *session = XTNewSession(timeout);
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                                           completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resultData = data;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) resultResponse = (NSHTTPURLResponse *)response;
        resultError = error;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];

    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSTimeInterval limit = timeout + 15.0;
    BOOL cancelled = NO;
    while (YES) {
        if (isCancelled && isCancelled()) {
            cancelled = YES;
            [task cancel];
            break;
        }
        long result = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
        if (result == 0) break;
        if (CFAbsoluteTimeGetCurrent() - started > limit) {
            [task cancel];
            break;
        }
    }

    if (cancelled) {
        [session invalidateAndCancel];
        if (outError) *outError = XTError(@"تم الإلغاء.");
        return nil;
    }
    if (!resultData && !resultResponse && !resultError) {
        [session invalidateAndCancel];
        if (outError) *outError = XTError(@"انتهت مهلة الاتصال بـ Groq.");
        return nil;
    }
    [session finishTasksAndInvalidate];
    if (outResponse) *outResponse = resultResponse;
    if (outError) *outError = resultError;
    return resultData;
}

static NSData *XTPerformUpload(NSURLRequest *request,
                               NSString *filePath,
                               NSTimeInterval timeout,
                               BOOL (^isCancelled)(void),
                               NSHTTPURLResponse **outResponse,
                               NSError **outError) {
    __block NSData *resultData = nil;
    __block NSHTTPURLResponse *resultResponse = nil;
    __block NSError *resultError = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    NSURLSession *session = XTNewSession(timeout);
    NSURLSessionUploadTask *task = [session uploadTaskWithRequest:request
                                                         fromFile:[NSURL fileURLWithPath:filePath]
                                                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resultData = data;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) resultResponse = (NSHTTPURLResponse *)response;
        resultError = error;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];

    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSTimeInterval limit = timeout + 15.0;
    BOOL cancelled = NO;
    while (YES) {
        if (isCancelled && isCancelled()) {
            cancelled = YES;
            [task cancel];
            break;
        }
        long result = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
        if (result == 0) break;
        if (CFAbsoluteTimeGetCurrent() - started > limit) {
            [task cancel];
            break;
        }
    }

    if (cancelled) {
        [session invalidateAndCancel];
        if (outError) *outError = XTError(@"تم الإلغاء.");
        return nil;
    }
    if (!resultData && !resultResponse && !resultError) {
        [session invalidateAndCancel];
        if (outError) *outError = XTError(@"انتهت مهلة رفع الصوت إلى Groq.");
        return nil;
    }
    [session finishTasksAndInvalidate];
    if (outResponse) *outResponse = resultResponse;
    if (outError) *outError = resultError;
    return resultData;
}

static NSData *XTRequestWithRetry(NSURLRequest *request,
                                  NSString *uploadPath,
                                  NSTimeInterval timeout,
                                  BOOL (^isCancelled)(void),
                                  NSHTTPURLResponse **outResponse,
                                  NSError **outError) {
    NSError *lastError = nil;
    NSHTTPURLResponse *lastResponse = nil;

    for (NSInteger attempt = 0; attempt <= XTMaxRetries; attempt++) {
        if (isCancelled && isCancelled()) {
            if (outError) *outError = XTError(@"تم الإلغاء.");
            return nil;
        }

        NSError *transportError = nil;
        NSHTTPURLResponse *response = nil;
        NSData *data = uploadPath
            ? XTPerformUpload(request, uploadPath, timeout, isCancelled, &response, &transportError)
            : XTPerformRequest(request, timeout, isCancelled, &response, &transportError);

        NSInteger code = response.statusCode;
        if (data && code >= 200 && code < 300) {
            if (outResponse) *outResponse = response;
            return data;
        }
        if (code == 401 || code == 403) {
            if (outResponse) *outResponse = response;
            if (outError) *outError = XTError(@"مفتاح Groq غير صالح أو منتهي. اضغط «تعيين المفتاح».");
            return nil;
        }
        if (code == 413) {
            if (outResponse) *outResponse = response;
            if (outError) *outError = XTError(@"الملف الصوتي أكبر من الحد المسموح لدى Groq.");
            return nil;
        }

        NSString *snippet = XTResponseSnippet(data);
        lastError = transportError ?: XTError([NSString stringWithFormat:@"خطأ من Groq (HTTP %ld): %@",
                                               (long)code, snippet]);
        lastResponse = response;

        BOOL retryable = (transportError != nil) || code == 408 || code == 429 || code >= 500;
        if (!retryable || attempt == XTMaxRetries) break;

        NSTimeInterval delay = pow(2.0, attempt);
        if (code == 429) {
            NSString *retryAfter = [response valueForHTTPHeaderField:@"Retry-After"];
            if ([retryAfter doubleValue] > 0) delay = MAX(delay, [retryAfter doubleValue]);
        }
        delay += (arc4random_uniform(400) / 1000.0);
        XTStatus([NSString stringWithFormat:@"حد Groq — انتظار %ds", (int)ceil(delay)]);
        XTLog(@"retrying Groq in %.1fs (HTTP %ld)", delay, (long)code);

        CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + delay;
        while (CFAbsoluteTimeGetCurrent() < until) {
            if (isCancelled && isCancelled()) {
                if (outError) *outError = XTError(@"تم الإلغاء.");
                return nil;
            }
            [NSThread sleepForTimeInterval:0.1];
        }
    }

    if (outResponse) *outResponse = lastResponse;
    if (outError) *outError = lastError ?: XTError(@"تعذر الاتصال بـ Groq.");
    return nil;
}

static NSMutableURLRequest *XTAPIRequest(NSString *path) {
    NSString *key = XTKeychainGet() ?: @"";
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[@"https://api.groq.com/openai/v1/" stringByAppendingString:path]]];
    request.HTTPMethod = @"POST";
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    return request;
}

static BOOL XTValidateKey(NSString *key, NSError **error) {
    key = XTNormalizeKey(key);
    if (!key.length) {
        if (error) *error = XTError(@"لم يتم إدخال مفتاح Groq.");
        return NO;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.groq.com/openai/v1/models"]];
    request.HTTPMethod = @"GET";
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];

    NSHTTPURLResponse *response = nil;
    NSError *transportError = nil;
    XTPerformRequest(request, XTValidateTimeout, nil, &response, &transportError);
    NSInteger code = response.statusCode;
    XTLog(@"key validation HTTP %ld", (long)code);

    if (code == 200) return YES;
    if (code == 401 || code == 403) {
        if (error) *error = XTError(@"مفتاح Groq غير صالح أو منتهي.");
    } else if (transportError) {
        if (error) *error = transportError;
    } else {
        if (error) *error = XTError([NSString stringWithFormat:@"تعذر التحقق من المفتاح (HTTP %ld).", (long)code]);
    }
    return NO;
}

#pragma mark - Transcription

static NSString *XTWhisperPrompt(NSString *context) {
    if (![context isKindOfClass:NSString.class]) return @"";
    NSString *clean = [context stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    clean = XTTrim(clean);
    if (!XTContainsLatin(clean)) return @"";
    if (clean.length > 400) clean = [clean substringToIndex:400];
    return clean;
}

static NSString *XTBuildMultipart(NSString *wavPath,
                                  NSString *boundary,
                                  NSString *model,
                                  NSString *prompt,
                                  NSError **error) {
    NSString *outPath = [XTTempDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"xt-upload-%@.bin", NSUUID.UUID.UUIDString]];

    NSMutableData *head = [NSMutableData data];
    void (^add)(NSString *) = ^(NSString *text) {
        [head appendData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    };
    add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n%@\r\n", boundary, model]);
    add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\nverbose_json\r\n", boundary]);
    add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"temperature\"\r\n\r\n0\r\n", boundary]);
    if (prompt.length) {
        add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\n%@\r\n", boundary, prompt]);
    }
    add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n", boundary]);
    NSString *tail = [NSString stringWithFormat:@"\r\n--%@--\r\n", boundary];

    @try {
        [[NSFileManager defaultManager] createFileAtPath:outPath contents:nil attributes:nil];
        NSFileHandle *out = [NSFileHandle fileHandleForWritingAtPath:outPath];
        NSFileHandle *in = [NSFileHandle fileHandleForReadingAtPath:wavPath];
        if (!out || !in) {
            @throw [NSException exceptionWithName:@"XTMultipart"
                                           reason:@"تعذر فتح ملف الصوت المؤقت."
                                         userInfo:nil];
        }
        [out writeData:head];
        while (YES) {
            @autoreleasepool {
                NSData *chunk = [in readDataOfLength:1024 * 1024];
                if (!chunk.length) break;
                [out writeData:chunk];
            }
        }
        [in closeFile];
        [out writeData:[tail dataUsingEncoding:NSUTF8StringEncoding]];
        [out closeFile];
        return outPath;
    } @catch (NSException *exception) {
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        if (error) *error = XTError(exception.reason ?: @"تعذر تجهيز ملف الإرسال.");
        return nil;
    }
}

static NSArray<NSDictionary *> *XTTranscribeChunk(NSString *wavPath,
                                                   NSTimeInterval fallbackDuration,
                                                   NSString *prompt,
                                                   BOOL (^isCancelled)(void),
                                                   NSError **error) {
    NSArray<NSString *> *models = @[@"whisper-large-v3", @"whisper-large-v3-turbo"];
    NSError *lastError = nil;

    for (NSString *model in models) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        NSString *boundary = [NSString stringWithFormat:@"----XTranslate%@", NSUUID.UUID.UUIDString];
        NSError *buildError = nil;
        NSString *bodyPath = XTBuildMultipart(wavPath, boundary, model, XTWhisperPrompt(prompt), &buildError);
        if (!bodyPath) {
            if (error) *error = buildError;
            return nil;
        }

        NSMutableURLRequest *request = XTAPIRequest(@"audio/transcriptions");
        [request setValue:[@"multipart/form-data; boundary=" stringByAppendingString:boundary]
       forHTTPHeaderField:@"Content-Type"];
        NSHTTPURLResponse *response = nil;
        NSError *requestError = nil;
        NSData *data = XTRequestWithRetry(request, bodyPath, XTTranscribeTimeout,
                                          isCancelled, &response, &requestError);
        [[NSFileManager defaultManager] removeItemAtPath:bodyPath error:nil];

        if (!data) {
            lastError = requestError;
            NSInteger code = response.statusCode;
            BOOL modelProblem = (code == 404) ||
                (code == 400 && [requestError.localizedDescription containsString:@"model"]);
            BOOL transientProblem = (code == 429 || code >= 500);
            if (modelProblem || transientProblem) {
                XTLog(@"transcription model %@ unavailable, trying fallback", model);
                continue;
            }
            if (error) *error = requestError;
            return nil;
        }

        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) {
            if (error) *error = XTError(@"رد غير مفهوم من خدمة الاستماع.");
            return nil;
        }

        NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
        NSArray *rawSegments = json[@"segments"];
        if ([rawSegments isKindOfClass:NSArray.class]) {
            for (id item in rawSegments) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString *text = item[@"text"];
                NSNumber *start = item[@"start"];
                NSNumber *end = item[@"end"];
                NSNumber *noSpeech = item[@"no_speech_prob"];
                if (![text isKindOfClass:NSString.class] ||
                    ![start isKindOfClass:NSNumber.class] ||
                    ![end isKindOfClass:NSNumber.class]) continue;
                if ([noSpeech isKindOfClass:NSNumber.class] && noSpeech.doubleValue > 0.8) continue;
                text = XTTrim(text);
                if (!text.length) continue;
                [segments addObject:@{@"start": start, @"end": end, @"text": text}];
            }
        }
        if (!segments.count) {
            NSString *text = json[@"text"];
            if ([text isKindOfClass:NSString.class] && XTTrim(text).length) {
                [segments addObject:@{
                    @"start": @0,
                    @"end": @(MAX(0.1, fallbackDuration)),
                    @"text": XTTrim(text)
                }];
            }
        }
        return segments;
    }

    if (error) *error = lastError ?: XTError(@"تعذر تحويل الصوت إلى نص.");
    return nil;
}

#pragma mark - Translation

static NSString *XTTranslationSystemPrompt(BOOL useSchema) {
    NSString *base =
        @"You are a professional Arabic subtitle translator and editor. "
        @"Translate every \"t\" value into casual, everyday spoken Arabic: a neutral, widely understood Arabic colloquial (عامية بيضاء), NOT Modern Standard Arabic (فصحى). "
        @"اكتب الترجمة بالعامية العربية وليس بالفصحى، وترجم الكلام حرفيًا دون تلخيص أو إضافة، وبأسلوب كلام الناس الطبيعي وليس أسلوب الأخبار أو الكتب. "
        @"Write the way real Arabic speakers talk to a friend: simple, direct, and informal. Avoid classical/formal vocabulary, case endings, and constructions such as \"ينبغي\", \"حيث\", \"لذا\", \"إذ\", \"إنّ\", \"قد\", \"سوف\", and \"ليس\"; use common spoken equivalents instead. "
        @"Do not force a heavy Egyptian, Levantine, Gulf, or Maghrebi accent; choose words and particles that most Arabic speakers understand, and follow the dialect implied by the speaker when it is clear. "
        @"Be literal and faithful to the source: keep the same meaning, details, names, numbers, and tone. Do not summarize, soften, explain, embellish, or add anything. Prefer a direct word-for-word rendering when it still sounds natural; only change word order or grammar enough to make the spoken Arabic natural. "
        @"The transcript may contain speech-recognition errors. If a literal translation is nonsensical or conflicts with \"video_context\", infer the intended meaning from the context and translate that meaning; otherwise stay literal and do not invent details. "
        @"Pay special attention to similar-sounding words that change the meaning (for example, \"breed\" vs \"breathe\") and use the context to choose the intended one. "
        @"Keep each translation concise (at most two short lines), clear, and easy to read; do not add filler or explanations. "
        @"Use consistent terminology. Keep names, numbers, and formatting. "
        @"The \"context\" field is only for understanding; do not translate it. "
        @"The \"video_context\" field is the post caption or visible on-screen text; use it only to resolve ambiguous or misheard lines, and do not translate it. "
        @"The \"speakers\" array is parallel to \"items\" and gives each item's speaker id; \"genders\" is parallel and gives that item's estimated voice gender. Use them only for pronouns, verb agreement, and tone, and never translate or mention them. "
        @"If a source line is already Arabic, keep its meaning and original dialect/register and only fix punctuation; do not paraphrase it. "
        @"Do not merge, split, reorder, omit, or add items. Keep each \"i\" exactly as given. "
        @"Silently self-edit each line so it sounds like natural spoken Arabic, not a formal news broadcast. "
        @"Return only valid JSON.";
    if (useSchema) return [base stringByAppendingString:@" The response must match the provided JSON schema."];
    return [base stringByAppendingString:@" Return JSON exactly like {\"items\":[{\"i\":0,\"t\":\"...\"}]}. The context is only for understanding; do not translate it."];
}

static NSString *XTStripFences(NSString *text) {
    text = XTTrim(text);
    if ([text hasPrefix:@"```"]) {
        NSRange newline = [text rangeOfString:@"\n"];
        if (newline.location != NSNotFound) text = [text substringFromIndex:NSMaxRange(newline)];
        if ([text hasSuffix:@"```"]) text = [text substringToIndex:text.length - 3];
        text = XTTrim(text);
    }
    return text;
}

static NSString *XTExtractJSONObject(NSString *text) {
    NSRange first = [text rangeOfString:@"{"];
    NSRange last = [text rangeOfString:@"}" options:NSBackwardsSearch];
    if (first.location != NSNotFound && last.location != NSNotFound && last.location > first.location) {
        return [text substringWithRange:NSMakeRange(first.location, last.location - first.location + 1)];
    }
    return text;
}

static NSArray<NSString *> *XTTranslateBatchFormat(NSArray<NSString *> *texts,
                                                    NSArray<NSNumber *> *speakerIDs,
                                                    NSArray<NSString *> *genders,
                                                    NSString *context,
                                                    NSString *videoContext,
                                                    NSString *systemPrompt,
                                                    BOOL useSchema,
                                                    BOOL (^isCancelled)(void),
                                                    NSHTTPURLResponse **outResponse,
                                                    NSError **error) {
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:texts.count];
    for (NSUInteger i = 0; i < texts.count; i++) {
        [items addObject:@{@"i": @(i), @"t": texts[i] ?: @""}];
    }
    NSDictionary *userObject = @{
        @"context": context ?: @"",
        @"video_context": videoContext ?: @"",
        @"speakers": speakerIDs ?: @[],
        @"genders": genders ?: @[],
        @"items": items
    };
    NSData *userData = [NSJSONSerialization dataWithJSONObject:userObject options:0 error:nil];
    NSString *userJSON = [[NSString alloc] initWithData:userData encoding:NSUTF8StringEncoding] ?: @"{\"items\":[]}";

    id responseFormat;
    if (useSchema) {
        responseFormat = @{
            @"type": @"json_schema",
            @"json_schema": @{
                @"name": @"xt_translation",
                @"strict": @YES,
                @"schema": @{
                    @"type": @"object",
                    @"properties": @{
                        @"items": @{
                            @"type": @"array",
                            @"items": @{
                                @"type": @"object",
                                @"properties": @{
                                    @"i": @{@"type": @"integer"},
                                    @"t": @{@"type": @"string"}
                                },
                                @"required": @[@"i", @"t"],
                                @"additionalProperties": @NO
                            }
                        }
                    },
                    @"required": @[@"items"],
                    @"additionalProperties": @NO
                }
            }
        };
    } else {
        responseFormat = @{@"type": @"json_object"};
    }

    NSDictionary *payload = @{
        @"model": @"openai/gpt-oss-120b",
        @"temperature": @0.1,
        @"max_completion_tokens": @8192,
        @"response_format": responseFormat,
        @"messages": @[
            @{@"role": @"system", @"content": systemPrompt ?: XTTranslationSystemPrompt(useSchema)},
            @{@"role": @"user", @"content": userJSON}
        ]
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSMutableURLRequest *request = XTAPIRequest(@"chat/completions");
    request.HTTPBody = body;

    NSHTTPURLResponse *response = nil;
    NSError *requestError = nil;
    NSData *data = XTRequestWithRetry(request, nil, XTTranslateTimeout,
                                      isCancelled, &response, &requestError);
    if (outResponse) *outResponse = response;
    if (!data) {
        if (error) *error = requestError;
        return nil;
    }

    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) {
        if (error) *error = XTError(@"رد غير مفهوم من خدمة الترجمة.");
        return nil;
    }
    NSArray *choices = json[@"choices"];
    if (![choices isKindOfClass:NSArray.class] || !choices.count) {
        if (error) *error = XTError(@"رد فارغ من خدمة الترجمة.");
        return nil;
    }
    id firstChoice = choices.firstObject;
    id message = [firstChoice isKindOfClass:NSDictionary.class] ? ((NSDictionary *)firstChoice)[@"message"] : nil;
    NSString *content = [message isKindOfClass:NSDictionary.class] ? ((NSDictionary *)message)[@"content"] : nil;
    if (![content isKindOfClass:NSString.class] || !content.length) {
        if (error) *error = XTError(@"خدمة الترجمة أعادت نصاً فارغاً.");
        return nil;
    }

    content = XTStripFences(content);
    id parsed = [NSJSONSerialization JSONObjectWithData:[content dataUsingEncoding:NSUTF8StringEncoding]
                                                options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        NSString *candidate = XTExtractJSONObject(content);
        if (![candidate isEqualToString:content]) {
            parsed = [NSJSONSerialization JSONObjectWithData:[candidate dataUsingEncoding:NSUTF8StringEncoding]
                                                     options:0 error:nil];
        }
    }
    if (![parsed isKindOfClass:NSDictionary.class]) {
        if (error) *error = XTError(@"رد الترجمة ليس JSON صالحاً.");
        return nil;
    }

    NSArray *resultItems = ((NSDictionary *)parsed)[@"items"];
    if ([resultItems isKindOfClass:NSArray.class]) {
        NSMutableDictionary<NSNumber *, NSString *> *map = [NSMutableDictionary dictionary];
        for (id item in resultItems) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            id index = ((NSDictionary *)item)[@"i"];
            NSString *text = ((NSDictionary *)item)[@"t"];
            if (![text isKindOfClass:NSString.class] || !text.length) continue;
            NSInteger value = -1;
            if ([index isKindOfClass:NSNumber.class]) value = [index integerValue];
            else if ([index isKindOfClass:NSString.class]) value = [(NSString *)index integerValue];
            if (value >= 0 && value < (NSInteger)texts.count) map[@(value)] = text;
        }
        if (map.count != texts.count) {
            XTLog(@"translation response incomplete (%lu/%lu); retrying missing lines",
                  (unsigned long)map.count, (unsigned long)texts.count);
        }
        NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:texts.count];
        for (NSUInteger i = 0; i < texts.count; i++) {
            NSString *text = map[@(i)];
            [out addObject:text.length ? text : (texts[i] ?: @"")];
        }
        return out;
    }

    // Backward-compatible shape: {"t": ["...", "..."]}
    NSArray *legacy = ((NSDictionary *)parsed)[@"t"];
    if ([legacy isKindOfClass:NSArray.class]) {
        if (legacy.count < texts.count) {
            XTLog(@"legacy translation response incomplete (%lu/%lu); retrying missing lines",
                  (unsigned long)legacy.count, (unsigned long)texts.count);
        }
        NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:texts.count];
        for (NSUInteger i = 0; i < texts.count; i++) {
            id text = i < legacy.count ? legacy[i] : nil;
            [out addObject:[text isKindOfClass:NSString.class] && [(NSString *)text length]
                ? text : (texts[i] ?: @"")];
        }
        return out;
    }

    if (error) *error = XTError(@"رد الترجمة لا يطابق الصيغة المطلوبة.");
    return nil;
}

static NSArray<NSString *> *XTTranslateBatch(NSArray<NSString *> *texts,
                                              NSArray<NSNumber *> *speakerIDs,
                                              NSArray<NSString *> *genders,
                                              NSString *context,
                                              NSString *videoContext,
                                              BOOL (^isCancelled)(void),
                                              NSError **error) {
    NSHTTPURLResponse *response = nil;
    NSError *firstError = nil;
    NSArray *result = XTTranslateBatchFormat(texts, speakerIDs, genders, context, videoContext, nil, YES,
                                             isCancelled, &response, &firstError);
    if (result) return result;

    BOOL parseProblem = (response.statusCode == 200 && firstError != nil);
    if (response.statusCode == 400 || response.statusCode == 422 || parseProblem) {
        XTLog(@"json_schema rejected, retrying with json_object: %@", firstError.localizedDescription);
        NSError *secondError = nil;
        result = XTTranslateBatchFormat(texts, speakerIDs, genders, context, videoContext, nil, NO,
                                        isCancelled, &response, &secondError);
        if (result) return result;
        if (error) *error = secondError ?: firstError;
        return nil;
    }

    if (error) *error = firstError;
    return nil;
}

static NSArray<NSString *> *XTTranslateTexts(NSArray<NSString *> *texts,
                                              NSArray<NSNumber *> *speakerIDs,
                                              NSArray<NSString *> *genders,
                                              NSString *videoContext,
                                              BOOL (^isCancelled)(void),
                                              void (^progress)(NSInteger, NSInteger),
                                              NSInteger *failures,
                                              NSError **error) {
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:texts.count];
    NSInteger failed = 0;
    NSInteger totalBatches = (NSInteger)((texts.count + XTTranslateBatchSize - 1) / XTTranslateBatchSize);
    NSInteger batchIndex = 0;

    for (NSUInteger offset = 0; offset < texts.count; offset += XTTranslateBatchSize) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            if (failures) *failures = failed;
            return nil;
        }
        NSRange range = NSMakeRange(offset, MIN(XTTranslateBatchSize, texts.count - offset));
        NSArray *batch = [texts subarrayWithRange:range];
        NSUInteger contextStart = offset > 4 ? offset - 4 : 0;
        NSUInteger contextEnd = MIN(texts.count, offset + range.length + 4);
        NSString *context = [[texts subarrayWithRange:NSMakeRange(contextStart, contextEnd - contextStart)]
                             componentsJoinedByString:@"\n"];
        NSArray<NSNumber *> *batchSpeakers = (speakerIDs.count >= NSMaxRange(range))
            ? [speakerIDs subarrayWithRange:range]
            : nil;
        NSArray<NSString *> *batchGenders = (genders.count >= NSMaxRange(range))
            ? [genders subarrayWithRange:range]
            : nil;
        NSError *batchError = nil;
        NSArray *translated = XTTranslateBatch(batch, batchSpeakers, batchGenders,
                                               context, videoContext, isCancelled, &batchError);

        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            if (failures) *failures = failed;
            return nil;
        }

        if (translated.count == batch.count) {
            NSMutableArray<NSString *> *checked = [NSMutableArray arrayWithCapacity:batch.count];
            for (NSUInteger j = 0; j < batch.count; j++) {
                NSString *source = batch[j];
                NSString *dest = translated[j];
                if (XTNeedsArabicRetry(source, dest) && !(isCancelled && isCancelled())) {
                    NSArray *oneSpeakers = batchSpeakers ? @[batchSpeakers[j]] : nil;
                    NSArray *oneGenders = batchGenders ? @[batchGenders[j]] : nil;
                    NSError *oneError = nil;
                    NSArray *one = XTTranslateBatch(@[source], oneSpeakers, oneGenders,
                                                    context, videoContext, isCancelled, &oneError);
                    if (one.count == 1) {
                        NSString *fixed = one.firstObject;
                        if ([fixed isKindOfClass:NSString.class] && fixed.length) {
                            dest = fixed;
                        }
                    }
                }
                if (XTNeedsArabicRetry(source, dest)) {
                    failed++;
                    XTLog(@"untranslated line after retry: %@", source);
                }
                [checked addObject:dest ?: source];
            }
            [out addObjectsFromArray:checked];
        } else {
            NSString *reason = batchError.localizedDescription ?: @"";
            if ([reason containsString:@"مفتاح Groq"]) {
                if (error) *error = batchError;
                if (failures) *failures = failed;
                return nil;
            }
            BOOL transient = [reason containsString:@"HTTP 429"] ||
                             [reason containsString:@"HTTP 5"] ||
                             [reason containsString:@"تم الإلغاء"];
            if (transient) {
                [out addObjectsFromArray:batch];
                failed += (NSInteger)batch.count;
                XTLog(@"translation batch failed (transient): %@", reason);
            } else {
                XTLog(@"translation batch failed, recovering line by line: %@", reason);
                NSMutableArray<NSString *> *recovered = [NSMutableArray arrayWithCapacity:batch.count];
                for (NSUInteger j = 0; j < batch.count; j++) {
                    if (isCancelled && isCancelled()) {
                        if (error) *error = XTError(@"تم الإلغاء.");
                        if (failures) *failures = failed;
                        return nil;
                    }
                    NSString *source = batch[j];
                    NSArray *oneSpeakers = batchSpeakers ? @[batchSpeakers[j]] : nil;
                    NSArray *oneGenders = batchGenders ? @[batchGenders[j]] : nil;
                    NSError *oneError = nil;
                    NSArray *one = XTTranslateBatch(@[source], oneSpeakers, oneGenders,
                                                    context, videoContext, isCancelled, &oneError);
                    NSString *oneReason = oneError.localizedDescription ?: @"";
                    if ([oneReason containsString:@"مفتاح Groq"]) {
                        if (error) *error = oneError;
                        if (failures) *failures = failed;
                        return nil;
                    }
                    if ([oneReason containsString:@"HTTP 429"] || [oneReason containsString:@"HTTP 5"]) {
                        for (NSUInteger k = j; k < batch.count; k++) {
                            [recovered addObject:batch[k]];
                            failed++;
                        }
                        XTLog(@"line recovery stopped (transient): %@", oneReason);
                        break;
                    }
                    NSString *dest = source;
                    if (one.count == 1 && [one.firstObject isKindOfClass:NSString.class] &&
                        [one.firstObject length]) {
                        dest = one.firstObject;
                    }
                    if (XTNeedsArabicRetry(source, dest)) {
                        failed++;
                        XTLog(@"untranslated line after batch fallback: %@", source);
                    }
                    [recovered addObject:dest ?: source];
                }
                [out addObjectsFromArray:recovered];
            }
        }

        batchIndex++;
        if (progress) progress(batchIndex, totalBatches);
    }

    if (failures) *failures = failed;
    return out;
}

static NSString *XTRefineSystemPrompt(BOOL useSchema) {
    NSString *base =
        @"You are a senior Arabic subtitle editor. The \"t\" values are Arabic subtitle lines. "
        @"Improve each line so it sounds like casual, everyday spoken Arabic (neutral colloquial, عامية بيضاء), not Modern Standard Arabic (فصحى). "
        @"Keep the meaning literal and unchanged: do not add, omit, soften, explain, embellish, merge, split, reorder, or change facts. "
        @"Use common spoken vocabulary and natural word order; avoid classical/formal words and case endings. "
        @"Use the \"context\" field (the original transcript) to preserve meaning, names, and tone. "
        @"Keep each \"i\" exactly as given. If a line is already good, keep it unchanged. Return only valid JSON.";
    if (useSchema) return [base stringByAppendingString:@" The response must match the provided JSON schema."];
    return [base stringByAppendingString:@" Return JSON exactly like {\"items\":[{\"i\":0,\"t\":\"...\"}]}. The context is only for understanding; do not translate it."];
}

static NSArray<NSString *> *XTRefineBatch(NSArray<NSString *> *texts,
                                          NSString *context,
                                          BOOL (^isCancelled)(void),
                                          NSError **error) {
    NSHTTPURLResponse *response = nil;
    NSError *firstError = nil;
    NSArray *result = XTTranslateBatchFormat(texts, nil, nil, context, nil, XTRefineSystemPrompt(YES), YES,
                                             isCancelled, &response, &firstError);
    if (result) return result;

    BOOL parseProblem = (response.statusCode == 200 && firstError != nil);
    if (response.statusCode == 400 || response.statusCode == 422 || parseProblem) {
        XTLog(@"refine schema rejected, retrying with json_object: %@", firstError.localizedDescription);
        NSError *secondError = nil;
        result = XTTranslateBatchFormat(texts, nil, nil, context, nil, XTRefineSystemPrompt(NO), NO,
                                        isCancelled, &response, &secondError);
        if (result) return result;
        if (error) *error = secondError ?: firstError;
        return nil;
    }

    if (error) *error = firstError;
    return nil;
}

static NSArray<NSString *> *__attribute__((unused)) XTRefineTexts(NSArray<NSString *> *source,
                                          NSArray<NSString *> *translated,
                                          BOOL (^isCancelled)(void),
                                          void (^progress)(NSInteger, NSInteger),
                                          NSError **error) {
    if (source.count != translated.count) return translated;
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:translated.count];
    NSInteger totalBatches = (NSInteger)((translated.count + XTTranslateBatchSize - 1) / XTTranslateBatchSize);
    NSInteger batchIndex = 0;

    for (NSUInteger offset = 0; offset < translated.count; offset += XTTranslateBatchSize) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        NSRange range = NSMakeRange(offset, MIN(XTTranslateBatchSize, translated.count - offset));
        NSArray *batch = [translated subarrayWithRange:range];
        NSUInteger contextStart = offset > 2 ? offset - 2 : 0;
        NSUInteger contextEnd = MIN(source.count, offset + range.length + 2);
        NSString *context = [[source subarrayWithRange:NSMakeRange(contextStart, contextEnd - contextStart)]
                             componentsJoinedByString:@"\n"];
        NSError *batchError = nil;
        NSArray *refined = XTRefineBatch(batch, context, isCancelled, &batchError);
        if (refined.count == batch.count) {
            NSMutableArray<NSString *> *safe = [NSMutableArray arrayWithCapacity:batch.count];
            for (NSUInteger i = 0; i < batch.count; i++) {
                NSString *original = batch[i];
                NSString *candidate = refined[i];
                if ([original isKindOfClass:NSString.class] && XTContainsArabic(original) &&
                    (![candidate isKindOfClass:NSString.class] || !XTContainsArabic(candidate))) {
                    [safe addObject:original];
                } else {
                    [safe addObject:candidate ?: original];
                }
            }
            [out addObjectsFromArray:safe];
        } else {
            [out addObjectsFromArray:batch];
            XTLog(@"refine batch failed: %@", batchError.localizedDescription ?: @"unknown");
        }

        batchIndex++;
        if (progress) progress(batchIndex, totalBatches);
    }

    return out;
}

static BOOL __attribute__((unused)) XTAssignSpeakers(NSMutableArray<NSDictionary *> *segments,
                             BOOL (^isCancelled)(void),
                             NSError **error) {
    if (!segments.count) return YES;

    NSMutableArray *items = [NSMutableArray arrayWithCapacity:segments.count];
    for (NSUInteger i = 0; i < segments.count; i++) {
        NSDictionary *segment = segments[i];
        double start = [segment[@"s"] doubleValue];
        double previousEnd = i > 0 ? [segments[i - 1][@"e"] doubleValue] : start;
        double gap = MAX(0.0, start - previousEnd);
        [items addObject:@{
            @"i": @(i),
            @"t": segment[@"t"] ?: @"",
            @"g": @(gap)
        }];
    }
    NSData *userData = [NSJSONSerialization dataWithJSONObject:@{@"items": items} options:0 error:nil];
    NSString *userJSON = [[NSString alloc] initWithData:userData encoding:NSUTF8StringEncoding] ?: @"{\"items\":[]}";

    NSString *system =
        @"You analyze a transcript of a video conversation. Assign each line to a speaker. "
        @"Use 0 for the first/main speaker, 1 for the second, 2 for a third. "
        @"If it is a monologue or you cannot tell, use 0 for every line. "
        @"If it is clearly a conversation, use at least two speaker labels; do not put every line under 0. "
        @"Use turn-taking, questions and answers, names, content, and the \"g\" value "
        @"(silence before the line in seconds; a new speaker often starts after a pause). "
        @"Do not translate or rewrite. Return only JSON: {\"speakers\":[0,1,...]} with exactly N integers.";

    NSDictionary *payload = @{
        @"model": @"openai/gpt-oss-120b",
        @"temperature": @0,
        @"max_completion_tokens": @4096,
        @"response_format": @{@"type": @"json_object"},
        @"messages": @[
            @{@"role": @"system", @"content": system},
            @{@"role": @"user", @"content": userJSON}
        ]
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSMutableURLRequest *request = XTAPIRequest(@"chat/completions");
    request.HTTPBody = body;

    BOOL success = NO;
    do {
        NSHTTPURLResponse *response = nil;
        NSError *requestError = nil;
        NSData *data = XTRequestWithRetry(request, nil, XTTranslateTimeout,
                                          isCancelled, &response, &requestError);
        if (!data) {
            if (error) *error = requestError;
            break;
        }
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *choices = [json isKindOfClass:NSDictionary.class] ? ((NSDictionary *)json)[@"choices"] : nil;
        id firstChoice = [choices isKindOfClass:NSArray.class] && choices.count ? choices.firstObject : nil;
        id message = [firstChoice isKindOfClass:NSDictionary.class] ? ((NSDictionary *)firstChoice)[@"message"] : nil;
        NSString *content = [message isKindOfClass:NSDictionary.class] ? ((NSDictionary *)message)[@"content"] : nil;
        if (![content isKindOfClass:NSString.class] || !content.length) {
            if (error) *error = XTError(@"رد فارغ من تحديد المتحدثين.");
            break;
        }
        content = XTStripFences(content);
        id parsed = [NSJSONSerialization JSONObjectWithData:[content dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0 error:nil];
        if (![parsed isKindOfClass:NSDictionary.class] && ![parsed isKindOfClass:NSArray.class]) {
            NSString *candidate = XTExtractJSONObject(content);
            if (![candidate isEqualToString:content]) {
                parsed = [NSJSONSerialization JSONObjectWithData:[candidate dataUsingEncoding:NSUTF8StringEncoding]
                                                         options:0 error:nil];
            }
        }
        NSArray *speakers = nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            speakers = ((NSDictionary *)parsed)[@"speakers"];
            if (![speakers isKindOfClass:NSArray.class]) speakers = ((NSDictionary *)parsed)[@"labels"];
        } else if ([parsed isKindOfClass:NSArray.class]) {
            speakers = parsed;
        }
        if (![speakers isKindOfClass:NSArray.class] || speakers.count != segments.count) {
            if (error) *error = XTError(@"رد تحديد المتحدثين لا يطابق عدد الأسطر.");
            break;
        }

        for (NSUInteger i = 0; i < segments.count; i++) {
            id value = speakers[i];
            NSInteger speaker = 0;
            if ([value isKindOfClass:NSNumber.class]) speaker = [value integerValue];
            else if ([value isKindOfClass:NSString.class]) speaker = [(NSString *)value integerValue];
            if (speaker < 0) speaker = 0;
            if (speaker > 3) speaker = 3;
            NSMutableDictionary *updated = [segments[i] mutableCopy];
            updated[@"sp"] = @(speaker);
            segments[i] = updated;
        }
        success = YES;
    } while (0);

    if (!success) {
        for (NSUInteger i = 0; i < segments.count; i++) {
            if (segments[i][@"sp"]) continue;
            NSMutableDictionary *updated = [segments[i] mutableCopy];
            updated[@"sp"] = @0;
            segments[i] = updated;
        }
    }
    return success;
}

static void __attribute__((unused)) XTAssignSpeakersLocal(NSMutableArray<NSDictionary *> *segments) {
    if (!segments.count) return;

    NSUInteger questions = 0;
    for (NSDictionary *segment in segments) {
        NSString *text = segment[@"t"] ?: @"";
        if ([text containsString:@"?"] || [text containsString:@"؟"]) questions++;
    }
    BOOL dialogue = (questions >= 2 && segments.count >= 4);
    NSInteger speaker = 0;

    for (NSUInteger i = 0; i < segments.count; i++) {
        if (dialogue && i > 0) {
            double gap = [segments[i][@"s"] doubleValue] - [segments[i - 1][@"e"] doubleValue];
            NSString *previous = segments[i - 1][@"t"] ?: @"";
            BOOL previousQuestion = [previous hasSuffix:@"?"] || [previous hasSuffix:@"؟"];
            if (gap >= 0.45 || (previousQuestion && gap >= 0.15)) {
                speaker = 1 - speaker;
            }
        }
        NSMutableDictionary *updated = [segments[i] mutableCopy];
        updated[@"sp"] = @(dialogue ? speaker : 0);
        segments[i] = updated;
    }
}


static double XTMedian(NSArray<NSNumber *> *values) {
    if (!values.count) return 0;
    NSArray<NSNumber *> *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    NSUInteger middle = sorted.count / 2;
    if (sorted.count % 2) return [sorted[middle] doubleValue];
    return ([sorted[middle - 1] doubleValue] + [sorted[middle] doubleValue]) / 2.0;
}

// Estimates a stable voice fingerprint (median pitch + zero-crossing rate) from
// a segment of 16 kHz mono PCM. Silence and unvoiced frames are ignored.
static NSDictionary *XTVoiceFeature(NSData *pcm, double start, double end) {
    if (pcm.length < 3200) return nil;
    const int16_t *samples = (const int16_t *)pcm.bytes;
    NSUInteger total = pcm.length / sizeof(int16_t);
    double analysisEnd = MIN(end, start + 2.5);
    NSUInteger first = (NSUInteger)MAX(0.0, start * XTSampleRate);
    NSUInteger last = (NSUInteger)MIN((double)total, analysisEnd * XTSampleRate);
    const NSUInteger frame = 480;   // 30 ms
    const NSUInteger hop = 480;     // 30 ms
    const NSUInteger minLag = XTSampleRate / 350;
    const NSUInteger maxLag = XTSampleRate / 70;
    if (last <= first + frame + maxLag) return nil;

    NSMutableArray<NSNumber *> *pitches = [NSMutableArray array];
    NSMutableArray<NSNumber *> *crossings = [NSMutableArray array];

    for (NSUInteger offset = first; offset + frame + maxLag <= last; offset += hop) {
        double mean = 0;
        for (NSUInteger i = 0; i < frame; i++) mean += samples[offset + i];
        mean /= (double)frame;

        double energy = 0;
        for (NSUInteger i = 0; i < frame; i++) {
            double value = (double)samples[offset + i] - mean;
            energy += value * value;
        }
        double rms = sqrt(energy / (double)frame) / 32768.0;
        if (rms < 0.006) continue;

        NSUInteger zeroCrossings = 0;
        for (NSUInteger i = 1; i < frame; i++) {
            if ((samples[offset + i - 1] < 0) != (samples[offset + i] < 0)) zeroCrossings++;
        }
        double zcr = (double)zeroCrossings / (double)(frame - 1);

        double difference[256] = {0};
        for (NSUInteger tau = 1; tau <= maxLag; tau++) {
            double sum = 0;
            for (NSUInteger i = 0; i < frame; i++) {
                double diff = (double)samples[offset + i] - (double)samples[offset + i + tau];
                sum += diff * diff;
            }
            difference[tau] = sum;
        }
        double cmndf[256] = {0};
        double running = 0;
        for (NSUInteger tau = 1; tau <= maxLag; tau++) {
            running += difference[tau];
            cmndf[tau] = running > 0 ? difference[tau] * (double)tau / running : 1;
        }
        NSUInteger bestLag = 0;
        for (NSUInteger tau = minLag; tau <= maxLag; tau++) {
            if (cmndf[tau] < 0.15) {
                bestLag = tau;
                break;
            }
        }
        if (bestLag) {
            while (bestLag + 1 <= maxLag && cmndf[bestLag + 1] < cmndf[bestLag]) bestLag++;
        } else {
            double bestValue = 1;
            for (NSUInteger tau = minLag; tau <= maxLag; tau++) {
                if (cmndf[tau] < bestValue) {
                    bestValue = cmndf[tau];
                    bestLag = tau;
                }
            }
            if (bestValue > 0.30) bestLag = 0;
        }
        if (bestLag) {
            double pitch = (double)XTSampleRate / (double)bestLag;
            if (pitch >= 70 && pitch <= 350) {
                [pitches addObject:@(pitch)];
                [crossings addObject:@(zcr)];
            }
        }
    }

    if (pitches.count < 2) return nil;
    return @{
        @"f0": @(XTMedian(pitches)),
        @"zcr": @(XTMedian(crossings)),
        @"conf": @(pitches.count)
    };
}

// Clusters voice fingerprints globally, so speaker colors never flip on pauses.
static void XTAssignSpeakersFromVoice(NSMutableArray<NSDictionary *> *segments) {
    NSUInteger count = segments.count;
    if (!count) return;

    NSMutableArray<NSNumber *> *validIndices = [NSMutableArray array];
    NSMutableArray<NSArray<NSNumber *> *> *points = [NSMutableArray array];
    double meanF0 = 0;
    double meanZCR = 0;
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *voice = segments[i][@"voice"];
        NSNumber *f0 = [voice isKindOfClass:NSDictionary.class] ? voice[@"f0"] : nil;
        NSNumber *zcr = [voice isKindOfClass:NSDictionary.class] ? voice[@"zcr"] : nil;
        if (![f0 isKindOfClass:NSNumber.class] || ![zcr isKindOfClass:NSNumber.class]) continue;
        if (f0.doubleValue < 70 || f0.doubleValue > 350) continue;
        [validIndices addObject:@(i)];
        [points addObject:@[@(log(MAX(70.0, f0.doubleValue))), zcr]];
        meanF0 += log(MAX(70.0, f0.doubleValue));
        meanZCR += zcr.doubleValue;
    }
    NSUInteger validCount = points.count;
    if (validCount < 4) {
        for (NSUInteger i = 0; i < count; i++) {
            NSMutableDictionary *updated = [segments[i] mutableCopy];
            updated[@"sp"] = @0;
            segments[i] = updated;
        }
        return;
    }

    meanF0 /= (double)validCount;
    meanZCR /= (double)validCount;
    double varianceF0 = 0;
    double varianceZCR = 0;
    for (NSArray<NSNumber *> *point in points) {
        double df = point[0].doubleValue - meanF0;
        double dz = point[1].doubleValue - meanZCR;
        varianceF0 += df * df;
        varianceZCR += dz * dz;
    }
    double sdF0 = sqrt(varianceF0 / (double)validCount);
    double sdZCR = sqrt(varianceZCR / (double)validCount);
    if (sdF0 < 1e-6) sdF0 = 1;
    if (sdZCR < 1e-6) sdZCR = 1;

    NSMutableArray<NSArray<NSNumber *> *> *normalized = [NSMutableArray arrayWithCapacity:validCount];
    for (NSArray<NSNumber *> *point in points) {
        [normalized addObject:@[
            @((point[0].doubleValue - meanF0) / sdF0),
            @((point[1].doubleValue - meanZCR) / sdZCR)
        ]];
    }

    NSArray<NSNumber *> *minPoint = normalized.firstObject;
    NSArray<NSNumber *> *maxPoint = normalized.firstObject;
    for (NSArray<NSNumber *> *point in normalized) {
        if (point[0].doubleValue < minPoint[0].doubleValue) minPoint = point;
        if (point[0].doubleValue > maxPoint[0].doubleValue) maxPoint = point;
    }
    double centerA[2] = {minPoint[0].doubleValue, minPoint[1].doubleValue};
    double centerB[2] = {maxPoint[0].doubleValue, maxPoint[1].doubleValue};
    NSMutableArray<NSNumber *> *assignment = [NSMutableArray arrayWithCapacity:validCount];
    for (NSUInteger i = 0; i < validCount; i++) [assignment addObject:@0];

    for (NSInteger iteration = 0; iteration < 12; iteration++) {
        double sumA[2] = {0, 0};
        double sumB[2] = {0, 0};
        NSUInteger countA = 0;
        NSUInteger countB = 0;
        for (NSUInteger i = 0; i < validCount; i++) {
            NSArray<NSNumber *> *point = normalized[i];
            double dxA = point[0].doubleValue - centerA[0];
            double dyA = point[1].doubleValue - centerA[1];
            double dxB = point[0].doubleValue - centerB[0];
            double dyB = point[1].doubleValue - centerB[1];
            BOOL a = (dxA * dxA + dyA * dyA) <= (dxB * dxB + dyB * dyB);
            assignment[i] = @(a ? 0 : 1);
            if (a) {
                sumA[0] += point[0].doubleValue;
                sumA[1] += point[1].doubleValue;
                countA++;
            } else {
                sumB[0] += point[0].doubleValue;
                sumB[1] += point[1].doubleValue;
                countB++;
            }
        }
        if (!countA || !countB) break;
        centerA[0] = sumA[0] / (double)countA;
        centerA[1] = sumA[1] / (double)countA;
        centerB[0] = sumB[0] / (double)countB;
        centerB[1] = sumB[1] / (double)countB;
    }

    double within = 0;
    for (NSUInteger i = 0; i < validCount; i++) {
        NSArray<NSNumber *> *point = normalized[i];
        double *center = assignment[i].integerValue == 0 ? centerA : centerB;
        double dx = point[0].doubleValue - center[0];
        double dy = point[1].doubleValue - center[1];
        within += dx * dx + dy * dy;
    }
    within = sqrt(within / (double)validCount);
    double between = sqrt(pow(centerA[0] - centerB[0], 2) + pow(centerA[1] - centerB[1], 2));

    NSMutableArray<NSNumber *> *speakers = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) [speakers addObject:@(-1)];

    double rawF0A = 0;
    double rawF0B = 0;
    double rawMinA = DBL_MAX;
    double rawMaxA = 0;
    double rawMinB = DBL_MAX;
    double rawMaxB = 0;
    NSUInteger rawCountA = 0;
    NSUInteger rawCountB = 0;
    for (NSUInteger j = 0; j < validCount; j++) {
        double value = points[j][0].doubleValue;
        if (assignment[j].integerValue == 0) {
            rawF0A += value;
            rawCountA++;
            rawMinA = MIN(rawMinA, value);
            rawMaxA = MAX(rawMaxA, value);
        } else {
            rawF0B += value;
            rawCountB++;
            rawMinB = MIN(rawMinB, value);
            rawMaxB = MAX(rawMaxB, value);
        }
    }
    double pitchRatio = 1;
    BOOL separatedRanges = NO;
    if (rawCountA && rawCountB) {
        double meanA = rawF0A / (double)rawCountA;
        double meanB = rawF0B / (double)rawCountB;
        pitchRatio = exp(fabs(meanA - meanB));
        double lowMax = meanA < meanB ? rawMaxA : rawMaxB;
        double highMin = meanA < meanB ? rawMinB : rawMinA;
        double boundary = (lowMax + highMin) / 2.0;
        separatedRanges = (highMin > lowMax && (highMin - lowMax) > 0.06 * boundary);
    }
    BOOL twoSpeakers = (pitchRatio >= 1.30 &&
                        separatedRanges &&
                        between > 1.8 * within &&
                        rawCountA >= 2 &&
                        rawCountB >= 2);
    NSInteger firstCluster = assignment.firstObject.integerValue;
    NSString *genderForSpeaker0 = @"unknown";
    NSString *genderForSpeaker1 = @"unknown";
    if (twoSpeakers) {
        double meanA = rawF0A / (double)rawCountA;
        double meanB = rawF0B / (double)rawCountB;
        NSString *genderA = exp(meanA) >= 165 ? @"female" : @"male";
        NSString *genderB = exp(meanB) >= 165 ? @"female" : @"male";
        if (firstCluster == 0) {
            genderForSpeaker0 = genderA;
            genderForSpeaker1 = genderB;
        } else {
            genderForSpeaker0 = genderB;
            genderForSpeaker1 = genderA;
        }
    }
    if (!twoSpeakers) {
        for (NSUInteger i = 0; i < count; i++) speakers[i] = @0;
    } else {
        for (NSUInteger j = 0; j < validCount; j++) {
            NSInteger cluster = assignment[j].integerValue;
            NSInteger speaker = (cluster == firstCluster) ? 0 : 1;
            speakers[validIndices[j].unsignedIntegerValue] = @(speaker);
        }
        NSInteger previous = 0;
        for (NSUInteger i = 0; i < count; i++) {
            if (speakers[i].integerValue < 0) {
                speakers[i] = @(previous);
            } else {
                previous = speakers[i].integerValue;
            }
        }
        for (NSUInteger i = 1; i + 1 < count; i++) {
            NSInteger current = speakers[i].integerValue;
            NSInteger before = speakers[i - 1].integerValue;
            NSInteger after = speakers[i + 1].integerValue;
            if (current != before && before == after) {
                double duration = [segments[i][@"e"] doubleValue] - [segments[i][@"s"] doubleValue];
                NSInteger confidence = [segments[i][@"voice"][@"conf"] integerValue];
                if (duration < 0.9 || confidence < 6) speakers[i] = @(before);
            }
        }
    }

    for (NSUInteger i = 0; i < count; i++) {
        NSMutableDictionary *updated = [segments[i] mutableCopy];
        NSInteger speaker = speakers[i].integerValue;
        updated[@"sp"] = speakers[i];
        updated[@"g"] = speaker == 0 ? genderForSpeaker0 : genderForSpeaker1;
        segments[i] = updated;
    }
    XTLog(@"speaker clusters: valid=%lu two=%d pitch=%.2f between=%.2f within=%.2f",
          (unsigned long)validCount, twoSpeakers, pitchRatio, between, within);
}

#pragma mark - Player discovery

@interface XTPlayerHit : NSObject
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *layer;
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, assign) CGFloat score;
@property (nonatomic, assign) CGFloat visibleRatio;
@property (nonatomic, assign) BOOL inPresented;
@property (nonatomic, assign) BOOL fullScreen;
@end

@implementation XTPlayerHit
@end

static NSArray<UIWindow *> *XTAllWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && window.alpha > 0.01) [windows addObject:window];
        }
    }
    return windows;
}

static UIWindow *XTActiveWindow(void) {
    NSArray<UIWindow *> *windows = XTAllWindows();
    for (UIWindow *window in windows) if (window.isKeyWindow) return window;
    UIWindow *legacy = UIApplication.sharedApplication.keyWindow;
    if (legacy) return legacy;
    return windows.firstObject;
}

static BOOL XTLayerVisible(CALayer *layer, UIWindow *window) {
    if (!layer || !window) return NO;
    for (CALayer *current = layer; current; current = current.superlayer) {
        if (current.hidden || current.opacity < 0.01) return NO;
    }
    CGRect rect = [layer convertRect:layer.bounds toLayer:window.layer];
    if (!isfinite(rect.size.width) || !isfinite(rect.size.height)) return NO;
    return rect.size.width > 1 && rect.size.height > 1 && CGRectIntersectsRect(rect, window.bounds);
}

static BOOL XTHitVisible(XTPlayerHit *hit) {
    return hit && hit.window && XTLayerVisible(hit.layer, hit.window);
}

static BOOL XTSameVideo(XTPlayerHit *a, XTPlayerHit *b) {
    if (!a || !b) return NO;
    AVPlayerItem *itemA = a.player.currentItem;
    AVPlayerItem *itemB = b.player.currentItem;
    return a.player == b.player && itemA && itemA == itemB;
}

static BOOL XTLayerInsideView(CALayer *layer, UIView *view) {
    if (!layer || !view) return NO;
    for (CALayer *current = layer; current; current = current.superlayer) {
        if (current == view.layer) return YES;
    }
    return NO;
}

static void XTScanLayers(CALayer *layer, UIWindow *window, XTPlayerHit **best) {
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayerLayer *playerLayer = (AVPlayerLayer *)layer;
        AVPlayer *player = playerLayer.player;
        AVPlayerItem *item = player.currentItem;
        if (player && player.status != AVPlayerStatusFailed && item) {
            BOOL visible = XTLayerVisible(playerLayer, window);
            UIViewController *presented = window.rootViewController.presentedViewController;
            BOOL inPresented = presented && XTLayerInsideView(playerLayer, presented.view);
            CGRect rect = [playerLayer convertRect:playerLayer.bounds toLayer:window.layer];
            BOOL intersects = CGRectIntersectsRect(rect, window.bounds);
            CGFloat score = 0;
            if (isfinite(rect.size.width) && isfinite(rect.size.height)) {
                score = rect.size.width * rect.size.height;
            }
            CGFloat windowArea = window.bounds.size.width * window.bounds.size.height;
            CGRect visibleRect = CGRectIntersection(rect, window.bounds);
            CGFloat visibleRatio = 0;
            if (windowArea > 0 && !CGRectIsNull(visibleRect) && !CGRectIsEmpty(visibleRect)) {
                visibleRatio = (visibleRect.size.width * visibleRect.size.height) / windowArea;
            }
            if (windowArea > 0 && score > windowArea * 0.5) score += 2e8;
            if (visible) score += 1e9;
            if (inPresented) score += 2e9;
            if (window.isKeyWindow) score += 5e8;
            if (window.windowLevel > UIWindowLevelNormal) score += 5e8;
            if (intersects) score += 1e7;
            if (player.rate > 0) score += 1e8;
            if (item.status == AVPlayerItemStatusReadyToPlay) score += 1e5;
            score += window.windowLevel * 1e4;

            if (!*best || score > (*best).score) {
                XTPlayerHit *hit = [XTPlayerHit new];
                hit.player = player;
                hit.layer = playerLayer;
                hit.window = window;
                hit.score = score;
                hit.visibleRatio = visibleRatio;
                hit.inPresented = inPresented;
                hit.fullScreen = inPresented || visibleRatio >= 0.60 || window.windowLevel > UIWindowLevelNormal;
                *best = hit;
            }
        }
    }
    for (CALayer *sub in layer.sublayers) XTScanLayers(sub, window, best);
}

static XTPlayerHit *XTFindPlayer(void) {
    XTPlayerHit *best = nil;
    for (UIWindow *window in XTAllWindows()) {
        XTScanLayers(window.layer, window, &best);
    }
    return best;
}

#pragma mark - Overlay views

@interface XTPaddedLabel : UILabel
@end

@implementation XTPaddedLabel
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, UIEdgeInsetsMake(4, 8, 4, 8))];
}
- (CGSize)intrinsicContentSize {
    CGSize size = [super intrinsicContentSize];
    return CGSizeMake(size.width + 16, size.height + 8);
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize fitted = [super sizeThatFits:CGSizeMake(MAX(1, size.width - 16), size.height)];
    return CGSizeMake(fitted.width + 16, fitted.height + 8);
}
@end

@interface XTIconButton : UIButton
@end

@implementation XTIconButton
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    CGFloat horizontal = MAX(0, (44.0 - CGRectGetWidth(self.bounds)) / 2.0);
    CGFloat vertical = MAX(0, (44.0 - CGRectGetHeight(self.bounds)) / 2.0);
    return CGRectContainsPoint(CGRectInset(self.bounds, -horizontal, -vertical), point);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.92, 0.92) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.82 : 1.0;
    } completion:nil];
}
@end

static XTIconButton *gButton;
static XTPaddedLabel *gLabel;
static XTPaddedLabel *gStatusLabel;
static UIImageView *gIconView;
static UIVisualEffectView *gButtonBlur;
static UIActivityIndicatorView *gSpinner;
static UIWindow *gHostWindow;
static XTPlayerHit *gHit;
static __weak AVPlayerItem *gItem;
static NSArray<NSDictionary *> *gSubs;
static XTState gState = XTStateIdle;
static BOOL gDragging;
static NSInteger gTickCount;
static XTPlayerHit *gCandidateHit;
static CFAbsoluteTime gCandidateSince;
static CFAbsoluteTime gOverlayGraceUntil;
static BOOL gOverlayWasVisible;

#pragma mark - Status and alerts

static void XTStatus(NSString *text) {
    XTMain(^{
        NSString *value = text ?: @"";
        BOOL idle = !value.length || [value isEqualToString:@"ترجم"];
        gButton.accessibilityLabel = idle
            ? @"ترجمة الفيديو"
            : [NSString stringWithFormat:@"ترجمة الفيديو، %@", value];
        if (!gStatusLabel) return;
        gStatusLabel.text = value;
        BOOL activeVideo = gHit && gHit.fullScreen && XTHitVisible(gHit);
        BOOL grace = gOverlayWasVisible && gOverlayGraceUntil > CFAbsoluteTimeGetCurrent();
        gStatusLabel.hidden = idle || !(activeVideo || grace);
        if (!gStatusLabel.hidden) {
            [gStatusLabel sizeToFit];
            gStatusLabel.layer.cornerRadius = CGRectGetHeight(gStatusLabel.bounds) / 2.0;
        }
    });
}

static UIViewController *XTTopViewController(void) {
    UIWindow *window = XTActiveWindow();
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController) controller = controller.presentedViewController;
    while ([controller isKindOfClass:UIAlertController.class] && controller.presentingViewController) {
        controller = controller.presentingViewController;
    }
    return controller;
}

static void XTAlertAttempt(NSString *title, NSString *message,
                           NSArray<UIAlertAction *> *actions, NSInteger attempt) {
    XTMain(^{
        UIViewController *controller = XTTopViewController();
        if (!controller) {
            if (attempt < 5) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    XTAlertAttempt(title, message, actions, attempt + 1);
                });
            } else {
                XTLog(@"alert dropped (no view controller): %@", message);
            }
            return;
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        NSArray<UIAlertAction *> *finalActions = actions.count
            ? actions
            : @[[UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleDefault handler:nil]];
        for (UIAlertAction *action in finalActions) [alert addAction:action];
        [controller presentViewController:alert animated:YES completion:nil];
    });
}

static void XTAlert(NSString *title, NSString *message, NSArray<UIAlertAction *> *actions) {
    XTAlertAttempt(title, message, actions, 0);
}

#pragma mark - Settings

static void XTShowKeyAlert(void) {
    XTMain(^{
        UIViewController *controller = XTTopViewController();
        if (!controller) return;
        NSString *existing = XTKeychainGet();
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"مفتاح Groq"
                                                                       message:@"أدخل المفتاح من console.groq.com/keys. يُحفظ في Keychain بأمان."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.secureTextEntry = YES;
            field.placeholder = @"gsk_...";
            field.text = existing ?: @"";
            field.autocapitalizationType = UITextAutocapitalizationTypeNone;
            field.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        __weak UIAlertController *weakAlert = alert;

        [alert addAction:[UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]];
        if (existing.length) {
            [alert addAction:[UIAlertAction actionWithTitle:@"حذف" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                XTKeychainDelete();
                XTAlert(@"XTranslate", @"تم حذف المفتاح.", nil);
            }]];
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"حفظ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            UIAlertController *strongAlert = weakAlert;
            if (!strongAlert) return;
            NSString *key = XTNormalizeKey(strongAlert.textFields.firstObject.text);
            if (!key.length) {
                XTKeychainDelete();
                XTAlert(@"XTranslate", @"تم حذف المفتاح.", nil);
                return;
            }
            if (!XTKeychainSet(key)) {
                XTAlert(@"XTranslate", @"تعذر حفظ المفتاح في Keychain.", nil);
                return;
            }
            XTStatus(@"تحقق...");
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *validationError = nil;
                BOOL valid = XTValidateKey(key, &validationError);
                XTMain(^{
                    if (gState == XTStateIdle) XTStatus(@"ترجم");
                    if (valid) {
                        XTAlert(@"XTranslate", @"تم حفظ المفتاح والتحقق منه بنجاح.", nil);
                    } else {
                        XTAlert(@"XTranslate", validationError.localizedDescription ?: @"تعذر التحقق من المفتاح.", @[
                            [UIAlertAction actionWithTitle:@"تعديل المفتاح" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                                XTShowKeyAlert();
                            }],
                            [UIAlertAction actionWithTitle:@"لاحقاً" style:UIAlertActionStyleCancel handler:nil]
                        ]);
                    }
                });
            });
        }]];
        [controller presentViewController:alert animated:YES completion:nil];
    });
}

static void XTShowMenu(void) {
    XTMain(^{
        UIViewController *controller = XTTopViewController();
        if (!controller) return;
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"XTranslate"
                                                                        message:nil
                                                                 preferredStyle:UIAlertControllerStyleActionSheet];

        [sheet addAction:[UIAlertAction actionWithTitle:@"تعيين / تغيير مفتاح Groq"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            XTShowKeyAlert();
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"اختبار المفتاح"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            NSString *key = XTKeychainGet();
            if (!key.length) {
                XTAlert(@"XTranslate", @"لا يوجد مفتاح محفوظ.", nil);
                return;
            }
            XTStatus(@"تحقق...");
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *validationError = nil;
                BOOL valid = XTValidateKey(key, &validationError);
                XTMain(^{
                    if (gState == XTStateIdle) XTStatus(@"ترجم");
                    XTAlert(@"XTranslate", valid ? @"المفتاح صالح." :
                           (validationError.localizedDescription ?: @"المفتاح غير صالح."), nil);
                });
            });
        }]];

        BOOL speakersOn = XTEnableSpeakersValue();
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"فصل المتحدثين: %@",
                                                          speakersOn ? @"مفعّل" : @"متوقف"]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setBool:!speakersOn
                                                  forKey:XTEnableSpeakersDefaults];
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"تأخير الترجمة"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIViewController *top = XTTopViewController();
                if (!top) return;
                UIAlertController *delaySheet = [UIAlertController
                    alertControllerWithTitle:@"تأخير الترجمة"
                                     message:@"اختر مقدار التأخير بالثواني."
                              preferredStyle:UIAlertControllerStyleActionSheet];
                NSArray<NSNumber *> *values = @[@0.0, @0.15, @0.25, @0.40, @0.60];
                for (NSNumber *value in values) {
                    NSString *title = [NSString stringWithFormat:@"%.2f ثانية", value.doubleValue];
                    [delaySheet addAction:[UIAlertAction actionWithTitle:title
                                                                  style:UIAlertActionStyleDefault
                                                                handler:^(UIAlertAction *selected) {
                        [NSUserDefaults.standardUserDefaults setObject:value
                                                               forKey:XTSubtitleDelayDefaults];
                    }]];
                }
                [delaySheet addAction:[UIAlertAction actionWithTitle:@"إلغاء"
                                                              style:UIAlertActionStyleCancel
                                                            handler:nil]];
                if (delaySheet.popoverPresentationController) {
                    delaySheet.popoverPresentationController.sourceView = gButton;
                    delaySheet.popoverPresentationController.sourceRect = gButton.bounds;
                }
                [top presentViewController:delaySheet animated:YES completion:nil];
            });
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"مسح الكاش"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            XTCacheClear();
            XTAlert(@"XTranslate", @"تم مسح الكاش.", nil);
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"إعادة تعيين موضع الزر"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            XTPlaceButtonDefault();
        }]];

        if (gState != XTStateIdle) {
            [sheet addAction:[UIAlertAction actionWithTitle:@"إلغاء العملية"
                                                      style:UIAlertActionStyleDestructive
                                                    handler:^(UIAlertAction *action) {
                XTCancelWork();
            }]];
        }

        [sheet addAction:[UIAlertAction actionWithTitle:@"إغلاق"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];

        if (sheet.popoverPresentationController) {
            sheet.popoverPresentationController.sourceView = gButton;
            sheet.popoverPresentationController.sourceRect = gButton.bounds;
        }
        [controller presentViewController:sheet animated:YES completion:nil];
    });
}

#pragma mark - Controller

@interface XTController : NSObject
+ (instancetype)shared;
- (void)start;
- (void)onTap;
- (void)onPan:(UIPanGestureRecognizer *)pan;
- (void)onLongPress:(UILongPressGestureRecognizer *)press;
- (void)tick;
- (void)layoutLabel;
@end

static NSTimer *gTimer;

static CGPoint XTClampCenter(CGPoint center, UIWindow *window, CGSize size) {
    if (!window) return center;
    CGFloat halfWidth = size.width / 2.0;
    CGFloat halfHeight = size.height / 2.0;
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat minX = safe.left + halfWidth + 8;
    CGFloat maxX = window.bounds.size.width - safe.right - halfWidth - 8;
    CGFloat minY = safe.top + halfHeight + 8;
    CGFloat maxY = window.bounds.size.height - safe.bottom - halfHeight - 8;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    center.x = MAX(minX, MIN(center.x, maxX));
    center.y = MAX(minY, MIN(center.y, maxY));
    return center;
}

static CGRect XTVideoRectInWindow(UIWindow *window) {
    if (!gHit || !gHit.layer || !window) return CGRectNull;
    CGRect source = gHit.layer.bounds;
    CGRect video = gHit.layer.videoRect;
    if (isfinite(video.origin.x) && isfinite(video.origin.y) &&
        isfinite(video.size.width) && isfinite(video.size.height) &&
        video.size.width > 2 && video.size.height > 2) {
        source = video;
    }
    CGRect rect = [gHit.layer convertRect:source toLayer:window.layer];
    if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
        !isfinite(rect.size.width) || !isfinite(rect.size.height)) return CGRectNull;
    if (rect.size.width < 2 || rect.size.height < 2) return CGRectNull;
    return rect;
}

static CGPoint XTClampCenterToRect(CGPoint center, CGRect rect, CGSize size, UIWindow *window) {
    if (CGRectIsNull(rect) || rect.size.width < 2 || rect.size.height < 2) {
        return XTClampCenter(center, window, size);
    }
    if (window) {
        CGRect visible = CGRectIntersection(rect, window.bounds);
        if (!CGRectIsNull(visible) && visible.size.width > 2 && visible.size.height > 2) rect = visible;
    }
    CGFloat halfWidth = size.width / 2.0;
    CGFloat halfHeight = size.height / 2.0;
    CGFloat margin = 6;
    CGFloat minX = CGRectGetMinX(rect) + halfWidth + margin;
    CGFloat maxX = CGRectGetMaxX(rect) - halfWidth - margin;
    CGFloat minY = CGRectGetMinY(rect) + halfHeight + margin;
    CGFloat maxY = CGRectGetMaxY(rect) - halfHeight - margin;
    if (maxX < minX) minX = maxX = CGRectGetMidX(rect);
    if (maxY < minY) minY = maxY = CGRectGetMidY(rect);
    center.x = MAX(minX, MIN(center.x, maxX));
    center.y = MAX(minY, MIN(center.y, maxY));
    return XTClampCenter(center, window, size);
}

static BOOL XTParseRelativePoint(NSString *text, CGPoint *point) {
    if (!text.length || !point) return NO;
    NSArray<NSString *> *parts = [text componentsSeparatedByString:@","];
    if (parts.count != 2) return NO;
    double x = [parts[0] doubleValue];
    double y = [parts[1] doubleValue];
    if (!isfinite(x) || !isfinite(y)) return NO;
    point->x = MAX(0.0, MIN(1.0, x));
    point->y = MAX(0.0, MIN(1.0, y));
    return YES;
}

static void XTPlaceButtonDefault(void) {
    XTMain(^{
        if (!gButton) return;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:XTButtonCenterDefaults];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:XTButtonRelativeDefaults];
        XTEnsureOverlay();
    });
}

static void XTCreateOverlayIfNeeded(void) {
    if (gButton) return;
    XTController *controller = [XTController shared];

    gButton = [XTIconButton buttonWithType:UIButtonTypeCustom];
    gButton.bounds = CGRectMake(0, 0, 34, 34);
    gButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.30];
    gButton.tintColor = UIColor.whiteColor;
    gButton.layer.cornerRadius = 17;
    gButton.clipsToBounds = YES;
    gButton.layer.borderWidth = 0.5;
    gButton.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    gButton.accessibilityLabel = @"ترجمة الفيديو";
    gButton.accessibilityHint = @"اضغط لبدء ترجمة الفيديو";

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    gButtonBlur = [[UIVisualEffectView alloc] initWithEffect:blur];
    gButtonBlur.userInteractionEnabled = NO;
    gButtonBlur.frame = gButton.bounds;
    gButtonBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [gButton addSubview:gButtonBlur];

    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [UIImage systemImageNamed:@"character.bubble" withConfiguration:symbolConfig];
    if (!icon) icon = [UIImage systemImageNamed:@"text.bubble" withConfiguration:symbolConfig];
    if (!icon) icon = [UIImage systemImageNamed:@"globe" withConfiguration:symbolConfig];
    gIconView = [[UIImageView alloc] initWithImage:icon];
    gIconView.tintColor = [UIColor colorWithWhite:1 alpha:0.95];
    gIconView.contentMode = UIViewContentModeScaleAspectFit;
    gIconView.frame = CGRectMake(0, 0, 18, 18);
    gIconView.center = CGPointMake(17, 17);
    gIconView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    gIconView.userInteractionEnabled = NO;
    [gButton addSubview:gIconView];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:controller
                                                                         action:@selector(onTap)];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:controller
                                                                         action:@selector(onPan:)];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:controller
                                                                                       action:@selector(onLongPress:)];
    pan.cancelsTouchesInView = NO;
    press.minimumPressDuration = 0.55;
    press.cancelsTouchesInView = YES;
    [tap requireGestureRecognizerToFail:pan];
    [tap requireGestureRecognizerToFail:press];
    [gButton addGestureRecognizer:tap];
    [gButton addGestureRecognizer:pan];
    [gButton addGestureRecognizer:press];

    gLabel = [XTPaddedLabel new];
    gLabel.numberOfLines = 3;
    gLabel.lineBreakMode = NSLineBreakByWordWrapping;
    gLabel.textAlignment = NSTextAlignmentCenter;
    gLabel.textColor = UIColor.whiteColor;
    gLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    gLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    gLabel.layer.cornerRadius = 8;
    gLabel.layer.masksToBounds = YES;
    gLabel.userInteractionEnabled = NO;
    gLabel.hidden = YES;

    gSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    gSpinner.color = UIColor.whiteColor;
    gSpinner.hidesWhenStopped = YES;
    gSpinner.userInteractionEnabled = NO;
    gSpinner.frame = CGRectMake(0, 0, 20, 20);
    gSpinner.center = CGPointMake(17, 17);
    gSpinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [gButton addSubview:gSpinner];

    gStatusLabel = [XTPaddedLabel new];
    gStatusLabel.numberOfLines = 1;
    gStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    gStatusLabel.textAlignment = NSTextAlignmentCenter;
    gStatusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.94];
    gStatusLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.52];
    gStatusLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    gStatusLabel.layer.cornerRadius = 9;
    gStatusLabel.layer.masksToBounds = YES;
    gStatusLabel.userInteractionEnabled = NO;
    gStatusLabel.accessibilityElementsHidden = YES;
    gStatusLabel.hidden = YES;
}

static void XTEnsureOverlay(void) {
    XTMain(^{
        XTCreateOverlayIfNeeded();
        UIWindow *active = XTActiveWindow();
        UIWindow *host = gHit.window ?: active ?: gHostWindow;
        if (gHit.window && active && active != gHit.window &&
            (active.isKeyWindow || active.windowLevel > gHit.window.windowLevel)) {
            host = active;
        }
        if (!host) return;

        BOOL hasVideo = gHit != nil;
        BOOL videoActive = hasVideo && gHit.fullScreen && XTHitVisible(gHit);
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (videoActive) {
            gOverlayWasVisible = YES;
            gOverlayGraceUntil = 0;
        } else if (gOverlayWasVisible && gOverlayGraceUntil <= 0) {
            gOverlayGraceUntil = now + 1.5;
        }
        BOOL showOverlay = videoActive || (gOverlayWasVisible && gOverlayGraceUntil > now);
        if (!showOverlay) {
            gOverlayWasVisible = NO;
            gOverlayGraceUntil = 0;
        }
        gButton.hidden = !showOverlay;
        if (!showOverlay) {
            gStatusLabel.hidden = YES;
            gLabel.hidden = YES;
        } else if (gStatusLabel.text.length && ![gStatusLabel.text isEqualToString:@"ترجم"]) {
            gStatusLabel.hidden = NO;
        }

        if (gHostWindow != host) {
            [gButton removeFromSuperview];
            [gLabel removeFromSuperview];
            [gStatusLabel removeFromSuperview];
            gHostWindow = host;
            XTLog(@"overlay host: %@", NSStringFromClass(host.class));
        }
        if (!gButton.superview) [host addSubview:gButton];
        if (!gLabel.superview) [host addSubview:gLabel];
        if (!gStatusLabel.superview) [host addSubview:gStatusLabel];

        if (gButton.bounds.size.width < 1) {
            gButton.bounds = CGRectMake(0, 0, 34, 34);
        }

        CGRect videoRect = hasVideo ? XTVideoRectInWindow(host) : CGRectNull;
        if (!gDragging) {
            if (!CGRectIsNull(videoRect)) {
                CGPoint relative;
                NSString *savedRelative = [NSUserDefaults.standardUserDefaults stringForKey:XTButtonRelativeDefaults];
                CGPoint center;
                if (savedRelative.length && XTParseRelativePoint(savedRelative, &relative)) {
                    center = CGPointMake(CGRectGetMinX(videoRect) + relative.x * CGRectGetWidth(videoRect),
                                         CGRectGetMinY(videoRect) + relative.y * CGRectGetHeight(videoRect));
                } else {
                    center = CGPointMake(CGRectGetMaxX(videoRect) - gButton.bounds.size.width / 2.0 - 10,
                                         CGRectGetMinY(videoRect) + gButton.bounds.size.height / 2.0 + 10);
                }
                gButton.center = XTClampCenterToRect(center, videoRect, gButton.bounds.size, host);
            } else {
                NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:XTButtonCenterDefaults];
                if (saved.length) {
                    gButton.center = XTClampCenter(CGPointFromString(saved), host, gButton.bounds.size);
                } else {
                    CGFloat x = host.bounds.size.width - host.safeAreaInsets.right - 16 - gButton.bounds.size.width / 2.0;
                    CGFloat y = host.safeAreaInsets.top + 16 + gButton.bounds.size.height / 2.0;
                    gButton.center = XTClampCenter(CGPointMake(x, y), host, gButton.bounds.size);
                }
            }
        }

        gIconView.hidden = gSpinner.isAnimating;

        if (gStatusLabel && !gStatusLabel.hidden) {
            [gStatusLabel sizeToFit];
            gStatusLabel.layer.cornerRadius = CGRectGetHeight(gStatusLabel.bounds) / 2.0;
            CGFloat width = CGRectGetWidth(gStatusLabel.bounds);
            CGFloat height = CGRectGetHeight(gStatusLabel.bounds);
            CGFloat gap = 5;
            CGFloat centerX = gButton.center.x;
            CGFloat centerY = CGRectGetMaxY(gButton.frame) + gap + height / 2.0;
            if (centerY + height / 2.0 > host.bounds.size.height - host.safeAreaInsets.bottom - 4) {
                centerY = CGRectGetMinY(gButton.frame) - gap - height / 2.0;
            }
            centerY = MAX(height / 2.0 + 4, MIN(centerY,
                host.bounds.size.height - height / 2.0 - 4));
            centerX = MAX(width / 2.0 + 4, MIN(centerX,
                host.bounds.size.width - width / 2.0 - 4));
            gStatusLabel.center = CGPointMake(centerX, centerY);
        }

        UIViewController *presented = host.rootViewController.presentedViewController;
        if (!presented) {
            UIWindow *activeWindow = XTActiveWindow();
            if (activeWindow && activeWindow != host) {
                presented = activeWindow.rootViewController.presentedViewController;
            }
        }
        BOOL isAlert = [presented isKindOfClass:UIAlertController.class] ||
                       [presented.presentedViewController isKindOfClass:UIAlertController.class];
        if (!isAlert) {
            [host bringSubviewToFront:gLabel];
            [host bringSubviewToFront:gStatusLabel];
            [host bringSubviewToFront:gButton];
        }
    });
}

#pragma mark - Pipeline

static void XTFinishFailure(NSError *error, int generation, NSString *tempDirectory) {
    XTRemoveDirectory(tempDirectory);
    XTMain(^{
        if (gGeneration.load() != generation) return;
        gState = XTStateIdle;
        [gSpinner stopAnimating];
        XTStatus(@"ترجم");
        NSString *message = error.localizedDescription ?: @"حدث خطأ غير معروف.";
        if ([message containsString:@"مفتاح Groq"]) {
            XTAlert(@"XTranslate", message, @[
                [UIAlertAction actionWithTitle:@"تعيين المفتاح" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    XTShowKeyAlert();
                }],
                [UIAlertAction actionWithTitle:@"إغلاق" style:UIAlertActionStyleCancel handler:nil]
            ]);
        } else {
            XTAlert(@"XTranslate", message, @[
                [UIAlertAction actionWithTitle:@"نسخ التفاصيل" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    UIPasteboard.generalPasteboard.string = message;
                }],
                [UIAlertAction actionWithTitle:@"حسناً" style:UIAlertActionStyleCancel handler:nil]
            ]);
        }
    });
}

static void XTFinishSuccess(NSArray<NSDictionary *> *subs,
                            NSString *cacheKey,
                            AVPlayerItem *item,
                            int generation,
                            NSInteger translationFailures,
                            NSInteger failedChunks,
                            NSString *tempDirectory) {
    XTRemoveDirectory(tempDirectory);
    XTMain(^{
        if (gGeneration.load() != generation) return;
        gState = XTStateIdle;
        gSubs = subs;
        gItem = item;
        [gSpinner stopAnimating];
        XTStatus(@"ترجم");

        if (!subs.count) {
            XTAlert(@"XTranslate", @"لم يُعثر على كلام في الفيديو.", nil);
            return;
        }
        if (translationFailures > 0 || failedChunks > 0) {
            NSMutableString *message = [NSMutableString string];
            if (translationFailures > 0) {
                [message appendFormat:@"تعذرت ترجمة %ld مقطعاً؛ سيظهر النص الأصلي. ", (long)translationFailures];
            }
            if (failedChunks > 0) {
                [message appendFormat:@"تعذر استماع %ld جزء من الفيديو. ", (long)failedChunks];
            }
            XTAlert(@"XTranslate", message, nil);
        }
    });
}

static BOOL XTLoadAssetKeys(AVAsset *asset,
                            NSArray<NSString *> *keys,
                            BOOL (^isCancelled)(void),
                            NSError **error) {
    if (!asset) {
        if (error) *error = XTError(@"لا يوجد فيديو.");
        return NO;
    }
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:keys completionHandler:^{
        dispatch_semaphore_signal(semaphore);
    }];
    CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();
    while (YES) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            return NO;
        }
        long result = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
        if (result == 0) break;
        if (CFAbsoluteTimeGetCurrent() - startedAt > XTAssetLoadTimeout) {
            if (error) *error = XTError(@"انتهت مهلة تحميل الفيديو.");
            return NO;
        }
    }
    for (NSString *key in keys) {
        NSError *statusError = nil;
        AVKeyValueStatus status = [asset statusOfValueForKey:key error:&statusError];
        if (status == AVKeyValueStatusFailed) {
            if (error) *error = statusError ?: XTError(@"تعذر تحميل الفيديو.");
            return NO;
        }
    }
    return YES;
}

static NSString *XTAttributeValue(NSString *line, NSString *name) {
    NSString *needle = [name stringByAppendingString:@"="];
    NSRange range = [line rangeOfString:needle];
    if (range.location == NSNotFound) return nil;
    NSString *rest = [line substringFromIndex:NSMaxRange(range)];
    if ([rest hasPrefix:@"\""]) {
        NSRange end = [rest rangeOfString:@"\"" options:0 range:NSMakeRange(1, rest.length - 1)];
        if (end.location == NSNotFound) return nil;
        return [rest substringWithRange:NSMakeRange(1, end.location - 1)];
    }
    NSString *value = [rest componentsSeparatedByString:@","].firstObject;
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static NSURL *XTAudioPlaylistURL(NSString *playlist, NSURL *baseURL) {
    NSURL *best = nil;
    BOOL bestDefault = NO;
    BOOL bestAuto = NO;
    for (NSString *rawLine in [playlist componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (![line hasPrefix:@"#EXT-X-MEDIA:"]) continue;
        NSString *type = XTAttributeValue(line, @"TYPE");
        if (![type isEqualToString:@"AUDIO"]) continue;
        NSString *uri = XTAttributeValue(line, @"URI");
        if (!uri.length) continue;
        NSURL *candidate = [NSURL URLWithString:uri relativeToURL:baseURL].absoluteURL;
        if (!candidate) continue;
        if (!candidate.query.length && baseURL.query.length) {
            NSURLComponents *components = [NSURLComponents componentsWithURL:candidate resolvingAgainstBaseURL:NO];
            components.query = baseURL.query;
            if (components.URL) candidate = components.URL;
        }
        BOOL isDefault = [[XTAttributeValue(line, @"DEFAULT") uppercaseString] isEqualToString:@"YES"];
        BOOL isAuto = [[XTAttributeValue(line, @"AUTOSELECT") uppercaseString] isEqualToString:@"YES"];
        if (!best || (isDefault && !bestDefault) || (isAuto && !bestAuto && !bestDefault)) {
            best = candidate;
            bestDefault = isDefault;
            bestAuto = isAuto;
        }
    }
    return best;
}

static NSArray<NSURL *> *XTVariantPlaylistURLs(NSString *playlist, NSURL *baseURL) {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    BOOL expectingURI = NO;
    NSArray<NSString *> *lines = [playlist componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!line.length) continue;
        if ([line hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            expectingURI = YES;
            continue;
        }
        if ([line hasPrefix:@"#"]) continue;
        if (!expectingURI) continue;
        NSURL *url = [NSURL URLWithString:line relativeToURL:baseURL].absoluteURL;
        if (url && ![urls containsObject:url]) [urls addObject:url];
        expectingURI = NO;
    }
    return urls;
}

static NSString *XTFetchText(NSURL *url,
                             NSDictionary<NSString *, NSString *> *extraHeaders,
                             BOOL (^isCancelled)(void),
                             NSError **error) {
    if (!url) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 15.0;
    [request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/vnd.apple.mpegurl,application/x-mpegURL,*/*"
    forHTTPHeaderField:@"Accept"];
    for (NSString *key in extraHeaders) {
        if (extraHeaders[key].length) [request setValue:extraHeaders[key] forHTTPHeaderField:key];
    }
    NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:url];
    if (cookies.count) {
        NSDictionary<NSString *, NSString *> *headers = [NSHTTPCookie requestHeaderFieldsWithCookies:cookies];
        for (NSString *key in headers) [request setValue:headers[key] forHTTPHeaderField:key];
    }

    __block NSData *data = nil;
    __block NSURLResponse *response = nil;
    __block NSError *transportError = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d;
        response = r;
        transportError = e;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];

    CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();
    while (YES) {
        if (isCancelled && isCancelled()) {
            [task cancel];
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        long result = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
        if (result == 0) break;
        if (CFAbsoluteTimeGetCurrent() - startedAt > 20.0) {
            [task cancel];
            if (error) *error = XTError(@"انتهت مهلة تحميل قائمة HLS.");
            return nil;
        }
    }
    if (transportError) {
        if (error) *error = transportError;
        return nil;
    }
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
        if (code >= 300) {
            if (error) *error = XTError([NSString stringWithFormat:@"HTTP %ld لقائمة HLS.", (long)code]);
            return nil;
        }
    }
    if (!data.length) {
        if (error) *error = XTError(@"قائمة HLS فارغة.");
        return nil;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length && error) *error = XTError(@"تعذر قراءة قائمة HLS.");
    return text;
}

static NSData *XTDownloadData(NSURL *url,
                              BOOL (^isCancelled)(void),
                              NSError **error) {
    if (!url) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 30.0;
    [request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:url];
    if (cookies.count) {
        NSDictionary<NSString *, NSString *> *headers = [NSHTTPCookie requestHeaderFieldsWithCookies:cookies];
        for (NSString *key in headers) [request setValue:headers[key] forHTTPHeaderField:key];
    }

    __block NSData *data = nil;
    __block NSURLResponse *response = nil;
    __block NSError *transportError = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d;
        response = r;
        transportError = e;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];

    CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();
    while (YES) {
        if (isCancelled && isCancelled()) {
            [task cancel];
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        long result = dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
        if (result == 0) break;
        if (CFAbsoluteTimeGetCurrent() - startedAt > 30.0) {
            [task cancel];
            if (error) *error = XTError(@"انتهت مهلة تنزيل مقطع الصوت.");
            return nil;
        }
    }
    if (transportError) {
        if (error) *error = transportError;
        return nil;
    }
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
        if (code >= 300) {
            if (error) *error = XTError([NSString stringWithFormat:@"HTTP %ld لمقطع الصوت.", (long)code]);
            return nil;
        }
    }
    if (!data.length) {
        if (error) *error = XTError(@"مقطع صوت فارغ.");
        return nil;
    }
    return data;
}

static BOOL XTParseAudioPlaylist(NSString *playlist,
                                 NSURL *baseURL,
                                 NSURL **initURL,
                                 NSArray<NSURL *> **segmentURLs,
                                 NSError **error) {
    if (!playlist.length) {
        if (error) *error = XTError(@"قائمة الصوت فارغة.");
        return NO;
    }
    if ([playlist containsString:@"#EXT-X-KEY:"] && ![playlist containsString:@"METHOD=NONE"]) {
        if (error) *error = XTError(@"قائمة الصوت مشفرة (AES) ولا يمكن تنزيلها مباشرة.");
        return NO;
    }
    if ([playlist containsString:@"#EXT-X-BYTERANGE"]) {
        if (error) *error = XTError(@"قائمة الصوت تستخدم BYTERANGE وغير مدعومة.");
        return NO;
    }
    NSURL *mapURL = nil;
    NSMutableArray<NSURL *> *segments = [NSMutableArray array];
    for (NSString *rawLine in [playlist componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!line.length) continue;
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSString *uri = XTAttributeValue(line, @"URI");
            if (uri.length) mapURL = [NSURL URLWithString:uri relativeToURL:baseURL].absoluteURL;
            continue;
        }
        if ([line hasPrefix:@"#"]) continue;
        NSURL *url = [NSURL URLWithString:line relativeToURL:baseURL].absoluteURL;
        if (url) [segments addObject:url];
    }
    if (!mapURL) {
        if (error) *error = XTError(@"قائمة الصوت ليست fMP4؛ لا يمكن دمجها محلياً.");
        return NO;
    }
    if (!segments.count) {
        if (error) *error = XTError(@"قائمة الصوت لا تحتوي على مقاطع.");
        return NO;
    }
    if (initURL) *initURL = mapURL;
    if (segmentURLs) *segmentURLs = segments;
    return YES;
}

static NSString *XTDownloadHLSAudio(NSURL *playlistURL,
                                    NSString *directory,
                                    BOOL (^isCancelled)(void),
                                    NSError **error) {
    NSError *fetchError = nil;
    NSString *playlist = XTFetchText(playlistURL, nil, isCancelled, &fetchError);
    if (!playlist.length) {
        if (error) *error = fetchError ?: XTError(@"تعذر تحميل قائمة الصوت.");
        return nil;
    }
    NSURL *initURL = nil;
    NSArray<NSURL *> *segments = nil;
    NSError *parseError = nil;
    if (!XTParseAudioPlaylist(playlist, playlistURL, &initURL, &segments, &parseError)) {
        if (error) *error = parseError;
        return nil;
    }
    XTLog(@"downloading HLS audio: %lu segments", (unsigned long)segments.count);
    NSMutableData *output = [NSMutableData data];
    NSError *downloadError = nil;
    NSData *initData = XTDownloadData(initURL, isCancelled, &downloadError);
    if (!initData) {
        if (error) *error = downloadError;
        return nil;
    }
    [output appendData:initData];
    for (NSUInteger i = 0; i < segments.count; i++) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        NSData *segment = XTDownloadData(segments[i], isCancelled, &downloadError);
        if (!segment) {
            if (error) *error = downloadError;
            return nil;
        }
        [output appendData:segment];
        if (i % 10 == 0 || i + 1 == segments.count) {
            XTStatus([NSString stringWithFormat:@"تنزيل الصوت %d%%",
                      (int)(((i + 1) * 100) / segments.count)]);
        }
    }
    NSString *path = [directory stringByAppendingPathComponent:@"hls-audio.mp4"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSError *writeError = nil;
    if (![output writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = writeError ?: XTError(@"تعذر حفظ الصوت المنزّل.");
        return nil;
    }
    XTLog(@"downloaded HLS audio: %lu bytes -> %@", (unsigned long)output.length, path);
    return path;
}

static AVAsset *XTResolveAudioAsset(AVAsset *asset,
                                    AVPlayerItem *item,
                                    NSString *directory,
                                    BOOL (^isCancelled)(void),
                                    NSError **error) {
    if (![asset isKindOfClass:AVURLAsset.class]) {
        if (error) *error = XTError(@"لا يمكن استخراج الصوت من نوع الفيديو هذا.");
        return nil;
    }
    NSURL *assetURL = ((AVURLAsset *)asset).URL;
    NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
    if (assetURL) [candidates addObject:assetURL];
    for (AVPlayerItemAccessLogEvent *event in item.accessLog.events) {
        NSString *logURI = event.URI;
        if (!logURI.length) continue;
        NSURL *logURL = [NSURL URLWithString:logURI];
        if (logURL && ![candidates containsObject:logURL]) [candidates addObject:logURL];
    }

    NSError *lastError = nil;
    NSError *audioRenditionError = nil;
    XTLog(@"audio resolve candidates: %lu", (unsigned long)candidates.count);
    for (NSURL *candidate in candidates) XTLog(@"  candidate: %@", candidate.absoluteString);
    for (NSURL *candidate in candidates) {
        if (isCancelled && isCancelled()) break;
        NSError *fetchError = nil;
        NSString *playlist = XTFetchText(candidate, nil, isCancelled, &fetchError);
        if (!playlist.length) {
            NSDictionary *retryHeaders = @{
                @"Referer": @"https://x.com/",
                @"Origin": @"https://x.com"
            };
            NSError *retryError = nil;
            playlist = XTFetchText(candidate, retryHeaders, isCancelled, &retryError);
            if (playlist.length) fetchError = nil; else fetchError = retryError ?: fetchError;
        }
        if (!playlist.length) {
            XTLog(@"playlist fetch failed for %@: %@", candidate.absoluteString,
                  fetchError.localizedDescription);
            lastError = fetchError ?: XTError(@"تعذر تحميل قائمة HLS.");
            continue;
        }
        if (![playlist containsString:@"#EXTM3U"]) {
            XTLog(@"candidate is not an HLS playlist: %@", candidate.absoluteString);
            lastError = XTError(@"المصدر ليس قائمة HLS صالحة.");
            continue;
        }
        NSURL *audioURL = XTAudioPlaylistURL(playlist, candidate);
        if (!audioURL) {
            if ([playlist containsString:@"#EXTINF"]) {
                NSMutableDictionary *mediaOptions = [@{
                    AVURLAssetPreferPreciseDurationAndTimingKey: @YES
                } mutableCopy];
                NSArray<NSHTTPCookie *> *mediaCookies =
                    [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:candidate];
                if (mediaCookies.count) mediaOptions[AVURLAssetHTTPCookiesKey] = mediaCookies;
                mediaOptions[AVURLAssetHTTPUserAgentKey] =
                    @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148";
                AVURLAsset *mediaAsset = [AVURLAsset URLAssetWithURL:candidate options:mediaOptions];
                NSError *mediaError = nil;
                if (XTLoadAssetKeys(mediaAsset, @[@"tracks", @"duration"], isCancelled, &mediaError)) {
                    NSUInteger mediaAudio = [mediaAsset tracksWithMediaType:AVMediaTypeAudio].count;
                    XTLog(@"media playlist audio=%lu duration=%.2f url=%@",
                          (unsigned long)mediaAudio, CMTimeGetSeconds(mediaAsset.duration),
                          candidate.absoluteString);
                    if (mediaAudio) return mediaAsset;
                } else {
                    XTLog(@"media playlist load failed: %@", mediaError.localizedDescription);
                    lastError = mediaError;
                }
            }
            NSArray<NSURL *> *variants = XTVariantPlaylistURLs(playlist, candidate);
            if (variants.count) {
                XTLog(@"no separate audio; trying %lu muxed HLS variants", (unsigned long)variants.count);
                for (NSURL *variantURL in [variants reverseObjectEnumerator]) {
                    if (isCancelled && isCancelled()) break;
                    NSMutableDictionary *variantOptions = [@{
                        AVURLAssetPreferPreciseDurationAndTimingKey: @YES
                    } mutableCopy];
                    NSArray<NSHTTPCookie *> *variantCookies =
                        [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:variantURL];
                    if (variantCookies.count) variantOptions[AVURLAssetHTTPCookiesKey] = variantCookies;
                    variantOptions[AVURLAssetHTTPUserAgentKey] =
                        @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148";
                    AVURLAsset *variant = [AVURLAsset URLAssetWithURL:variantURL options:variantOptions];
                    NSError *variantError = nil;
                    if (!XTLoadAssetKeys(variant, @[@"tracks", @"duration"], isCancelled, &variantError)) {
                        XTLog(@"variant load failed: %@ (%@)", variantURL.absoluteString,
                              variantError.localizedDescription);
                        lastError = variantError;
                        continue;
                    }
                    NSUInteger variantAudio = [variant tracksWithMediaType:AVMediaTypeAudio].count;
                    XTLog(@"variant audio=%lu duration=%.2f url=%@",
                          (unsigned long)variantAudio, CMTimeGetSeconds(variant.duration),
                          variantURL.absoluteString);
                    if (variantAudio) return variant;
                }
                lastError = XTError(@"متغيرات HLS لا تحتوي على مسار صوتي.");
            } else {
                XTLog(@"no separate audio rendition in %@", candidate.absoluteString);
                lastError = XTError(@"قائمة HLS لا تحتوي على مسار صوت منفصل.");
            }
            continue;
        }
        XTLog(@"resolved audio playlist: %@", audioURL.absoluteString);

        NSError *audioDownloadError = nil;
        NSString *localAudioPath = XTDownloadHLSAudio(audioURL, directory, isCancelled, &audioDownloadError);
        if (localAudioPath) {
            AVURLAsset *localAudio = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:localAudioPath] options:nil];
            NSError *localAudioError = nil;
            if (XTLoadAssetKeys(localAudio, @[@"tracks", @"duration"], isCancelled, &localAudioError)
                && [localAudio tracksWithMediaType:AVMediaTypeAudio].count) {
                XTLog(@"using locally downloaded HLS audio");
                return localAudio;
            }
            audioDownloadError = localAudioError ?: XTError(@"تعذر تحميل الصوت المنزّل.");
        }
        if (audioDownloadError) {
            XTLog(@"local audio download failed: %@", audioDownloadError.localizedDescription);
            if (!audioRenditionError) audioRenditionError = audioDownloadError;
        }

        NSMutableDictionary *options = [@{
            AVURLAssetPreferPreciseDurationAndTimingKey: @YES
        } mutableCopy];
        NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:audioURL];
        if (cookies.count) options[AVURLAssetHTTPCookiesKey] = cookies;
        options[AVURLAssetHTTPUserAgentKey] =
            @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148";

        AVURLAsset *audioAsset = [AVURLAsset URLAssetWithURL:audioURL options:options];
        NSError *loadError = nil;
        if (!XTLoadAssetKeys(audioAsset, @[@"tracks", @"duration"], isCancelled, &loadError)) {
            XTLog(@"audio playlist load failed: %@", loadError.localizedDescription);
            if (!audioRenditionError) audioRenditionError = loadError;
            lastError = loadError;
            continue;
        }
        NSUInteger audioTracks = [audioAsset tracksWithMediaType:AVMediaTypeAudio].count;
        XTLog(@"audio playlist tracks=%lu duration=%.2f",
              (unsigned long)audioTracks, CMTimeGetSeconds(audioAsset.duration));
        if (audioTracks) return audioAsset;
        if (!audioRenditionError) audioRenditionError = XTError(@"قائمة الصوت لا تحتوي على مسار صوتي.");
        lastError = XTError(@"قائمة الصوت لا تحتوي على مسار صوتي.");
    }

    if (error) *error = audioRenditionError ?: lastError ?: XTError(@"لم أجد مساراً صوتياً لهذا الفيديو. قد يكون صامتاً أو محمياً.");
    return nil;
}

static NSString *XTExportAudioToM4A(AVAsset *asset,
                                    NSString *directory,
                                    BOOL (^isCancelled)(void),
                                    NSError **error) {
    if (!asset) {
        if (error) *error = XTError(@"لا يوجد فيديو.");
        return nil;
    }
    NSArray<NSDictionary *> *attempts = @[
        @{@"preset": AVAssetExportPresetAppleM4A,
          @"file": @"audio-export.m4a",
          @"type": AVFileTypeAppleM4A},
        @{@"preset": AVAssetExportPresetPassthrough,
          @"file": @"audio-export.mp4",
          @"type": AVFileTypeMPEG4}
    ];
    NSError *lastError = nil;
    for (NSDictionary *attempt in attempts) {
        if (isCancelled && isCancelled()) {
            if (error) *error = XTError(@"تم الإلغاء.");
            return nil;
        }
        NSString *path = [directory stringByAppendingPathComponent:attempt[@"file"]];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        XTLog(@"export attempt: %@", attempt[@"preset"]);
        AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset
                                                                       presetName:attempt[@"preset"]];
        if (!session) {
            lastError = XTError(@"تعذر إعداد تصدير الصوت.");
            continue;
        }
        session.outputURL = [NSURL fileURLWithPath:path];
        session.outputFileType = attempt[@"type"];
        session.shouldOptimizeForNetworkUse = YES;

        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        [session exportAsynchronouslyWithCompletionHandler:^{
            dispatch_semaphore_signal(semaphore);
        }];

        CFAbsoluteTime startedAt = CFAbsoluteTimeGetCurrent();
        while (YES) {
            if (isCancelled && isCancelled()) {
                [session cancelExport];
                if (error) *error = XTError(@"تم الإلغاء.");
                return nil;
            }
            long result = dispatch_semaphore_wait(semaphore,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)));
            if (result == 0) break;
            double progress = session.progress;
            if (progress > 0.01) {
                XTStatus([NSString stringWithFormat:@"تصدير %d%%", (int)(progress * 100)]);
            }
            if (CFAbsoluteTimeGetCurrent() - startedAt > XTExtractTimeout) {
                [session cancelExport];
                lastError = XTError(@"انتهت مهلة تصدير الصوت.");
                break;
            }
        }
        if (session.status == AVAssetExportSessionStatusCompleted) return path;
        if (!lastError || session.status != AVAssetExportSessionStatusCancelled) {
            lastError = session.error ?: XTError(@"تعذر تصدير الصوت.");
        }
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    if (error) *error = lastError ?: XTError(@"تعذر تصدير الصوت.");
    return nil;
}

static BOOL XTIsHLSAsset(AVAsset *asset) {
    if (![asset isKindOfClass:AVURLAsset.class]) return NO;
    NSString *url = ((AVURLAsset *)asset).URL.absoluteString.lowercaseString;
    return url.length > 0 && [url containsString:@".m3u8"];
}

static AVAssetTrack *XTItemAudioTrack(AVPlayerItem *item) {
    for (AVPlayerItemTrack *track in item.tracks) {
        if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) return track.assetTrack;
    }
    return nil;
}

static void XTProcessAsset(AVAsset *asset,
                           AVPlayerItem *item,
                           NSString *cacheKey,
                           int generation,
                           NSString *videoContext) {
    BOOL (^isCancelled)(void) = ^BOOL{
        return gCancelRequested.load() || gGeneration.load() != generation;
    };
    NSString *tempDirectory = XTMakeTempDirectory();
    NSError *error = nil;

    if (!XTLoadAssetKeys(asset, @[@"duration", @"tracks"], isCancelled, &error)) {
        XTFinishFailure(error ?: XTError(@"تعذر تحميل الفيديو."), generation, tempDirectory);
        return;
    }
    if (isCancelled()) {
        XTFinishFailure(XTError(@"تم الإلغاء."), generation, tempDirectory);
        return;
    }

    double duration = CMTimeGetSeconds(asset.duration);
    if (!isfinite(duration) || duration <= 0.01) {
        XTFinishFailure(XTError(@"البث المباشر أو المدة غير المعروفة غير مدعوم."), generation, tempDirectory);
        return;
    }

    XTLog(@"asset loaded: class=%@ url=%@ duration=%.2f audioTracks=%lu",
          NSStringFromClass(asset.class),
          [asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)asset).URL : nil,
          duration,
          (unsigned long)[asset tracksWithMediaType:AVMediaTypeAudio].count);

    AVAsset *resolvedAudioAsset = nil;
    AVAsset *extractionAsset = asset;
    BOOL hasDirectAudio = [asset tracksWithMediaType:AVMediaTypeAudio].count > 0;
    NSError *audioResolveError = nil;
    NSError *exportError = nil;

    void (^extractProgress)(double) = ^(double fraction) {
        XTMain(^{
            if (gGeneration.load() == generation && gState == XTStateExtracting) {
                XTStatus([NSString stringWithFormat:@"استخراج %d%%", (int)(fraction * 100)]);
            }
        });
    };

    NSArray<XTChunk *> *chunks = nil;
    NSError *itemTrackError = nil;
    AVAssetTrack *itemAudioTrack = XTItemAudioTrack(item);
    if (itemAudioTrack) {
        AVAsset *trackAsset = itemAudioTrack.asset;
        XTLog(@"item audio track=%@ asset=%@ audioTracks=%lu url=%@",
              itemAudioTrack,
              NSStringFromClass(trackAsset.class),
              (unsigned long)[trackAsset tracksWithMediaType:AVMediaTypeAudio].count,
              [trackAsset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)trackAsset).URL : nil);
        XTLog(@"trying the player's own audio track: %@", itemAudioTrack);
        XTMain(^{
            if (gGeneration.load() == generation) {
                gState = XTStateExtracting;
                XTStatus(@"استخراج الصوت...");
            }
        });
        chunks = XTExtractAudioChunks(asset, itemAudioTrack, tempDirectory, &itemTrackError,
                                      isCancelled, extractProgress);
        if (chunks) XTLog(@"extracted audio from the player's own track");
        else XTLog(@"player audio track extraction failed: %@", itemTrackError.localizedDescription);
    }

    if (!chunks && !hasDirectAudio) {
        XTLog(@"asset has no exposed audio track; trying a separate HLS audio rendition");
        XTMain(^{
            if (gGeneration.load() == generation) {
                gState = XTStateExtracting;
                XTStatus(@"بحث عن الصوت...");
            }
        });
        resolvedAudioAsset = XTResolveAudioAsset(asset, item, tempDirectory, isCancelled, &audioResolveError);
        if (resolvedAudioAsset) extractionAsset = resolvedAudioAsset;
    }

    if (!chunks) {
        XTMain(^{
            if (gGeneration.load() == generation) {
                gState = XTStateExtracting;
                if (resolvedAudioAsset) XTStatus(@"استخراج (صوت منفصل)...");
            }
        });
    }

    BOOL hls = XTIsHLSAsset(asset) || (resolvedAudioAsset && XTIsHLSAsset(resolvedAudioAsset));
    XTLog(@"asset is HLS: %d (directAudio=%d resolvedAudio=%d)", hls, hasDirectAudio, resolvedAudioAsset != nil);

    if (!chunks && (hasDirectAudio || resolvedAudioAsset)) {
        BOOL resolvedHasAudio = resolvedAudioAsset &&
            [resolvedAudioAsset tracksWithMediaType:AVMediaTypeAudio].count > 0;
        if (!hls || resolvedHasAudio) {
            chunks = XTExtractAudioChunks(extractionAsset, nil, tempDirectory, &error,
                                          isCancelled, extractProgress);
        }
    }
    if (!chunks && !isCancelled() && !hls && hasDirectAudio && !resolvedAudioAsset) {
        XTLog(@"direct audio extraction failed (%@); trying a separate HLS audio rendition",
              error.localizedDescription);
        XTStatus(@"بحث عن الصوت...");
        NSError *fallbackResolveError = nil;
        resolvedAudioAsset = XTResolveAudioAsset(asset, item, tempDirectory, isCancelled, &fallbackResolveError);
        if (resolvedAudioAsset) {
            extractionAsset = resolvedAudioAsset;
            hls = hls || XTIsHLSAsset(resolvedAudioAsset);
            if (!hls) {
                XTStatus(@"استخراج (صوت منفصل)...");
                chunks = XTExtractAudioChunks(extractionAsset, nil, tempDirectory, &error,
                                              isCancelled, extractProgress);
            }
        }
    }
    if (!chunks && !isCancelled()) {
        AVAsset *exportAsset = resolvedAudioAsset ?: asset;
        XTLog(@"trying AVAssetExportSession for audio (%@)", NSStringFromClass(exportAsset.class));
        XTStatus(@"تصدير الصوت...");
        NSString *m4aPath = XTExportAudioToM4A(exportAsset, tempDirectory, isCancelled, &exportError);
        if (m4aPath) {
            AVURLAsset *localAsset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:m4aPath] options:nil];
            NSError *localError = nil;
            if (XTLoadAssetKeys(localAsset, @[@"duration", @"tracks"], isCancelled, &localError)) {
                chunks = XTExtractAudioChunks(localAsset, nil, tempDirectory, &error,
                                              isCancelled, extractProgress);
            } else {
                error = localError;
            }
        } else if (exportError) {
            error = exportError;
        }
    }
    if (!chunks) {
        NSMutableString *details = [NSMutableString string];
        [details appendFormat:@"HLS: %@\n", hls ? @"نعم" : @"لا"];
        [details appendFormat:@"مسارات الصوت: %lu\n",
            (unsigned long)[asset tracksWithMediaType:AVMediaTypeAudio].count];
        [details appendFormat:@"محمي: %@\n", asset.hasProtectedContent ? @"نعم" : @"لا"];
        [details appendFormat:@"مسار منفصل: %@\n", resolvedAudioAsset ? @"نعم" : @"لا"];
        NSInteger itemAudioTracks = 0;
        for (AVPlayerItemTrack *track in item.tracks) {
            if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) itemAudioTracks++;
        }
        [details appendFormat:@"مسارات العنصر: %ld\n", (long)itemAudioTracks];
        NSString *itemTrackMessage = itemTrackError.localizedDescription;
        if (itemTrackMessage.length) [details appendFormat:@"مسار العنصر: %@\n", itemTrackMessage];
        if ([asset isKindOfClass:AVURLAsset.class]) {
            NSURL *sourceURL = ((AVURLAsset *)asset).URL;
            NSString *fullURL = sourceURL.absoluteString ?: @"";
            if (fullURL.length > 220) fullURL = [[fullURL substringToIndex:220] stringByAppendingString:@"..."];
            [details appendFormat:@"المصدر: %@\n", fullURL];
        }
        NSString *resolveMessage = audioResolveError.localizedDescription;
        if (resolveMessage.length) [details appendFormat:@"سبب: %@\n", resolveMessage];
        NSString *exportMessage = exportError.localizedDescription;
        if (exportMessage.length) [details appendFormat:@"تصدير: %@\n", exportMessage];
        NSString *genericMessage = error.localizedDescription;
        if (genericMessage.length && error != audioResolveError && error != exportError) {
            [details appendFormat:@"خطأ: %@\n", genericMessage];
        }
        NSString *message = [NSString stringWithFormat:@"لم أستطع قراءة صوت هذا الفيديو.\n%@", details];
        XTFinishFailure(XTError(message), generation, tempDirectory);
        return;
    }

    NSMutableArray<NSDictionary *> *allSegments = [NSMutableArray array];
    NSInteger failedChunks = 0;

    for (NSUInteger i = 0; i < chunks.count; i++) {
        if (isCancelled()) {
            XTFinishFailure(XTError(@"تم الإلغاء."), generation, tempDirectory);
            return;
        }
        XTChunk *chunk = chunks[i];
        XTMain(^{
            if (gGeneration.load() == generation) {
                gState = XTStateTranscribing;
                XTStatus([NSString stringWithFormat:@"استماع %lu/%lu",
                          (unsigned long)(i + 1), (unsigned long)chunks.count]);
            }
        });

        NSError *chunkError = nil;
        NSArray<NSDictionary *> *segments = XTTranscribeChunk(chunk.path, chunk.duration, videoContext, isCancelled, &chunkError);
        if (!segments) {
            [[NSFileManager defaultManager] removeItemAtPath:chunk.path error:nil];
            if (isCancelled()) {
                XTFinishFailure(XTError(@"تم الإلغاء."), generation, tempDirectory);
                return;
            }
            failedChunks++;
            XTLog(@"chunk %lu transcription failed: %@", (unsigned long)i, chunkError.localizedDescription);
            if (chunkError && [chunkError.localizedDescription containsString:@"مفتاح Groq"]) {
                XTFinishFailure(chunkError, generation, tempDirectory);
                return;
            }
            continue;
        }

        NSData *wavData = [NSData dataWithContentsOfFile:chunk.path
                                                 options:NSDataReadingMappedIfSafe
                                                   error:nil];
        NSData *pcm = wavData.length > 44
            ? [wavData subdataWithRange:NSMakeRange(44, wavData.length - 44)]
            : nil;

        for (NSDictionary *segment in segments) {
            double localStart = [segment[@"start"] doubleValue];
            double localEnd = [segment[@"end"] doubleValue];
            double start = localStart + chunk.start;
            double end = localEnd + chunk.start;
            if (!isfinite(start) || !isfinite(end)) continue;
            if (end <= start) end = start + 0.2;
            start = MAX(0.0, start);
            end = MIN(duration, end);
            if (end <= start) continue;
            NSDictionary *voice = pcm ? XTVoiceFeature(pcm, localStart, localEnd) : nil;
            [allSegments addObject:@{
                @"s": @(start),
                @"e": @(end),
                @"t": segment[@"text"] ?: @"",
                @"voice": voice ?: @{}
            }];
        }
        [[NSFileManager defaultManager] removeItemAtPath:chunk.path error:nil];
    }

    if (!allSegments.count) {
        NSString *message = failedChunks > 0 ? @"تعذر استماع الفيديو." : @"لم يُعثر على كلام في الفيديو.";
        XTFinishFailure(XTError(message), generation, tempDirectory);
        return;
    }

    [allSegments sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double startA = [a[@"s"] doubleValue];
        double startB = [b[@"s"] doubleValue];
        if (startA < startB) return NSOrderedAscending;
        if (startA > startB) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    if (XTEnableSpeakersValue()) {
        XTAssignSpeakersFromVoice(allSegments);
    } else {
        for (NSUInteger i = 0; i < allSegments.count; i++) {
            NSMutableDictionary *updated = [allSegments[i] mutableCopy];
            updated[@"sp"] = @0;
            allSegments[i] = updated;
        }
    }

    NSMutableArray<NSDictionary *> *mergedSegments = [NSMutableArray array];
    for (NSDictionary *segment in allSegments) {
        NSDictionary *last = mergedSegments.lastObject;
        if (last) {
            double gap = [segment[@"s"] doubleValue] - [last[@"e"] doubleValue];
            double combined = [segment[@"e"] doubleValue] - [last[@"s"] doubleValue];
            NSString *lastText = last[@"t"] ?: @"";
            NSString *nextText = segment[@"t"] ?: @"";
            NSInteger lastSpeaker = [last[@"sp"] integerValue];
            NSInteger nextSpeaker = [segment[@"sp"] integerValue];
            if (lastSpeaker == nextSpeaker && gap <= 0.5 && combined <= 8.0 &&
                lastText.length + nextText.length <= 160) {
                mergedSegments[mergedSegments.count - 1] = @{
                    @"s": last[@"s"],
                    @"e": segment[@"e"],
                    @"t": [lastText stringByAppendingFormat:@" %@", nextText],
                    @"sp": last[@"sp"] ?: @0,
                    @"g": last[@"g"] ?: @"unknown"
                };
                continue;
            }
        }
        [mergedSegments addObject:segment];
    }
    XTLog(@"merged subtitles %lu -> %lu", (unsigned long)allSegments.count,
          (unsigned long)mergedSegments.count);
    allSegments = mergedSegments;

    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:allSegments.count];
    NSMutableArray<NSNumber *> *speakerIDs = [NSMutableArray arrayWithCapacity:allSegments.count];
    NSMutableArray<NSString *> *genders = [NSMutableArray arrayWithCapacity:allSegments.count];
    for (NSDictionary *segment in allSegments) {
        [texts addObject:segment[@"t"] ?: @""];
        [speakerIDs addObject:segment[@"sp"] ?: @0];
        [genders addObject:segment[@"g"] ?: @"unknown"];
    }

    XTMain(^{
        if (gGeneration.load() == generation) gState = XTStateTranslating;
    });
    NSInteger translationFailures = 0;
    NSError *translationError = nil;
    NSArray<NSString *> *translated = XTTranslateTexts(texts, speakerIDs, genders, videoContext, isCancelled, ^(NSInteger current, NSInteger total) {
        XTMain(^{
            if (gGeneration.load() == generation) {
                XTStatus([NSString stringWithFormat:@"ترجمة %ld/%ld", (long)current, (long)total]);
            }
        });
    }, &translationFailures, &translationError);

    if (!translated) {
        XTFinishFailure(translationError ?: XTError(@"تعذرت الترجمة."), generation, tempDirectory);
        return;
    }

    NSMutableArray<NSDictionary *> *subs = [NSMutableArray arrayWithCapacity:allSegments.count];
    for (NSUInteger i = 0; i < allSegments.count; i++) {
        NSDictionary *segment = allSegments[i];
        NSString *text = i < translated.count ? translated[i] : segment[@"t"];
        if (![text isKindOfClass:NSString.class] || !text.length) text = segment[@"t"];
        [subs addObject:@{
            @"s": segment[@"s"],
            @"e": segment[@"e"],
            @"sp": segment[@"sp"] ?: @0,
            @"t": text ?: @""
        }];
    }

    NSMutableArray<NSDictionary *> *displaySubs = [NSMutableArray arrayWithCapacity:subs.count];
    for (NSDictionary *sub in subs) {
        NSDictionary *last = displaySubs.lastObject;
        if (last) {
            NSArray *lastLines = last[@"lines"];
            NSInteger lastSpeaker = [last[@"sp"] integerValue];
            NSInteger speaker = [sub[@"sp"] integerValue];
            if ([lastLines isKindOfClass:NSArray.class] && lastLines.count == 1 && lastSpeaker != speaker) {
                double gap = [sub[@"s"] doubleValue] - [last[@"e"] doubleValue];
                double combined = [sub[@"e"] doubleValue] - [last[@"s"] doubleValue];
                NSString *lastText = lastLines.firstObject[@"t"] ?: @"";
                NSString *nextText = sub[@"t"] ?: @"";
                if (gap <= 0.6 && combined <= 7.0 && lastText.length + nextText.length <= 100) {
                    displaySubs[displaySubs.count - 1] = @{
                        @"s": last[@"s"],
                        @"e": sub[@"e"],
                        @"sp": last[@"sp"],
                        @"lines": @[
                            @{@"sp": last[@"sp"], @"t": lastText},
                            @{@"sp": sub[@"sp"], @"t": nextText}
                        ]
                    };
                    continue;
                }
            }
        }
        [displaySubs addObject:@{
            @"s": sub[@"s"],
            @"e": sub[@"e"],
            @"sp": sub[@"sp"] ?: @0,
            @"lines": @[@{@"sp": sub[@"sp"] ?: @0, @"t": sub[@"t"] ?: @""}]
        }];
    }
    XTLog(@"display cues %lu -> %lu", (unsigned long)subs.count, (unsigned long)displaySubs.count);

    if (cacheKey.length && failedChunks == 0 && translationFailures == 0) {
        XTCacheSave(cacheKey, @{
            @"v": XTCacheVersion,
            @"subs": displaySubs,
            @"failedChunks": @(failedChunks),
            @"translationFailures": @(translationFailures)
        });
    }

    XTFinishSuccess(displaySubs, cacheKey, item, generation, translationFailures, failedChunks, tempDirectory);
}

@protocol XTTextProviding <NSObject>
- (NSString *)text;
@end

static void XTCollectVisibleTexts(UIView *view, NSMutableArray<NSString *> *out) {
    if (!view || view.hidden || view.alpha < 0.01) return;
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length) [out addObject:text];
    } else if ([view isKindOfClass:UITextView.class]) {
        NSString *text = ((UITextView *)view).text;
        if (text.length) [out addObject:text];
    } else if ([view isKindOfClass:UITextField.class]) {
        NSString *text = ((UITextField *)view).text;
        if (text.length) [out addObject:text];
    } else if ([view respondsToSelector:@selector(text)]) {
        NSString *text = [(id<XTTextProviding>)view text];
        if ([text isKindOfClass:NSString.class] && text.length) [out addObject:text];
    }
    for (UIView *subview in view.subviews) XTCollectVisibleTexts(subview, out);
}

static NSString *XTVideoContextText(UIWindow *window) {
    if (!window) return @"";
    NSMutableArray<NSString *> *raw = [NSMutableArray array];
    XTCollectVisibleTexts(window, raw);

    NSArray<NSString *> *ignored = @[
        @"ترجم", @"متابع", @"متابعة", @"إعجاب", @"أعجبني", @"رد", @"إعادة", @"مشاركة",
        @"نسخ", @"إغلاق", @"تأخير الترجمة", @"فصل المتحدثين", @"مسح الكاش",
        @"اختبار المفتاح", @"تعيين / تغيير مفتاح Groq", @"إعادة تعيين موضع الزر",
        @"إلغاء العملية", @"لاحقاً", @"تعديل المفتاح", @"تحقق...", @"تجهيز...",
        @"استماع", @"ترجمة", @"تحسين", @"تحديد المتحدثين..."
    ];
    NSMutableArray<NSString *> *filtered = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *subtitle = gLabel.text ?: @"";
    NSString *buttonTitle = gStatusLabel.text ?: @"";

    for (NSString *text in raw) {
        NSString *trimmed = XTTrim(text);
        if (trimmed.length < 12) continue;
        if ([trimmed isEqualToString:subtitle] || [trimmed isEqualToString:buttonTitle]) continue;
        if ([ignored containsObject:trimmed]) continue;
        if ([trimmed rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location == NSNotFound) continue;
        if ([trimmed hasPrefix:@"http"]) continue;
        if ([seen containsObject:trimmed]) continue;
        [seen addObject:trimmed];
        [filtered addObject:trimmed];
        if (filtered.count >= 20) break;
    }

    [filtered sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if (a.length == b.length) return NSOrderedSame;
        return a.length > b.length ? NSOrderedAscending : NSOrderedDescending;
    }];
    NSString *context = [filtered componentsJoinedByString:@"\n"];
    if (context.length > 800) context = [context substringToIndex:800];
    return context;
}

static void XTStartTranslation(void) {
    XTMain(^{
        if (gState != XTStateIdle) return;

        NSString *key = XTKeychainGet();
        if (!key.length) {
            XTAlert(@"XTranslate", @"أدخل مفتاح Groq أولاً لبدء الترجمة.", @[
                [UIAlertAction actionWithTitle:@"تعيين المفتاح" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                    XTShowKeyAlert();
                }],
                [UIAlertAction actionWithTitle:@"إلغاء" style:UIAlertActionStyleCancel handler:nil]
            ]);
            return;
        }

        XTPlayerHit *hit = XTFindPlayer();
        if (!hit || !hit.player.currentItem) {
            XTAlert(@"XTranslate", @"لم أجد فيديو يعمل الآن. شغّل الفيديو ثم أعد المحاولة.", nil);
            return;
        }
        AVPlayerItem *item = hit.player.currentItem;
        AVAsset *asset = item.asset;
        if (!asset) {
            XTAlert(@"XTranslate", @"تعذر الوصول إلى الفيديو.", nil);
            return;
        }

        XTLog(@"start: item=%@ asset=%@ url=%@ audioTracks=%lu",
              NSStringFromClass(item.class),
              NSStringFromClass(asset.class),
              [asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)asset).URL : nil,
              (unsigned long)[asset tracksWithMediaType:AVMediaTypeAudio].count);

        gHit = hit;
        gItem = item;
        XTEnsureOverlay();

        NSString *videoContext = XTVideoContextText(hit.window ?: gHostWindow);
        XTLog(@"video context length=%lu", (unsigned long)videoContext.length);

        NSString *cacheKey = nil;
        if ([asset isKindOfClass:AVURLAsset.class]) {
            NSURL *url = ((AVURLAsset *)asset).URL;
            if (url) {
                NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
                components.query = nil;
                components.fragment = nil;
                NSString *stableURL = components.URL.absoluteString ?: url.absoluteString;
                double duration = CMTimeGetSeconds(asset.duration);
                if (isfinite(duration) && duration > 0) {
                    cacheKey = XTSHA256([NSString stringWithFormat:@"%@|%.2f|%@|%d|%@",
                                         stableURL, duration, XTCacheVersion,
                                         XTEnableSpeakersValue() ? 1 : 0,
                                         XTSHA256(videoContext ?: @"")]);
                }
            }
        }

        if (cacheKey.length) {
            NSDictionary *cached = XTCacheLoad(cacheKey);
            NSArray *cachedSubs = cached[@"subs"];
            if (cachedSubs.count) {
                gSubs = cachedSubs;
                gState = XTStateIdle;
                [gSpinner stopAnimating];
                XTStatus(@"ترجم");
                XTLog(@"loaded %lu subtitles from cache", (unsigned long)cachedSubs.count);
                return;
            }
        }

        XTCleanTempDirectory();
        gCancelRequested.store(false);
        gGeneration.fetch_add(1);
        int generation = gGeneration.load();
        gState = XTStatePreparing;
        gSubs = nil;
        [gLabel setHidden:YES];
        [gSpinner startAnimating];
        XTStatus(@"تجهيز...");

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            XTProcessAsset(asset, item, cacheKey, generation, videoContext);
        });
    });
}

static void XTCancelWork(void) {
    XTMain(^{
        if (gState == XTStateIdle) return;
        gCancelRequested.store(true);
        gGeneration.fetch_add(1);
        gState = XTStateIdle;
        [gSpinner stopAnimating];
        XTStatus(@"ترجم");
        gSubs = nil;
        [gLabel setHidden:YES];
        XTLog(@"work cancelled");
    });
}

@implementation XTController

+ (instancetype)shared {
    static XTController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [XTController new]; });
    return controller;
}

- (void)start {
    XTMain(^{
        XTLog(@"overlay starting");
        XTMigrateLegacyKey();
        XTCreateOverlayIfNeeded();
        XTEnsureOverlay();
        if (!gTimer) {
            gTimer = [NSTimer timerWithTimeInterval:0.1
                                             target:self
                                           selector:@selector(tick)
                                           userInfo:nil
                                            repeats:YES];
            [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
        }
    });
}

- (void)onTap {
    XTStartTranslation();
}

- (void)onPan:(UIPanGestureRecognizer *)pan {
    if (!gButton) return;
    UIView *container = gButton.superview;
    if (!container) {
        gDragging = NO;
        return;
    }
    if (pan.state == UIGestureRecognizerStateBegan) {
        gDragging = YES;
        [pan setTranslation:CGPointZero inView:container];
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [pan translationInView:container];
        UIWindow *window = gButton.window ?: gHostWindow;
        CGPoint center = CGPointMake(gButton.center.x + translation.x,
                                     gButton.center.y + translation.y);
        if (window) {
            CGRect videoRect = gHit ? XTVideoRectInWindow(window) : CGRectNull;
            if (!CGRectIsNull(videoRect)) {
                gButton.center = XTClampCenterToRect(center, videoRect, gButton.bounds.size, window);
            } else {
                gButton.center = XTClampCenter(center, window, gButton.bounds.size);
            }
        }
        [pan setTranslation:CGPointZero inView:container];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        gDragging = NO;
        UIWindow *window = gButton.window ?: gHostWindow;
        CGRect videoRect = (window && gHit) ? XTVideoRectInWindow(window) : CGRectNull;
        if (!CGRectIsNull(videoRect) && videoRect.size.width > 1 && videoRect.size.height > 1) {
            CGFloat relativeX = (gButton.center.x - CGRectGetMinX(videoRect)) / CGRectGetWidth(videoRect);
            CGFloat relativeY = (gButton.center.y - CGRectGetMinY(videoRect)) / CGRectGetHeight(videoRect);
            relativeX = MAX(0.0, MIN(1.0, relativeX));
            relativeY = MAX(0.0, MIN(1.0, relativeY));
            [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%.4f,%.4f", relativeX, relativeY]
                                                   forKey:XTButtonRelativeDefaults];
            [NSUserDefaults.standardUserDefaults removeObjectForKey:XTButtonCenterDefaults];
        } else {
            [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(gButton.center)
                                                   forKey:XTButtonCenterDefaults];
        }
    }
}

- (void)onLongPress:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) XTShowMenu();
}

- (void)layoutLabel {
    if (!gHit || !gHostWindow || gLabel.hidden) return;
    CGRect videoRect = XTVideoRectInWindow(gHostWindow);
    if (CGRectIsNull(videoRect)) videoRect = gHostWindow.bounds;

    CGFloat maxWidth = MIN(videoRect.size.width - 20, gHostWindow.bounds.size.width * 0.88);
    if (maxWidth > 560) maxWidth = 560;
    if (maxWidth < 120) maxWidth = 120;
    CGSize fit = [gLabel sizeThatFits:CGSizeMake(maxWidth, CGFLOAT_MAX)];

    UIEdgeInsets safe = gHostWindow.safeAreaInsets;
    CGFloat x = CGRectGetMidX(videoRect) - fit.width / 2.0;
    CGFloat y = CGRectGetMaxY(videoRect) - fit.height - 14;
    CGFloat minX = safe.left + 8;
    CGFloat maxX = gHostWindow.bounds.size.width - safe.right - fit.width - 8;
    CGFloat minY = safe.top + 8;
    CGFloat maxY = gHostWindow.bounds.size.height - safe.bottom - fit.height - 8;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    x = MAX(minX, MIN(x, maxX));
    y = MAX(minY, MIN(y, maxY));
    gLabel.frame = CGRectMake(x, y, fit.width, fit.height);
}

- (void)tick {
    gTickCount++;
    if (gTickCount % 5 == 0) {
        XTPlayerHit *hit = XTFindPlayer();
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL currentVisible = gHit && XTHitVisible(gHit);
        BOOL currentFull = currentVisible && gHit.fullScreen;
        if (!currentFull && gOverlayWasVisible && gOverlayGraceUntil <= 0) {
            gOverlayGraceUntil = now + 1.5;
        }
        BOOL keepDuringGrace = gOverlayWasVisible && gOverlayGraceUntil > now && gSubs.count > 0;

        if (hit) {
            AVPlayerItem *currentItem = hit.player.currentItem;
            BOOL hitVisible = XTHitVisible(hit);
            if (gHit && XTSameVideo(gHit, hit)) {
                // Keep the current video through small swipes and transient re-layouts.
                gHit = hit;
                gCandidateHit = nil;
                gCandidateSince = 0;
            } else if (currentFull) {
                if (hit.fullScreen && hitVisible) {
                    if (gCandidateHit && XTSameVideo(gCandidateHit, hit)) {
                        if (now - gCandidateSince >= 0.9) {
                            gHit = hit;
                            gItem = currentItem;
                            gSubs = nil;
                            gLabel.hidden = YES;
                            gCandidateHit = nil;
                            gCandidateSince = 0;
                            XTLog(@"switched video after settling");
                        }
                    } else {
                        gCandidateHit = hit;
                        gCandidateSince = now;
                    }
                } else {
                    gCandidateHit = nil;
                    gCandidateSince = 0;
                }
            } else if (hit.fullScreen && hitVisible) {
                gHit = hit;
                gItem = currentItem;
                gSubs = nil;
                gLabel.hidden = YES;
                gCandidateHit = nil;
                gCandidateSince = 0;
                AVAsset *asset = currentItem.asset;
                XTLog(@"selected player layer=%@ window=%@ level=%.0f rate=%.2f presented=%d full=%d ratio=%.2f itemStatus=%ld asset=%@ url=%@ audioTracks=%lu protected=%d",
                      NSStringFromClass(hit.layer.class),
                      NSStringFromClass(hit.window.class),
                      hit.window.windowLevel,
                      hit.player.rate,
                      hit.inPresented,
                      hit.fullScreen,
                      hit.visibleRatio,
                      (long)currentItem.status,
                      NSStringFromClass(asset.class),
                      [asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)asset).URL : nil,
                      (unsigned long)[asset tracksWithMediaType:AVMediaTypeAudio].count,
                      asset.hasProtectedContent);
            } else if (!keepDuringGrace) {
                gHit = hit;
                gItem = currentItem;
                gSubs = nil;
                gLabel.hidden = YES;
                gCandidateHit = nil;
                gCandidateSince = 0;
            }
        } else {
            gCandidateHit = nil;
            gCandidateSince = 0;
            if (!currentFull && !keepDuringGrace) {
                if (gHit) XTLog(@"no visible player; clearing overlay");
                gHit = nil;
                gItem = nil;
                gSubs = nil;
                gLabel.hidden = YES;
            }
        }
    }
    if (gTickCount % 2 == 0) XTEnsureOverlay();

    if (!gSubs.count || !gHit || !gItem || gHit.player.currentItem != gItem) {
        gLabel.hidden = YES;
        return;
    }

    double now = CMTimeGetSeconds(gHit.player.currentTime) - XTSubtitleDelayValue();
    if (!isfinite(now)) {
        gLabel.hidden = YES;
        return;
    }
    if (now < 0) now = 0;

    NSDictionary *matched = nil;
    NSUInteger low = 0;
    NSUInteger high = gSubs.count;
    while (low < high) {
        NSUInteger mid = low + (high - low) / 2;
        NSDictionary *sub = gSubs[mid];
        double start = [sub[@"s"] doubleValue];
        double end = [sub[@"e"] doubleValue];
        if (now < start) {
            high = mid;
        } else if (now > end) {
            low = mid + 1;
        } else {
            matched = sub;
            break;
        }
    }

    if (!matched) {
        gLabel.hidden = YES;
        return;
    }

    NSArray *lines = matched[@"lines"];
    BOOL multiple = [lines isKindOfClass:NSArray.class] && lines.count > 1;
    NSString *plain = nil;
    if ([lines isKindOfClass:NSArray.class] && lines.count) {
        NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:lines.count];
        for (NSDictionary *line in lines) {
            NSString *lineText = line[@"t"] ?: @"";
            [parts addObject:multiple ? [@"- " stringByAppendingString:lineText] : lineText];
        }
        plain = [parts componentsJoinedByString:@"\n"];
    } else {
        plain = matched[@"t"];
    }

    if (![plain isKindOfClass:NSString.class] || !plain.length) {
        gLabel.hidden = YES;
        return;
    }

    if (![gLabel.text isEqualToString:plain]) {
        CGRect videoRect = XTVideoRectInWindow(gHostWindow);
        CGFloat videoHeight = CGRectIsNull(videoRect) ? gHostWindow.bounds.size.height : videoRect.size.height;
        CGFloat fontSize = videoHeight > 500 ? 16 : (videoHeight > 300 ? 15 : 14);
        UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightMedium];
        gLabel.font = font;

        if ([lines isKindOfClass:NSArray.class] && lines.count) {
            NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
            paragraph.alignment = NSTextAlignmentCenter;
            paragraph.lineBreakMode = NSLineBreakByWordWrapping;
            NSMutableAttributedString *attributed = [[NSMutableAttributedString alloc] init];
            for (NSUInteger i = 0; i < lines.count; i++) {
                NSDictionary *line = lines[i];
                NSString *lineText = line[@"t"] ?: @"";
                if (multiple) lineText = [@"- " stringByAppendingString:lineText];
                UIColor *color = XTSpeakerColor([line[@"sp"] integerValue]);
                NSAttributedString *part = [[NSAttributedString alloc] initWithString:lineText
                    attributes:@{
                        NSFontAttributeName: font,
                        NSForegroundColorAttributeName: color,
                        NSParagraphStyleAttributeName: paragraph
                    }];
                [attributed appendAttributedString:part];
                if (i + 1 < lines.count) {
                    [attributed appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                        attributes:@{
                            NSFontAttributeName: font,
                            NSParagraphStyleAttributeName: paragraph
                        }]];
                }
            }
            gLabel.attributedText = attributed;
        } else {
            gLabel.text = plain;
            gLabel.textColor = XTSpeakerColor([matched[@"sp"] integerValue]);
        }
    }
    gLabel.hidden = NO;
    [self layoutLabel];
}

@end

%ctor {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[XTController shared] start];
    });
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                     object:nil
                                                      queue:NSOperationQueue.mainQueue
                                                 usingBlock:^(NSNotification *note) {
        [[XTController shared] start];
    }];
}
