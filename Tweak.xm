#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

static UIButton *gButton;
static UILabel *gLabel;
static NSArray *gSubs;
static __weak AVPlayerItem *gItem;
static BOOL gBusy;

static UIWindow *XTWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows)
            if (w.isKeyWindow) return w;
    }
    return nil;
}

static void XTFind(CALayer *layer, AVPlayer **best, CGFloat *score) {
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayer *p = ((AVPlayerLayer *)layer).player;
        CGFloat s = layer.bounds.size.width * layer.bounds.size.height;
        if (p.rate > 0) s += 10000000;
        if (p.currentItem && s > *score) { *score = s; *best = p; }
    }
    for (CALayer *sub in layer.sublayers) XTFind(sub, best, score);
}

static AVPlayer *XTPlayer(void) {
    AVPlayer *p = nil;
    CGFloat score = -1;
    UIWindow *w = XTWindow();
    if (w) XTFind(w.layer, &p, &score);
    return p;
}

static void XTStatus(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gButton setTitle:text forState:UIControlStateNormal];
    });
}

static void XTAlert(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = XTWindow().rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"XTranslate" message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}

static NSData *XTSend(NSURLRequest *req, NSString **err) {
    __block NSData *out = nil;
    __block NSString *problem = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger code = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (e) problem = e.localizedDescription;
        else if (code >= 300) problem = [NSString stringWithFormat:@"HTTP %ld: %@", (long)code, [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]];
        else out = d;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (problem && err) *err = problem;
    return out;
}

static NSString *XTQuoted(NSString *line) {
    NSRange a = [line rangeOfString:@"URI=\""];
    if (a.location == NSNotFound) return nil;
    NSString *rest = [line substringFromIndex:NSMaxRange(a)];
    return [rest componentsSeparatedByString:@"\""].firstObject;
}

static NSData *XTMedia(NSURL *url, NSString **err) {
    NSData *data = XTSend([NSURLRequest requestWithURL:url], err);
    if (!data || ![url.path hasSuffix:@".m3u8"]) return data;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSArray *lines = [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString *l in lines) {
        if ([l hasPrefix:@"#EXT-X-MEDIA:"] && [l containsString:@"TYPE=AUDIO"] && XTQuoted(l))
            return XTMedia([NSURL URLWithString:XTQuoted(l) relativeToURL:url].absoluteURL, err);
    }
    NSMutableData *joined = [NSMutableData data];
    BOOL hasMap = NO;
    for (NSString *l in lines) {
        NSString *part = nil;
        if ([l hasPrefix:@"#EXT-X-MAP:"]) { part = XTQuoted(l); hasMap = YES; }
        else if (l.length && ![l hasPrefix:@"#"] && hasMap) part = l;
        if (!part) continue;
        NSData *chunk = XTSend([NSURLRequest requestWithURL:[NSURL URLWithString:part relativeToURL:url]], err);
        if (!chunk) return nil;
        [joined appendData:chunk];
        if (joined.length > 24 * 1024 * 1024) { *err = @"الفيديو أكبر من الحد"; return nil; }
    }
    if (!joined.length) { *err = @"صيغة HLS غير مدعومة"; return nil; }
    return joined;
}

static NSMutableURLRequest *XTRequest(NSString *path, NSString *type) {
    NSString *key = [NSUserDefaults.standardUserDefaults stringForKey:@"XTGroqKey"];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://api.groq.com/openai/v1/" stringByAppendingString:path]]];
    r.HTTPMethod = @"POST";
    r.timeoutInterval = 120;
    [r setValue:[@"Bearer " stringByAppendingString:key ?: @""] forHTTPHeaderField:@"Authorization"];
    [r setValue:type forHTTPHeaderField:@"Content-Type"];
    return r;
}

static NSArray *XTTranscribe(NSData *media, NSString **err) {
    NSString *b = NSUUID.UUID.UUIDString;
    NSMutableData *body = [NSMutableData data];
    void (^add)(NSString *) = ^(NSString *s) { [body appendData:[s dataUsingEncoding:NSUTF8StringEncoding]]; };
    NSDictionary *fields = @{@"model": @"whisper-large-v3-turbo", @"response_format": @"verbose_json"};
    for (NSString *k in fields)
        add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"%@\"\r\n\r\n%@\r\n", b, k, fields[k]]);
    add([NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.mp4\"\r\nContent-Type: audio/mp4\r\n\r\n", b]);
    [body appendData:media];
    add([NSString stringWithFormat:@"\r\n--%@--\r\n", b]);
    NSMutableURLRequest *r = XTRequest(@"audio/transcriptions", [@"multipart/form-data; boundary=" stringByAppendingString:b]);
    r.HTTPBody = body;
    NSData *d = XTSend(r, err);
    if (!d) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? json[@"segments"] : nil;
}

static NSArray *XTTranslate(NSArray *texts, NSString **err) {
    NSString *input = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:@{@"t": texts} options:0 error:nil] encoding:NSUTF8StringEncoding];
    NSDictionary *payload = @{
        @"model": @"openai/gpt-oss-120b",
        @"response_format": @{@"type": @"json_object"},
        @"messages": @[
            @{@"role": @"system", @"content": @"Translate each string in t to Arabic. Reply only with JSON {\"t\":[...]} with the same number of items and order."},
            @{@"role": @"user", @"content": input}]};
    NSMutableURLRequest *r = XTRequest(@"chat/completions", @"application/json");
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    NSData *d = XTSend(r, err);
    if (!d) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSArray *choices = json[@"choices"];
    NSString *content = [choices.firstObject valueForKeyPath:@"message.content"];
    if (![content isKindOfClass:NSString.class]) return nil;
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:[content dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSArray *out = [result isKindOfClass:NSDictionary.class] ? result[@"t"] : nil;
    return [out isKindOfClass:NSArray.class] ? out : nil;
}

static void XTRun(NSURL *url, AVPlayerItem *item) {
    NSString *err = nil;
    XTStatus(@"تحميل");
    NSData *media = XTMedia(url, &err);
    NSArray *segments = nil;
    if (media && media.length <= 24 * 1024 * 1024) {
        XTStatus(@"استماع");
        segments = XTTranscribe(media, &err);
    }
    NSMutableArray *subs = [NSMutableArray array];
    BOOL failed = NO;
    XTStatus(@"ترجمة");
    for (NSUInteger i = 0; i < segments.count; i += 40) {
        NSArray *batch = [segments subarrayWithRange:NSMakeRange(i, MIN((NSUInteger)40, segments.count - i))];
        NSArray *source = [batch valueForKey:@"text"];
        NSArray *arabic = XTTranslate(source, &err);
        if (arabic.count != source.count) { arabic = source; failed = YES; }
        for (NSUInteger j = 0; j < batch.count; j++)
            [subs addObject:@{@"s": batch[j][@"start"], @"e": batch[j][@"end"], @"t": [arabic[j] description]}];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        gSubs = subs;
        gItem = item;
        gBusy = NO;
        XTStatus(@"ترجم");
        if (!subs.count) XTAlert(err ?: @"لا يوجد كلام أو الملف كبير");
        else if (failed) XTAlert(@"تعذرت ترجمة بعض المقاطع، سيظهر النص الأصلي");
    });
}

@interface XTController : NSObject
@end

@implementation XTController
+ (instancetype)shared {
    static XTController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [XTController new]; });
    return c;
}
- (void)tap {
    if (gBusy) return;
    if (![NSUserDefaults.standardUserDefaults stringForKey:@"XTGroqKey"].length) {
        XTAlert(@"اضغط مطولاً على الزر وضع المفتاح");
        return;
    }
    AVPlayerItem *item = XTPlayer().currentItem;
    if (!item) { XTAlert(@"لم أجد مشغل فيديو"); return; }
    NSURL *url = [item.asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)item.asset).URL : nil;
    if (![url.scheme hasPrefix:@"http"]) {
        XTAlert([NSString stringWithFormat:@"رابط غير مدعوم: %@ %@", NSStringFromClass(item.asset.class), url]);
        return;
    }
    gBusy = YES;
    gSubs = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ XTRun(url, item); });
}
- (void)hold:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIViewController *vc = XTWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Groq API Key" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.secureTextEntry = YES; }];
    __weak UIAlertController *weakAlert = a;
    [a addAction:[UIAlertAction actionWithTitle:@"حفظ" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSString *k = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [NSUserDefaults.standardUserDefaults setObject:k forKey:@"XTGroqKey"];
    }]];
    [vc presentViewController:a animated:YES completion:nil];
}
- (void)tick {
    UIWindow *w = XTWindow();
    if (!w) return;
    if (gButton.superview != w) { [w addSubview:gButton]; [w addSubview:gLabel]; }
    [w bringSubviewToFront:gButton];
    [w bringSubviewToFront:gLabel];
    NSString *line = nil;
    AVPlayer *p = gSubs.count ? XTPlayer() : nil;
    if (p && p.currentItem == gItem) {
        double now = CMTimeGetSeconds(p.currentTime);
        for (NSDictionary *s in gSubs)
            if (now >= [s[@"s"] doubleValue] && now <= [s[@"e"] doubleValue]) { line = s[@"t"]; break; }
    }
    gLabel.text = line;
    gLabel.hidden = !line;
    CGSize fit = [gLabel sizeThatFits:CGSizeMake(w.bounds.size.width - 60, CGFLOAT_MAX)];
    CGFloat width = fit.width + 14;
    CGFloat height = fit.height + 8;
    gLabel.frame = CGRectMake((w.bounds.size.width - width) / 2, w.bounds.size.height - height - 110, width, height);
}
- (void)start {
    if (gButton) return;
    gButton = [UIButton buttonWithType:UIButtonTypeSystem];
    gButton.frame = CGRectMake(12, 120, 64, 36);
    gButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
    gButton.tintColor = UIColor.whiteColor;
    gButton.layer.cornerRadius = 18;
    [gButton setTitle:@"ترجم" forState:UIControlStateNormal];
    [gButton addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
    [gButton addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(hold:)]];
    gLabel = [UILabel new];
    gLabel.numberOfLines = 0;
    gLabel.textAlignment = NSTextAlignmentCenter;
    gLabel.textColor = UIColor.whiteColor;
    gLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    gLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    gLabel.layer.cornerRadius = 8;
    gLabel.layer.masksToBounds = YES;
    gLabel.userInteractionEnabled = NO;
    gLabel.hidden = YES;
    [NSTimer scheduledTimerWithTimeInterval:0.3 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}
@end

%ctor {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        [[XTController shared] start];
    }];
}
