# 真实 Linux 桌面验证

`linux_real_desktop_smoke.py` 使用当前 X11 GNOME/KDE 会话运行已有的生产
Release bundle，验证实际桌面托盘、窗口、键控和 MPRIS。它不创建模拟面板或
Xvfb，不修改播放器生产代码，也不安装软件。

需要 Python 3、`python3-dbus`、GLib/GI、Pillow、X11/XComposite、`xdotool`、
PulseAudio 的 `pactl`/`parec`、`dbus-daemon` 和 `gnome-keyring-daemon`。
当前会话必须已有真实 SNI host 与 Secret Service；测试发现已有听泊媒体服务时
会停止，避免与用户正在使用的播放器争夺媒体键或窗口。

```sh
flutter build linux --release --no-pub
python3 tool/linux_real_desktop_smoke.py build/linux/arm64/release/bundle/tuneberth
```

从终端以外调用时，明确设置当前用户的 `DBUS_SESSION_BUS_ADDRESS`、
`XDG_RUNTIME_DIR`、`DISPLAY` 和必要的 `XAUTHORITY`。显示与认证路径也可使用
`--display`、`--xauthority`；工具不猜测其他用户的显示器或认证文件。

## 私有资料与实际桌面

测试只生成两个 WAV，并使用新的私有 XDG 曲库、偏好与缓存目录。播放器的
桌面凭据 key 是固定名称，因此单独设置 XDG 目录不足以隔离凭据。工具在真实
session bus 上创建唯一的 `SECRET_SERVICE_BUS_NAME` 别名，原始 Secret Service
消息转发到独立 D-Bus 和空测试 keyring，保持原生 DH 会话与回复对象路径。
别名只接受本次播放器 PID；不替换、读取或写入桌面已有的真实凭据服务。

桌面托盘与 MPRIS 仍注册在真实会话中。音频使用本播放器的私有测试设备；若
默认设备是自动创建的静音 Dummy，则使用其私有 remap/filter 子设备，避免
PulseAudio 自动移除 Dummy、临时改变默认设备。工具检查默认 sink/source，
确认采样设备只有本播放器的流。原始音频只在内存中计算 RMS，不保存录音。

## 验证内容

基础流程检查两个明确选择的文件入库、实际输出、空格暂停/恢复、关闭到实际
托盘、隐藏期间播放进度、托盘恢复、MPRIS 播放控制、托盘显式退出、SQLite
完整性及端点释放。空格测试先聚焦非交互区域，不更改输入框或按钮的正常空格
行为。截图只读取已核验 PID 窗口的 XComposite backing pixmap，避免采入遮挡
窗口、系统通知或其他用户内容。

新增循环、随机和音量功能构建完成后运行完整设置验证：

```sh
python3 tool/linux_real_desktop_smoke.py build/linux/arm64/release/bundle/tuneberth --require-mpris-options
```

该选项检查实际 D-Bus `Set`/`Get`、应用偏好保存与私有输出 RMS，验证有效
静音、正音量解除静音、有限负数钳制零、超上限钳制一、非有限值拒绝，以及
六种 LoopStatus/Shuffle 组合。接近 EOF 的定位检查验证单曲实际循环和无循环
的最后曲目停止，避免只凭属性或保存标签判断功能生效。

每次调用在 `/tmp/tb-real-*` 保留结构化报告、仅本程序的截图及日志。报告记录
三个关键程序文件的 SHA-256，运行中产物变化使验收失败。退出、取消或测试
失败均关闭本次播放器、别名、私有 keyring 与测试音频模块，并恢复原窗口焦点；
清理无法确认时不能报告成功。

此流程验证当前真实桌面的集成及虚拟音频输出，不代替物理硬件试听、真实
115 账号或其他桌面/Wayland 的验收。首次窗口 resize 的 EGL 超时日志应结合
实际窗口图像、键控和后续呈现判断，不单独当作渲染成功或故障的证据。
