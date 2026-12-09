# Windows 安装器与音频关联

`package_windows_installer.py` 从已有的 Windows Flutter Release bundle
构建按当前用户安装的 NSIS 安装器，不安装到打包主机，不修改主机注册表。

当前仓库已提供生成器与安装事务代码。**本阶段没有真实 Windows Release
bundle、Windows 运行环境或签名证书，因此尚未生成和验收真实播放器安装器。**
输入测试中的 PE/ELF 是结构测试数据；NSIS 编译测试产物会在启动时直接
`Abort`，不能安装或卸载程序，不作为真实 Windows 发行物。

## 构建

在 Windows 上先构建正常生产入口，再打包：

```powershell
flutter build windows --release --no-pub
python tool/package_windows_installer.py build/windows/x64/runner/Release --compiler "C:\Program Files (x86)\NSIS\makensis.exe" --runtime-dir "C:\path\to\VC\Redist\MSVC\version\x64\Microsoft.VC143.CRT"
```

需要 Python 3.10+ 和 NSIS 3.08+。`--runtime-dir` 应指向对应编译工具链的
Microsoft Visual C++ 可再发行 DLL 目录；已有 app-local 运行库时可省略。
目录中的 DLL 必须与播放器架构匹配，冲突文件和未满足的导入依赖会拒绝打包。
系统 UCRT/API-set 依赖以 Windows 10 或更新版本为前提。
使用真实 `RtlGetVersion` 与原生架构信息确认兼容表：x64 主机运行 x64，
ARM64 主机运行 ARM64，Windows 11 或更新的 ARM64 也可运行 x64 模拟版本。
32 位主机与其余交叉组合拒绝；模拟版本的所有 DLL/AOT 仍须匹配 x64。

生成器支持 `x64` 和 `arm64` PE32+。选择 `runner/Release`，包括播放器、
Flutter DLL、音频与生成插件列表中的 DLL、`data/app.so`、ICU、应用资源和
版本资料。`data/app.so` 由 Flutter 的 `app-aot-elf` 目标生成，实际是 ELF64，
不是 PE DLL；工具检查 Dart snapshot 符号及其有界 feature header，要求
`product`、`windows` 和对应架构，拒绝混入 Linux/Android/Profile AOT。

工具还核对 runner 的 VERSIONINFO 与 `version.json`、普通/延迟导入 DLL、
Windows 文件名与大小写冲突、源文件完整摘要以及复制期间变化。原生资产索引
仅重定位到匹配架构的包内库名；这项静态检查仍需真实 Windows 加载验证。
打包数据使用固定 ASCII 存储名，逻辑路径只存在于 UTF-8 catalog 中，避免
合法的 `$`、`${...}` 等目录或文件名被 NSIS 当作编译期变量展开。

默认输出到 `dist/`，例如 `Tuneberth-0.1.0+1-x64-Setup.exe`，旁边保存
SHA-256 和构建 JSON。默认拒绝覆盖，明确替换可使用 `--force`。输出目录不能
通过路径或父级链接指向源 bundle。打包结果为**未签名**；正式签名与签名后
的发行摘要应另行完成，当前工具没有证书或发布授权。

## 安装与升级

安装器使用 Windows 自带 PowerShell 5.1，在当前用户下执行；嵌入的脚本带
UTF-8 BOM，保留中文名称。无需管理员权限或额外 PowerShell 安装。

程序位于 `%LOCALAPPDATA%\Programs\Tuneberth\versions\<版本身份>`。
每次安装先完整复制并核验独立候选目录，再切换当前用户的快捷方式与注册值。
旧版本保持不变，运行中的播放器不会被覆盖或强制结束。升级后退出旧播放器，
下一次启动使用新版本。

快捷方式提供开始菜单和可选桌面入口。可选音频关联使用 HKCU 的 ProgID、
`OpenWithProgids`、应用 `SupportedTypes` 和 `RegisteredApplications`
能力信息。播放器命令为带引用的 `tuneberth.exe -- "%1"`，复用既有文件
参数与单实例转交流程。支持的扩展名与 `Open115Config.audioExtensions`
一致；注册完成后刷新 Shell 关联缓存。安装器不改写 `UserChoice` 或扩展名
的默认 ProgID，现有默认播放器由用户及 Windows 管理。

注册变化有单记录的持久事务意图；失败或下一次重试会恢复准确旧值。
发生外部修改时保留修改值及事务记录，不猜测其他程序的注册权限。
第一次触及已存在但不属于本安装已发布版本的同名注册值或快捷方式时，
操作拒绝覆盖并保留原设置；不会把旧 portable 的设置当作本安装权限。
卸载同样只处理已发布版本记录且当前仍匹配的值，保留用户后续修改。
旧程序版本保留至卸载，最多 64 个；升级需要额外磁盘空间。

## 卸载与资料保留

卸载先确认实际文件锁，再按私有安装记录与完整 SHA-256 删除未变化的
owned 程序文件。播放器仍运行或文件关闭未确认时，卸载失败并保留重试，
请通过托盘退出听泊后再次卸载。不会调用 `taskkill` 或结束其他进程。

修改过的程序文件、未知文件及未知空目录保留；快捷方式与注册值只有仍与
记录相符才移除。用户音乐、曲库、凭据和离线副本位于应用资料目录，安装器
不处理这些位置。包含保留文件的版本目录和最小安装标记可能继续存在，便于
后续安装识别；这不代表那些文件可被自动删除。

日志位于 `%LOCALAPPDATA%\Tuneberth\InstallerLogs`。现有目录或私有安装
记录无法确认时，安装操作停止并保留现场，不覆盖未知安装。

## 当前验证与 Windows 验收

```sh
python3 -m unittest discover -s tool -p package_windows_installer_test.py -v
```

核心输入测试不需要 Windows。可用 NSIS 和官方 PowerShell 时，设置
`TUNEBERTH_NSIS`、`TUNEBERTH_POWERSHELL` 后还会验证生成源码编译、
PowerShell AST、注册范围和实际事务函数的内存后端恢复。私有解包 NSIS 时
可设置 `NSISDIR` 指向其完整运行资源目录。

本阶段验证了生成器与事务协议，未安装到主机，也未执行真实 Windows
Registry、Shell COM 或 Flutter/音频加载。真实 Windows Release bundle
仍必须完成以下验收后才能称为可发布安装器：

1. 在匹配架构的 Windows 环境生成包，核对 runner/AOT/插件/CRT 与版本。
2. 用隔离用户或 Windows Sandbox 安装，确认无 UAC、开始菜单和桌面入口、
   带空格/中文/百分号等字符的文件参数及既有单实例转交。
3. 实际打开音频并观察 SQLite、播放、系统媒体控制；确认不依赖原 build
   目录或开发机已安装的 VC runtime。
4. 运行旧播放器时升级，验证旧进程与旧版本保持，退出后新入口使用新版本；
   在注册更新阶段中断，重试恢复准确注册值。
5. 保留修改文件、未知文件、用户资料和默认播放器，关闭播放器后卸载；
   注入锁/注册失败并验证可重试。单独验收 x64 与 ARM64。
6. 完成正式代码签名、安装器与应用签名状态及最终发行摘要。
