# dl-wake-fix 工作约束

给 agent 的行为约束。项目背景和部署方式见 `README.md`，故障原理和参数取舍见 `docs/`。

## 硬约束

- **不要重新编译 `sources/winlayout.swift`。** 辅助功能授权绑定 cdhash，重编译会让 Kent 已授予的权限失效，必须人工重新授权。需要改窗口逻辑时先问 Kent。（2026-12-03 实测确认会失效。注意：从终端手动跑 `dl-winlayout check` 会按终端的授权判定，返回 `trusted` 不代表守护进程调用时有权限，要看日志里 restore 是否报 `NOT_TRUSTED`。）
- **改动窗口行为优先落在 `sources/main.swift`**（守护进程，只需要「完全磁盘访问权限」，不需要辅助功能）。注意：重编译 `main.swift` 同样会让守护进程的完全磁盘访问授权失效（cdhash 变了），需要在系统设置里删掉重加。失效时日志会打「警告：读不到 DisplayLink 偏好」和状态行 `prefsErr`（2026-12-16 加）。
- **不要在没读 `docs/parameters.md` 的情况下调参数**：每个值都有实测依据，改前先看代价一栏。
- 验证必须在真实链路：`pmset displaysleepnow` + `caffeinate -u -d -t` 自动唤醒，或让 Kent 自然熄屏。不接受只在代码层推断就宣称修好。
- 报告结论时给日志时间戳，不要只给"已修复"。

## 环境事实

- 目标机器：Kent 的 MacBook Air（M5，2026-12 起为 macOS 27.2，DisplayLink Manager 18.0.13（12-14 升级；熄屏 30 秒左右能自己恢复约 13 秒，熄屏十几分钟以上仍只回一块，必须重启进程，见 parameters.md 12-14/12-16 两节）），FlipGo 双屏走 DisplayLink（Hybrid Dock，USB `17e9:6000`，DL-6xxx 系），是唯一使用场景。
- 守护进程由 launchd 常驻，日志 `~/Library/Logs/dl-wake-fix.log`，只在状态变化时写行。
- 暂停开关：`touch ~/Library/Scripts/dl-wake-fix/disabled`。只挡住重启 DisplayLink，缩放修正和窗口还原照常运行；要评估 DisplayLink 新版本的原生表现，用 `launchctl bootout gui/$(id -u)/com.kent.dl-wake-fix` 整个停掉，测完 `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.kent.dl-wake-fix.plist` 恢复。
- `dl-winlayout` 的 `save` / `restore` / `check` 可以手动调用做验证，不会改授权。

## 排障先看这两条

- 两块屏同时黑：先查 ControlCenter 日志里有没有 `User clicked module header button to stop all shared streams`，再看 DisplayLink 偏好 `EnabledDisplays` 是否被置 0。这是用户点了「停止所有共享」，不是驱动 bug。
- 某块屏以 `FlipGo-D (25616#EH0900000)` 身份、1280×1600 反复出现：显示器主控卡在过渡 EDID，只能拔显示器电源复位，重启软件无效。

## 测试注意

- 守护进程改完后，要先重启一次 DisplayLink 让显示器换新编号再测：常驻进程读不到启动后新建的显示器的模式，刚重启守护进程就测会测出假阳性（2026-12-03）。

## 已知限制（不要当成 bug 去修）

- 匹配窗口靠「App + 窗口标题」，标题变化的窗口可能对不上，保持原位不动属预期。
- 最小化、全屏、其他桌面空间的窗口不处理。
- 熄屏前最后 15 秒内挪动的窗口会被还原到挪动前的位置。
- 用户关掉屏幕要在 DisplayLink Manager 里关，守护进程会读 `EnabledDisplays` 并跳过；只是物理断开某块面板则仍会被当作缺屏。
