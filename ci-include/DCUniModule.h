//
//  DCUniModule.h（CI 编译期替身，非 DCloud 原文件）
//
//  用途：让 GitHub Actions 上的 macOS 机器在没有完整 iOS SDK 的情况下也能编译本插件。
//  依据：本文件的宏定义、属性名、方法签名全部照抄自 DCloud 官方 SDK
//        C:\hbuilderx\HBuilderX\SDK\SDK\inc\DCUni\DCUniDefine.h 与 DCUniBasePlugin.h
//  运行时：真实的 DCUniModule 实现由宿主 App 里的 DCUniPlugin 框架提供，
//          链接时用 -undefined dynamic_lookup，不在本 framework 内重复定义。
//

#import <Foundation/Foundation.h>

typedef void (^UniModuleKeepAliveCallback)(id result, BOOL keepAlive);

/// 全局事件挂在实例上，不在 Module 上（与官方 SDK 一致）
@interface DCUniSDKInstance : NSObject
- (void)fireGlobalEvent:(NSString *)eventName params:(NSDictionary *)params;
@end

@interface DCUniModule : NSObject
@property (nonatomic, weak) DCUniSDKInstance *uniInstance;
@end

#define UNI_EXPORT_METHOD(method) UNI_EXPORT_METHOD_INTERNAL(method, wx_export_method_)

#define UNI_EXPORT_METHOD_SYNC(method) UNI_EXPORT_METHOD_INTERNAL(method, wx_export_method_sync_)

#define UNI_EXPORT_METHOD_INTERNAL(method, token) \
+ (NSString *)UNI_CONCAT_WRAPPER(token, __LINE__) { \
    return NSStringFromSelector(method); \
}

#define UNI_CONCAT_WRAPPER(a, b)    UNI_CONCAT(a, b)

#define UNI_CONCAT(a, b)   a ## b