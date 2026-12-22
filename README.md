# CarMix 车连（CarMix CarLife → CarPlay）

用 iPhone 把 CarPlay 画面送到只有百度 CarLife 的原厂车机（本田 CONNECT 3.0 / 4.0 这类没有 CarPlay 图标的主机）。

- 界面：CarMix 自己写的 SwiftUI（首页 / 设置 / 输出方式 / 日志）
- 设置页结构参考了 CarWithin 的分组，但代码、文案、路由都是 CarMix 自己的
- 输出方式：本机投屏、浏览器、无线 CarLife、有线 CarLife、AirPlay
  - v1.0.0 接通：本机投屏、有线 CarLife、无线 CarLife
  - 浏览器、AirPlay：下一版接入（界面上已保留位置）
- 协议与接收端以源码形式引入，见 `ThirdParty/UPSTREAM.md`

## 构建

```bash
python3 scripts/make_xcodeproj.py
xcodebuild -project CarMixCarLife.xcodeproj -scheme CarMixCarLife \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO build
```

`App/LocalIdentity/` 需要放 CarPlay 接收用的身份文件（`certificate.p7b`、`leaf.cer`、`private.x963`），缺了本机 CarPlay 起不来。
