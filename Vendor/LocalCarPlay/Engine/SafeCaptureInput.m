// SPDX-License-Identifier: GPL-3.0-or-later
//
// SafeCaptureInput.m
// 把 AVCaptureDeviceInput 的构造包进 @try/@catch —— 它抛的是 NSException，
// Swift 侧 do/catch 拦不住，会直接把进程带走（2.1.3 / 2.1.5 的 last_exit=abnormal）。
//
#import "SafeCaptureInput.h"

AVCaptureDeviceInput *CarMixSafeCaptureInput(AVCaptureDevice *device, NSString **reason) {
    @try {
        return [[AVCaptureDeviceInput alloc] initWithDevice:device error:NULL];
    } @catch (NSException *exception) {
        if (reason != NULL) {
            *reason = [NSString stringWithFormat:@"%@: %@", exception.name,
                       exception.reason ?: @"unknown"];
        }
        return nil;
    }
}
