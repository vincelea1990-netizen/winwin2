//
//  LivePusherProModule.m
//  LivePusherPro
//
//  uni 模块壳：解析 JS 参数、调用 LPPEngine、把状态用全局事件抛回 JS。
//  UNI_EXPORT_METHOD 必须写在实现方法之前（DCloud 官方写法）。
//

#import "LivePusherProModule.h"

// Swift 侧已用 @objc(LPPEngine) 固定了 ObjC 名字，这里手写声明即可，
// 不再依赖 Xcode 自动生成的 LivePusherPro-Swift.h（云编译里该头不参与编译顺序）。
@interface LPPEngine : NSObject
+ (instancetype)shared;
- (void)startPreview:(NSDictionary *)options completion:(void (^)(NSDictionary *))completion;
- (void)startPush:(NSDictionary *)options completion:(void (^)(NSDictionary *))completion;
- (void)stopPush;
- (void)stopAll;
- (void)switchCamera:(void (^)(NSDictionary *))completion;
- (void)setZoom:(double)factor completion:(void (^)(NSDictionary *))completion;
- (void)getZoomRange:(void (^)(NSDictionary *))completion;
- (void)tapFocusWithX:(double)x y:(double)y completion:(void (^)(NSDictionary *))completion;
- (void)resetContinuousFocus;
- (void)setExposureBias:(float)bias completion:(void (^)(NSDictionary *))completion;
- (void)setTorch:(BOOL)on completion:(void (^)(NSDictionary *))completion;
- (void)setMuted:(BOOL)muted;
- (void)setVideoConfig:(NSDictionary *)options completion:(void (^)(NSDictionary *))completion;
- (void)setBeauty:(NSDictionary *)options completion:(void (^)(NSDictionary *))completion;
- (void)setQuality:(NSDictionary *)options completion:(void (^)(NSDictionary *))completion;
- (NSDictionary *)status;
@end

@implementation LivePusherProModule

- (instancetype)init {
    if (self = [super init]) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onEngineState:)
                                                     name:@"LPPEngineState"
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onEngineState:(NSNotification *)note {
    NSDictionary *info = note.userInfo ?: @{};
    NSDictionary *params = @{
        @"type": @"state",
        @"value": info[@"value"] ?: @"",
        @"code": info[@"code"] ?: @0,
        @"msg": info[@"msg"] ?: @""
    };
    // 全局事件挂在 DCUniSDKInstance 上，不在 DCUniModule 上
    [self.uniInstance fireGlobalEvent:@"LivePusherPro" params:params];
}

#pragma mark - 预览与推流

UNI_EXPORT_METHOD(@selector(startPreview:callback:))
- (void)startPreview:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] startPreview:(options ?: @{}) completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(startPush:callback:))
- (void)startPush:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] startPush:(options ?: @{}) completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(stopPush:))
- (void)stopPush:(NSDictionary *)options {
    [[LPPEngine shared] stopPush];
}

UNI_EXPORT_METHOD(@selector(stopAll:))
- (void)stopAll:(NSDictionary *)options {
    [[LPPEngine shared] stopAll];
}

#pragma mark - 相机控制

UNI_EXPORT_METHOD(@selector(switchCamera:callback:))
- (void)switchCamera:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] switchCamera:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(setZoom:callback:))
- (void)setZoom:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    double factor = [options[@"factor"] doubleValue];
    [[LPPEngine shared] setZoom:factor completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(getZoomRange:callback:))
- (void)getZoomRange:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] getZoomRange:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(tapFocus:callback:))
- (void)tapFocus:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    double x = [options[@"x"] doubleValue];
    double y = [options[@"y"] doubleValue];
    [[LPPEngine shared] tapFocusWithX:x y:y completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(resetContinuousFocus:))
- (void)resetContinuousFocus:(NSDictionary *)options {
    [[LPPEngine shared] resetContinuousFocus];
}

UNI_EXPORT_METHOD(@selector(setExposure:callback:))
- (void)setExposure:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    float bias = [options[@"bias"] floatValue];
    [[LPPEngine shared] setExposureBias:bias completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(setTorch:callback:))
- (void)setTorch:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    BOOL on = [options[@"on"] boolValue];
    [[LPPEngine shared] setTorch:on completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(setMuted:callback:))
- (void)setMuted:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    BOOL muted = [options[@"muted"] boolValue];
    [[LPPEngine shared] setMuted:muted];
    if (callback) callback(@{@"code": @0}, NO);
}

#pragma mark - 参数与状态

UNI_EXPORT_METHOD(@selector(setVideoConfig:callback:))
- (void)setVideoConfig:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] setVideoConfig:(options ?: @{}) completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(setBeauty:callback:))
- (void)setBeauty:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] setBeauty:(options ?: @{}) completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(setQuality:callback:))
- (void)setQuality:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    [[LPPEngine shared] setQuality:(options ?: @{}) completion:^(NSDictionary<NSString *,id> *result) {
        if (callback) callback(result, NO);
    }];
}

UNI_EXPORT_METHOD(@selector(getStatus:callback:))
- (void)getStatus:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback {
    NSDictionary *status = [[LPPEngine shared] status];
    if (callback) callback(@{@"code": @0, @"data": status}, NO);
}

@end