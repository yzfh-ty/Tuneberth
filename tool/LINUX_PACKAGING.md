# Linux 安装包与文件关联

`package_linux_deb.py` 把已有的 Flutter Release bundle 制作为 Debian/Ubuntu
`.deb`，默认写入仓库的 `dist/`。工具不编译播放器、不安装软件、不更改默认打开方式。

需要 Python 3.10+、`dpkg-deb`、`dpkg-shlibdeps` 和 `desktop-file-validate`。
在与 bundle 架构相同的 Debian/Ubuntu 主机打包；目前识别 Linux `arm64` 和
`x64` ELF，Debian 架构对应 `arm64` 和 `amd64`。本阶段生成和验证的是 ARM64 包。

```sh
flutter build linux --release --no-pub
python3 tool/package_linux_deb.py build/linux/arm64/release/bundle
```

版本取自 bundle 内的 `version.json`，加上 Debian 打包修订号，默认生成
`dist/tuneberth_0.1.0+1-1_arm64.deb`，旁边保存 SHA-256 与构建资料 JSON。
`--revision 2` 可用于同一应用构建的打包修订；预发布版本使用 Debian `~`
表达顺序。默认拒绝覆盖已有产物，明确需要替换时使用 `--force`。

工具检查播放器、AOT 库、资源、架构一致性及可执行权限；有相邻 CMake 配置时
必须为 Release。Debug、混合架构、符号链接、特殊文件及打包期间变化的 bundle
不会发布。原生资产索引只保留经核对的包内库名，移除构建机器的绝对库路径。

相同 bundle、依赖元数据、打包修订和时间值可得到相同安装包字节。
时间值优先使用 `--source-date-epoch` 或 `SOURCE_DATE_EPOCH`，否则取 Git HEAD
提交时间。压缩参数与所有文件时间固定，归档所有者为 root；这不代表 Flutter
编译本身已完成跨机器可复现验收。

## 安装内容

| 路径 | 内容 |
| --- | --- |
| `/usr/lib/tuneberth/` | 完整播放器、AOT、插件、原生资产及 Flutter 资源 |
| `/usr/bin/tuneberth` | 指向完整 bundle 的启动链接 |
| `/usr/share/applications/de.tyverse.tuneberth.desktop` | 桌面入口，`Exec=tuneberth -- %F` 保留多个本地文件及其顺序 |
| `/usr/share/icons/hicolor/512x512/apps/de.tyverse.tuneberth.png` | 现有应用图标 |
| `/usr/share/mime/packages/de.tyverse.tuneberth.xml` | 补充 ALAC、DSF、DFF 和 `.mp4a` 文件类型 |
| `/usr/share/doc/tuneberth/README` | 安装后使用说明与第三方 notices 路径 |

音频类型与播放器的 `Open115Config.audioExtensions` 核对。标准类型由
`shared-mime-info` 提供，桌面入口声明已支持的音频 MIME；不把 M3U、远程链接
或备份文件当作音频打开。文件管理器可选择“打开方式 → 听泊”，已有实例通过
原有单实例入口接收所选文件。

包依赖由实际 ELF 的 `dpkg-shlibdeps` 输出生成；只有包内私库被排除，系统库
的依赖信息缺失会失败。另声明动态加载的 `libmpv2 >= 0.35.0` 或
`libmpv1 >= 0.34.1`，以及 MIME、desktop、icon 注册依赖。Secret Service 提供方
作为推荐项，由桌面环境提供。Ubuntu 22.04 ARM64 的安装与原生运行已做隔离验证；
其他架构、发行版和真实桌面需各自验收。

安装包没有维护者脚本，也不调用 `xdg-mime default`。依赖软件包已有的标准
文件触发器更新系统缓存。升级和卸载仅处理包拥有的文件，保留用户音乐、曲库、
凭据、离线下载和默认播放器设置。

用户可按发行版的包管理器安装生成的包，例如：

```sh
sudo apt install ./dist/tuneberth_0.1.0+1-1_arm64.deb
```

## 隔离验证

```sh
python3 -m unittest discover -s tool -p package_linux_deb_test.py -v
python3 tool/verify_linux_deb.py dist/tuneberth_0.1.0+1-1_arm64.deb --run-player
```

验证工具使用新建的短路径目录、独立 `dpkg --root` 数据库和 fakeroot，安装、
重新安装、卸载后核对包文件、用户资料与默认打开方式，检查真实 GIO 的 `%F`
参数展开。可先生成 `--revision 2` 包，再用 `--upgrade 路径` 验证升级。
它不安装到主机，也不执行维护者脚本；桌面/MIME 缓存只更新私有根目录。

`--run-player` 还需要可用的 bubblewrap 用户命名空间，以及
`linux_close_smoke.py` 说明的 Xvfb、D-Bus、keyring、xdotool 等依赖。已安装
bundle 在命名空间中保持只读，原仓库 `build/` 与 Flutter ephemeral 目录隐藏。
隔离原生检查验证 SQLite 入库、音频播放、会话保留、两轮退出与实例锁重新取得。
因此不会由原构建目录中的库帮助安装包通过。它使用 null 音频输出，不代表
硬件试听、真实 115 或所有桌面环境的验收。

检查目录和 JSON 报告保留在 `/tmp/tb-deb-*`，便于复核。
