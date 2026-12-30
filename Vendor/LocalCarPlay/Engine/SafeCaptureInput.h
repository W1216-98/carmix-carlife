// SPDX-License-Identifier: GPL-3.0-or-later
//
// SafeCaptureInput.h
// CarMix-互联：AVCaptureDeviceInput 的安全构造。
//
// 背景（2.1.3/2.1.5 实测日志）：第二条微信语音时 `AVCaptureDeviceInput(device:)`
// 会抛 Objective-C 异常（设备被微信占用 / CarPlay 音频路由正在切换），
// Swift 的 do/catch 抓不到 NSException，App 直接 `last_exit=abnormal` 被杀掉重启。
// 这里用 @try/@catch 兜住，返回 nil 由 Swift 侧照常上报，不再崩溃。
//
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安全创建 AVCaptureDeviceInput；异常时返回 nil，并把异常原因回填到 reason。
FOUNDATION_EXPORT AVCaptureDeviceInput *_Nullable CarMixSafeCaptureInput(
    AVCaptureDevice *device,
    NSString *_Nullable *_Nullable reason);

NS_ASSUME_NONNULL_END
