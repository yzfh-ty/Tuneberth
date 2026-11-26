<div align="center">

<p>
  <img src="assets/images/tuneberth_logo.png" alt="Tuneberth · 听泊图标" width="120" height="120" />
</p>

<h1>Tuneberth · 听泊</h1>

<p><strong>让网盘音乐与本地收藏相聚。</strong></p>

<p>
面向 Windows、Linux 与 Android 的个人音乐播放器。<br />
计划接入 115 OpenAPI 与本地音乐库，当前处于 Flutter 客户端框架阶段。
</p>

<p>
  <a href="https://flutter.dev/"><img src="https://img.shields.io/badge/Flutter-3.47.5-02569B?logo=flutter&amp;logoColor=white" alt="Flutter 3.47.5" /></a>
  <a href="https://dart.dev/"><img src="https://img.shields.io/badge/Dart-3.13.4%2B-0175C2?logo=dart&amp;logoColor=white" alt="Dart 3.13.4+" /></a>
  <a href="#快速开始"><img src="https://img.shields.io/badge/Platforms-Windows%20%7C%20Linux%20%7C%20Android-555555" alt="目标平台：Windows、Linux、Android" /></a>
  <a href="https://github.com/yzfh-ty/Tuneberth/stargazers"><img src="https://img.shields.io/github/stars/yzfh-ty/Tuneberth?style=flat" alt="GitHub stars" /></a>
  <a href="https://github.com/yzfh-ty/Tuneberth/issues"><img src="https://img.shields.io/github/issues/yzfh-ty/Tuneberth?style=flat" alt="GitHub issues" /></a>
</p>

<p>
  <a href="#功能特性">功能特性</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#项目结构">项目结构</a> ·
  <a href="#开发计划">开发计划</a> ·
  <a href="#问题反馈">问题反馈</a>
</p>

</div>

---

## 项目简介

Tuneberth（听泊）是一个使用 Flutter 构建的个人音乐播放器项目，希望将 115 网盘中的音乐与本地收藏汇聚到同一个音乐库，在桌面和手机上提供一致的浏览与播放体验。

项目面向 Windows、Linux 和 Android，围绕认证凭据、115 OpenAPI、音乐仓储和播放引擎划分接口，为后续接入云端与本地音乐来源做准备。

> **当前进度：客户端框架已搭建。** 可以体验导航、主题切换和页面布局；115 账号连接、本地文件夹选择、标签解析、数据库、实际音频播放与系统媒体控制仍待接入，相关按钮暂时禁用。

## 功能特性

| 功能 | 当前状态 | 说明 |
| --- | --- | --- |
| 自适应导航 | 已实现 | 桌面侧栏与手机底部导航随窗口宽度切换 |
| 深浅主题 | 已实现 | 黑白灰配色，支持浅色、深色及跟随系统；主题选择暂未持久化 |
| 音乐库、收藏与歌单 | 页面框架 | 已提供导航与空状态，等待音乐数据接入 |
| 音乐来源设置 | 页面框架 | 已提供 115 账号和本地文件夹入口，连接功能待实现 |
| 播放控制栏 | 页面框架 | 已搭建曲目信息与控制布局，实际播放待实现 |
| 认证与 OpenAPI | 接口已定义 | 已定义 token 模型、安全存储及云端访问接口 |
| 音乐仓储与播放引擎 | 接口已定义 | 为音乐来源聚合和各平台播放适配预留边界 |

## 快速开始

### 环境准备

项目生成时使用 **Flutter 3.47.5 / Dart 3.13.4**，Dart SDK 约束见 [pubspec.yaml](pubspec.yaml)。请先安装兼容的 Flutter SDK，并准备目标平台工具链：

| 平台 | 开发环境 | 验证进度 |
| --- | --- | --- |
| Windows | Windows、Visual Studio 的“使用 C++ 的桌面开发”工作负载 | 已有 Debug 编译与启动验证 |
| Linux | 带图形桌面的 Linux 环境及 Flutter Linux 桌面工具链 | 平台工程已生成，待编译与运行验证 |
| Android | Android SDK、模拟器或开启 USB 调试的设备 | 平台工程已生成，待编译与运行验证 |

使用 `flutter doctor` 检查开发环境。

### 获取并运行

```sh
git clone https://github.com/yzfh-ty/Tuneberth.git
cd Tuneberth
flutter pub get
```

Windows 桌面：

```sh
flutter run -d windows
```

Linux 桌面，在 Linux 环境中运行：

```sh
flutter run -d linux
```

Android，先查询设备，再替换命令中的 `<device-id>`：

```sh
flutter devices
flutter run -d <device-id>
```

启动后可以浏览音乐库、收藏、歌单与设置页面，并体验主题切换。

## 项目结构

```text
lib/
  main.dart                       应用入口
  app/                            应用外壳、主题与自适应导航
  core/
    auth/                         token 模型与安全存储接口
    network/                      OpenAPI 访问接口
  features/
    library/domain/               曲目模型与音乐仓储接口
    playback/domain/              临时播放源与播放引擎接口
    playback/presentation/        播放控制栏
    settings/presentation/        音乐来源与外观设置
  shared/widgets/                 共用空状态组件
assets/images/                    应用图片资源
android/                          Android 平台工程
windows/                          Windows 平台工程
linux/                            Linux 平台工程
test/                             导航、主题与多视口布局测试
```

Flutter 工程名为 `tuneberth`，Android 包名为 `de.tyverse.tuneberth`。平台源码、`pubspec.lock` 和应用资源纳入版本管理；构建缓存、IDE 文件、签名文件和本地凭据由 `.gitignore` 排除。

## 开发计划

- [x] 搭建 Flutter 工程与 Windows、Linux、Android 平台目录。
- [x] 实现自适应导航、深浅主题和主要页面空状态。
- [x] 定义认证凭据、OpenAPI、音乐仓储与播放引擎接口。
- [ ] 接入 115 OpenAPI 认证、凭据安全存储与音乐文件访问。
- [ ] 接入本地文件夹选择、音乐标签解析与数据库。
- [ ] 实现音乐库数据、收藏与歌单管理。
- [ ] 接入实际音频播放及系统媒体控制。
- [ ] 持久化主题设置，并完成 Android、Linux 的构建与运行验证。

## 开发与验证

在提交改动前执行：

```sh
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

当前仓库的测试覆盖 375×812、768×1024、1280×800 下的导航与设置布局，以及主题切换。账号连接、真实音乐文件和音频播放需要在相关功能接入后补充验证。

中文设计文档、迁移记录、旧版 PySide6/QML 归档和参考源码保存在本地 `tmp/` 目录，该目录不随仓库分发。115 OpenAPI 的实现参考 [OpenList](https://github.com/OpenListTeam/OpenList)，本地参考路径为 `tmp/reference-projects/openlist/drivers/115_open/`，仅用于阅读，不参与 Flutter 编译。

## 问题反馈

欢迎通过 [GitHub Issues](https://github.com/yzfh-ty/Tuneberth/issues) 提交问题或功能建议。反馈运行问题时，请附上操作系统、Flutter 版本、复现步骤与相关日志，便于定位。
