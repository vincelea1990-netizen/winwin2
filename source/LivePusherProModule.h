//
//  LivePusherProModule.h
//  LivePusherPro
//
//  uni 模块壳：只负责 JS 桥接与参数解析，采集/编码/推流全部在 LivePusherProEngine 中完成。
//  依赖 DCloud iOS SDK 的 DCUniModule.h（由工程的 Header Search Path 指向 ci-include 目录）。
//

#import <Foundation/Foundation.h>
#import "DCUniModule.h"

@interface LivePusherProModule : DCUniModule

// ---- 预览与推流 ----
- (void)startPreview:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)startPush:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)stopPush:(NSDictionary *)options;
- (void)stopAll:(NSDictionary *)options;

// ---- 相机控制 ----
- (void)switchCamera:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)setZoom:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)getZoomRange:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)tapFocus:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)resetContinuousFocus:(NSDictionary *)options;
- (void)setExposure:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)setTorch:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)setMuted:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;

// ---- 参数与状态 ----
- (void)setVideoConfig:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)setBeauty:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)setQuality:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;
- (void)getStatus:(NSDictionary *)options callback:(UniModuleKeepAliveCallback)callback;

@end