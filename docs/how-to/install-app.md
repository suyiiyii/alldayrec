---
type: how-to
description: "安装 AllDayRec 手机 App（安卓从 Google Play 或 APK，iOS 从 App Store）并连上你的服务器。App 录手机麦克风或蓝牙录音设备，把音频上传到服务器。"
---

# 如何安装并连接手机 App

App 录手机麦克风或蓝牙录音设备，把音频上传到你的服务器，并显示服务器的网页。界面跟随手机的系统语言：中文或英文（1.5.1 起）。支持 iOS 锁屏实时活动与灵动岛（含蓝牙固件 OTA 进度）、查找附近录音设备（闪灯 / 蜂鸣器响铃 / 自定义别名）、20% 低电量 OTA 保护与本机 USB 调试接口；商店版与自编译版的数据边界见 [App 隐私政策](../reference/app-privacy.md)。

<div class="home-badges">
  <a href="https://apps.apple.com/app/id6838781769"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-app-store-zh-20261229.svg" alt="下载 App，请前往 App Store"></a>
  <a href="https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-google-play-zh-20261229.svg" alt="下载应用，请到 Google Play"></a>
  <a href="https://github.com/suyiiyii/alldayrec/releases"><img src="https://raw.githubusercontent.com/suyiiyii/alldayrec/assets/img/badge-android-apk-zh-20261229.svg" alt="从 GitHub Releases 下载 Android APK"></a>
</div>

::: info 适用版本
安卓可以从 [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) 安装，也可以安装 [Releases](https://github.com/suyiiyii/alldayrec/releases) 里最新的 `apk-v*` 版本。1.5.1 起的安卓 App 能连 `https://` 和 `http://`（Tailscale、局域网）服务器，见[如何让手机连上服务器](./remote-access.md)。
:::

## 安装

### 安卓

任选一种：

- 从 [Google Play](https://play.google.com/store/apps/details?id=com.segmentharbor.alldayrec) 安装。
- 从 [Releases 页面](https://github.com/suyiiyii/alldayrec/releases)下载 `apk-v*` 标签下的 APK 安装。
- 自己构建：

  ```bash
  cd app
  PUB_HOSTED_URL=https://pub.flutter-io.cn flutter pub get --enforce-lockfile
  flutter build apk --release
  ```

- 服务器上放了 APK 时，用手机浏览器打开 `https://<你的服务器>/app.apk` 下载。网页的 **连接手机** 页也会给出这个下载按钮。

服务器提供的 APK 是第一个租户数据目录里的 `live-record.apk` 文件（`server/alldayrec/routes_pages.py`）。按快速开始部署的 Docker 里，就是 `data/main/live-record.apk`。App 会对比这个文件的版本号，提示更新。

### GitHub APK 1.9.1（192）换包说明

服务器管理员请**先升级服务端，再放新版 APK**。旧服务端只比较构建号，可能把另一个包当作原地更新。新版服务端只向同包名的 App 提供更新。

从 1.9.0 或更早的 GitHub 版迁移时，签名密钥不变，安卓仍会把新包当作独立应用。Google Play 版不受影响。

1. 在旧版确认待上传为零，并在网页核对录音。另存手机上需要的录音副本，卸载会清除应用目录。
2. 卸载旧版 `com.suyiiyii.live_record`，从 [GitHub Releases](https://github.com/suyiiyii/alldayrec/releases) 下载安装新版 `com.suyiiyii.alldayrec`。同一台手机只留一个版本，避免争抢设备。
3. 重新扫码连接原服务器，重新绑定录音设备。新副本在 `Android/data/com.suyiiyii.alldayrec/files/accounts/` 下对应账号的 `recordings` 目录。

### iOS

从 [App Store](https://apps.apple.com/app/id6838781769) 安装 AllDayRec。

目前中国大陆和欧盟区没有上架，这些地区的 Apple ID 搜不到。这时用 Xcode 从源码构建安装：

1. 把 `app/ios/Flutter/Signing.local.xcconfig.example` 复制成 `app/ios/Flutter/Signing.local.xcconfig`。
2. 在里面填你的 Team ID（`DEVELOPMENT_TEAM`）。Bundle id 默认是作者的，用别的 Team 时取消注释 `LR_TEST_ID` 一行，填一个你自己的后缀。
3. 在 Xcode 里构建并安装到 iPhone。

用免费 Apple ID 装的 App 7 天后会打不开，需要重新安装；付费开发者账号没有这个限制。

## 连接服务器

1. 在电脑浏览器里，用手机能访问的地址打开网页（见[如何让手机连上服务器](./remote-access.md)），再打开 **连接手机**（`/connect`）。
2. 在 App 里打开 **我的**，点最上面的账号卡，再点 **扫码连接**，扫网页上的二维码。服务器地址和 Token 会自动填好并保存。还没登录时，这个按钮就在 App 首页。

不方便扫码时，在同一页手动填 **服务器地址**（比如 `https://your.server`）和 **Token**，再点 **连接**。

## 下一步

- 有蓝牙录音设备的话，[绑定录音设备](./bind-recorder.md)。没有的话，App 直接录手机麦克风。
- App 的设置项见[网页与 App](../reference/web-and-app.md#app-设置)。
