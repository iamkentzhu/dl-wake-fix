// 亮屏后检查 DisplayLink 外接屏数量，不足则重启 DisplayLinkUserAgent 触发全量重建
// 背景：DisplayLink 熄屏时重建虚拟屏撞上睡眠窗口失败(kr=0x5)且不重试，导致亮屏后 FlipGo 一块屏挂空
import AppKit
import IOKit

let expected = 2
let log = FileHandle(forWritingAtPath: NSHomeDirectory() + "/Library/Logs/dl-wake-fix.log")
    ?? { FileManager.default.createFile(atPath: NSHomeDirectory() + "/Library/Logs/dl-wake-fix.log", contents: nil)
         return FileHandle(forWritingAtPath: NSHomeDirectory() + "/Library/Logs/dl-wake-fix.log")! }()
let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
func say(_ s: String) {
    log.seekToEndOfFile()
    log.write("\(fmt.string(from: Date())) \(s)\n".data(using: .utf8)!)
}

func externalCount() -> Int {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    return ids.prefix(Int(n)).filter { CGDisplayIsBuiltin($0) == 0 }.count
}

func dockPresent() -> Bool {
    // USB 匹配规则不允许只给 idVendor，所以遍历后自己比对
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return false }
    defer { IOObjectRelease(it) }
    var found = false
    while case let s = IOIteratorNext(it), s != 0 {
        if let v = IORegistryEntryCreateCFProperty(s, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int, v == 0x17e9 { found = true }
        IOObjectRelease(s)
    }
    return found
}

// 窗口布局交给独立二进制 dl-winlayout（辅助功能授权绑定其 cdhash，本文件改动不影响授权）
// 用 disclaim 方式 spawn：否则 TCC 按父进程 dl-wake-fix 判权限，子进程拿不到授权
typealias DisclaimFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
let disclaim = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
    .map { unsafeBitCast($0, to: DisclaimFn.self) }

func winlayout(_ cmd: String) {
    let path = NSHomeDirectory() + "/Library/Scripts/dl-wake-fix/dl-winlayout"
    var attr: posix_spawnattr_t?; posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
    _ = disclaim?(&attr, 1)
    var fa: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&fa); defer { posix_spawn_file_actions_destroy(&fa) }
    var fds: [Int32] = [0, 0]; pipe(&fds)
    posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
    posix_spawn_file_actions_addclose(&fa, fds[0])
    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup(cmd), nil]
    defer { argv.forEach { free($0) } }
    let rc = posix_spawn(&pid, path, &fa, &attr, argv, environ)
    close(fds[1])
    guard rc == 0 else { close(fds[0]); say("winlayout \(cmd) spawn failed rc=\(rc)"); return }
    // 最多等 5 秒：辅助功能调用卡住会把守护进程一起拖住，缺屏检测跟着停摆（2026-12-16 评审）。
    // 子进程输出只有几行，管道不会写满，所以先等到退出再读，不会死锁
    var st: Int32 = 0, exited = false
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        if waitpid(pid, &st, WNOHANG) == pid { exited = true; break }
        usleep(50_000)
    }
    if !exited {
        kill(pid, SIGKILL); waitpid(pid, &st, 0); close(fds[0])
        say("winlayout \(cmd) 超过 5 秒未返回，已终止")
        return
    }
    let out = String(data: FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile(), encoding: .utf8) ?? ""
    // save 每 15s 一次，日志只记失败；restore 全记
    if cmd == "restore" || st != 0 {
        out.split(separator: "\n").forEach { say("winlayout \(cmd): \($0)") }
    }
}

func screenLocked() -> Bool {
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

let layoutPath = NSHomeDirectory() + "/Library/Scripts/dl-wake-fix/layout.json"
// 记录前留备份，读到空窗口列表（锁屏/切换用户等）时回退，避免覆盖有效布局
func saveLayout() {
    let backup = FileManager.default.contents(atPath: layoutPath)
    winlayout("save")
    let now = FileManager.default.contents(atPath: layoutPath)
    if let b = backup, let n = now, String(data: n, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "[]" {
        try? b.write(to: URL(fileURLWithPath: layoutPath)); say("empty layout discarded")
    }
}

// DisplayLink 里被用户（或"停止所有共享"）禁用的屏数。这类缺屏重启救不回来，反复重启只会添乱
// 直接读 plist 文件而非 UserDefaults：DisplayLink 是沙盒应用，偏好在它的容器里
let dlPrefs = NSHomeDirectory() + "/Library/Containers/com.displaylink.DisplayLinkUserAgent/Data/Library/Preferences/com.displaylink.DisplayLinkUserAgent.plist"
// 读不到（未授完全磁盘访问权限、DisplayLink 改了结构）与"用户没关屏"原来都返回 0，保护会静默失效。
// 单独记一个标志，状态行标 prefsErr，启动时记一条警告（2026-12-16 评审）
var prefsReadFailed = false
func disabledByUser() -> Int {
    guard let d = NSDictionary(contentsOfFile: dlPrefs),
          let e = d["EnabledDisplays"] as? [String: Any] else {
        prefsReadFailed = true
        return 0
    }
    prefsReadFailed = false
    return e.values.filter { ($0 as? Bool) == false || ($0 as? Int) == 0 }.count
}

// DisplayLinkUserAgent 的 PID 列表（一次 pgrep）
func agentPIDs() -> [pid_t] {
    let p = Process(); p.launchPath = "/usr/bin/pgrep"; p.arguments = ["-u", String(getuid()), "-x", "DisplayLinkUserAgent"]  // 只认当前用户的进程（快速切换用户时其他会话也有一份）
    let pipe = Pipe(); p.standardOutput = pipe
    try? p.run(); p.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return out.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

// 布局摘要："bundle@屏幕" 列表，屏幕按窗口顶边中点所在的显示器判定
func layoutSummary(_ data: Data?) -> String {
    guard let d = data, let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return "unreadable" }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &n)
    let items: [String] = arr.map { w in
        let b = (w["bundle"] as? String ?? "?").split(separator: ".").last.map(String.init) ?? "?"
        let x = w["x"] as? Double ?? 0, y = w["y"] as? Double ?? 0, wd = w["w"] as? Double ?? 0
        let pt = CGPoint(x: x + wd / 2, y: y + 10)
        // 熄屏时 active 列表为空，所以用 online 列表（屏幕熄了仍在）判定所在屏
        let scr = ids.prefix(Int(n)).first { CGDisplayBounds($0).contains(pt) }
        let tag = scr.map { CGDisplayIsBuiltin($0) != 0 ? "builtin" : "ext\(Int(CGDisplayBounds($0).minX))" } ?? "offscreen"
        return "\(b)@\(tag)"
    }
    return "\(arr.count) windows: " + items.joined(separator: " ")
}

// FlipGo 面板被设成 HiDPI（2560 像素按 1280×800@2x 显示）时切回原生 1x。
// 长熄屏后 D2 先以 1280×800 兜底模式出现，macOS 按它定了 2x，面板重建好后不会改回（2026-11-23 09:15 实测）。
// 只认 FlipGo（vendor 19083），其他外接屏的 HiDPI 可能是有意设置。
// 12-03 起不再限定还原窗口：那次 2x 出现时 35 秒窗口内没有触发，FlipGo 上的 HiDPI 一律视为异常。
// 找不到原生模式等跳过原因写日志（同一原因只记一次），便于下次定位
let flipgoVendor: UInt32 = 19083
var lastScaleSkip = ""
@discardableResult func fixScaling() -> Bool {
    var fixed = false
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    var skip = ""
    for id in ids.prefix(Int(n)) where CGDisplayVendorNumber(id) == flipgoVendor {
        guard let cur = CGDisplayCopyDisplayMode(id), cur.width != cur.pixelWidth else { continue }
        let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] ?? []
        guard let native = modes.first(where: { $0.width == cur.pixelWidth && $0.pixelWidth == cur.pixelWidth && $0.height == cur.pixelHeight }) else {
            skip += "display \(id) \(cur.width)x\(cur.height)@2x no native mode among \(modes.map { "\($0.width)/\($0.pixelWidth)" }); "
            continue
        }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { skip += "display \(id) begin config failed; "; continue }
        CGConfigureDisplayWithDisplayMode(cfg, id, native, nil)
        let rc = CGCompleteDisplayConfiguration(cfg, .permanently)
        fixed = true
        say("scaling: display \(id) was \(cur.width)x\(cur.height)@2x, set \(native.width)x\(native.height)@1x rc=\(rc.rawValue)")
    }
    if skip != lastScaleSkip { if !skip.isEmpty { say("scaling skipped: \(skip)") }; lastScaleSkip = skip }
    return fixed
}

// 常驻进程读不到守护进程启动后新建的显示器的模式：DisplayLink 重建屏幕后，CGDisplayCopyDisplayMode 返回 nil、
// 模式列表为空，只有 bounds 会更新；新起的进程读得正常（2026-12-03 11:03 实测）。所以缩放检查放到子进程
// （本程序带 fix-scaling 参数）里做，守护进程只看 FlipGo 的编号和 bounds，有变化才拉起一次。
// 退出码 10 表示切过 1x
if CommandLine.arguments.dropFirst().first == "fix-scaling" { exit(fixScaling() ? 10 : 0) }

func scalingSignature() -> String {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    return ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) == flipgoVendor }
        .map { "\($0):\(Int(CGDisplayBounds($0).width))x\(Int(CGDisplayBounds($0).height))" }.joined(separator: ",")
}
// 用 posix_spawn + waitpid：Process.waitUntilExit 会转主 runloop，定时器会重入
func fixScalingFresh() -> Bool {
    let path = CommandLine.arguments[0]
    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("fix-scaling"), nil]
    defer { argv.forEach { free($0) } }
    guard posix_spawn(&pid, path, nil, nil, argv, environ) == 0 else { say("fix-scaling spawn failed"); return false }
    // 同样限 5 秒，卡住就杀掉，别让它拖住每秒的缺屏检测（2026-12-16 评审）
    var st: Int32 = 0, exited = false
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
        if waitpid(pid, &st, WNOHANG) == pid { exited = true; break }
        usleep(50_000)
    }
    if !exited { kill(pid, SIGKILL); waitpid(pid, &st, 0); say("fix-scaling 超过 5 秒未返回，已终止"); return false }
    return (st >> 8) & 0xff == 10
}

// 重启锁：Process.waitUntilExit 会转主 runloop，1s 定时器在等待期间重入。
// 锁只覆盖"杀进程并等它退出"；防重复重启靠调用前设置的 10s 冷却。
var restarting = false
var launcher: Process? = nil

// 按 PID 等旧进程退出，而非按进程名：DisplayLink 自带的重启助手会在旧进程退出后
// 0.2s 内把它重新拉起，按名字轮询看不到这个空档，会一直等到上限
// （2026-11-03 09:40 实测因此空等 9.5s，两块屏 1.5s 就绪了窗口却晚 8s 才归位）。
// 若旧进程退出后已有新实例在跑（被助手拉起），就不再 open。
func restartAgent() {
    guard !restarting else { return }
    restarting = true
    defer { restarting = false }
    let t0 = Date()
    let old = agentPIDs()
    for pid in old { kill(pid, SIGTERM) }
    // 每 50ms 用 kill(pid, 0) 检查，最多 5 秒（实测正常清理 0.3~1.4s）
    while old.contains(where: { kill($0, 0) == 0 }) && Date().timeIntervalSince(t0) < 5 {
        Thread.sleep(forTimeInterval: 0.05)
    }
    // 5 秒还没退出就放弃：此时再 open 只会激活卡住的旧进程，交给下一次检查重试
    guard !old.contains(where: { kill($0, 0) == 0 }) else {
        say("restart: old agent did not exit within 5s, giving up this round")
        return
    }
    let gone = String(format: "%.1f", Date().timeIntervalSince(t0))
    let now = agentPIDs().filter { !old.contains($0) }
    if !now.isEmpty {
        say("restart: old agent exited in \(gone)s, already relaunched by DisplayLink (pid \(now[0]))")
        return
    }
    let o = Process(); o.launchPath = "/usr/bin/open"; o.arguments = ["-g", "-a", "DisplayLink Manager"]
    try? o.run()
    launcher = o
    say("restart: old agent exited in \(gone)s, relaunched via open")
}

// 轮询 1s。唤醒路径：醒来后给第一块屏 3s，仍缺屏立刻重启。慢速路径（拔插等）：缺屏持续 10s 才动手。
// 冷却 10s；恢复后立刻清零冷却，让"刚恢复又掉"能马上重试；重启次数在双屏稳定 10s 后才清零，单轮最多连续 3 次
// 不用 screensDidWakeNotification：命令行进程收不到该通知（2026-10-09 实测）
// DisplayLink 面板里有屏被关掉（用户关闭，或菜单栏「停止所有共享」触发）时不重启，只记日志
// 窗口：出异常时冻结布局，恢复且解锁后在第 2/5/10/20/30 秒还原，35 秒后才恢复记录
// 暂停：touch ~/Library/Scripts/dl-wake-fix/disabled
let disabledFlag = NSHomeDirectory() + "/Library/Scripts/dl-wake-fix/disabled"
var bad = 0
var cooldownUntil = Date.distantPast
var restarts = 0
var lastState = ""
var wasAsleep = false
var dockAtSleep = false  // 熄屏那一刻扩展坞是否在线；不在线说明醒来时是新插的坞，DisplayLink 需要十几秒初始化
var needRestore = false  // 外接屏出过异常（熄屏/缺屏/坞离线）后置位，解锁且两屏齐全时还原
var saveAfter = Date()   // 还原后一段时间不记录，避免把错乱布局存下来
var frozen: Data? = nil  // 出异常时冻结的布局；还原期间每次都先写回 layout.json，防止被错误位置覆盖
var logNextSave = false  // 还原窗口结束后的第一次记录写入日志，作为"还原后"布局
var lastSave = Date.distantPast
var healthySince: Date? = nil  // 重启后双屏恢复的时刻；稳定 10 秒后才清零重启次数
var scaleSig = ""        // 上次检查缩放时 FlipGo 的编号和尺寸
let wakeGrace = 3.0       // 亮屏后给 DisplayLink 自己恢复的时间。18.0.13 自恢复要 13 秒且中间 1→0→2 两次重建，比直接重启慢，故改回 3 秒（2026-12-14 实测）
var wakeGraceUntil = Date.distantPast
// 每进入一次熄屏就递增。延迟任务（唤醒重启、多轮还原）执行前核对，期间又熄屏就作废，
// 免得旧任务参与新一轮恢复、在已经熄屏的情况下重启或挪窗口（2026-12-16 评审）
var epoch = 0
Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    if restarting { return }
    let off = FileManager.default.fileExists(atPath: disabledFlag)
    let asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0, dock = dockPresent(), c = externalCount()
    let locked = screenLocked()
    let userOff = disabledByUser()
    let state = "asleep=\(asleep) dock=\(dock) externals=\(c) locked=\(locked)" + (prefsReadFailed ? " prefsErr" : "") + (userOff > 0 ? " userOff=\(userOff)" : "") + (off ? " (disabled)" : "")
    if state != lastState { say(state); lastState = state }
    // 熄屏是唯一的触发源。17.x 醒来后不会自己补建 D1；18.0.13 会自己恢复，但要 8～15 秒（2026-12-14 实测 3 轮），
    // 所以先等 wakeGrace 秒让 DisplayLink 自己来，仍缺屏再重启；等待期间慢速路径也不出手，免得打断它
    if wasAsleep && !asleep {
        wasAsleep = false
        wakeGraceUntil = Date().addingTimeInterval(wakeGrace)
        let ep = epoch
        DispatchQueue.main.asyncAfter(deadline: .now() + wakeGrace) {
            guard ep == epoch else { return }  // 等待期间又熄屏：本轮作废，交给下一次唤醒
            if !off, dockAtSleep, !restarting, dockPresent(), externalCount() < expected, disabledByUser() == 0,
               Date() > cooldownUntil, restarts < 3, !FileManager.default.fileExists(atPath: disabledFlag) {
                restarts += 1; bad = 0
                say("woke with externals=\(externalCount()) < \(expected), restarting (#\(restarts))")
                cooldownUntil = Date().addingTimeInterval(10)
                restartAgent()
            }
        }
    }
    if asleep && !wasAsleep { dockAtSleep = dock; epoch += 1 }
    if asleep { wasAsleep = true }
    let healthy = !asleep && dock && c >= expected - userOff
    if !healthy && !needRestore {
        needRestore = true
        // 只在记录已恢复正常时冻结；还原窗口内再次异常则沿用上一份冻结，不拿半成品覆盖
        if Date() > saveAfter || frozen == nil {
            frozen = FileManager.default.contents(atPath: layoutPath)
            say("froze layout: \(layoutSummary(frozen))")
        }
    }
    // FlipGo 编号或尺寸变化时检查缩放（子进程里做，见 fixScalingFresh）。切过 1x 说明这块屏刚以 2x 存在过，macOS 已把放不下的窗口挤到别的屏
    // （2026-12-03 实测），按缺屏处理：冻结此前的布局并走一遍还原
    var scaled = false
    if healthy { let sig = scalingSignature(); if sig != scaleSig { scaleSig = sig; scaled = fixScalingFresh() } }
    if scaled && !needRestore {
        needRestore = true
        if Date() > saveAfter || frozen == nil {
            frozen = FileManager.default.contents(atPath: layoutPath)
            say("froze layout (scaling): \(layoutSummary(frozen))")
        }
    }
    if healthy && !locked && needRestore {
        // 熄屏时 DisplayLink 会销毁两块虚拟屏，macOS 把窗口挪走；屏幕回来且解锁后按冻结的布局还原。
        // Electron 应用（Codex、Paseo）的窗口可能晚几秒才回到窗口列表，所以多轮还原（2026-10-26 实测漏挪）
        needRestore = false
        say("healthy & unlocked, restoring window layout")
        saveAfter = Date().addingTimeInterval(35)
        logNextSave = true
        // 新一次恢复：清空"已摆过的窗口"记录，之后每个窗口只摆一次，用户再拖不会被拽回
        try? FileManager.default.removeItem(atPath: layoutPath + ".done")
        let restoreEpoch = epoch
        for delay in [2.0, 5, 10, 20, 30] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard restoreEpoch == epoch else { return }  // 期间又熄屏：这一轮还原作废，不用旧布局覆盖
                if let f = frozen { try? f.write(to: URL(fileURLWithPath: layoutPath)) }
                winlayout("restore")
            }
        }
    }
    if healthy && !locked && !needRestore && Date() > saveAfter && Date().timeIntervalSince(lastSave) >= 15 {
        lastSave = Date(); saveLayout()
        if logNextSave {
            logNextSave = false
            say("layout after restore: \(layoutSummary(FileManager.default.contents(atPath: layoutPath)))")
        }
    }
    if off || asleep || !dock { bad = 0; restarts = 0; return }
    if c >= expected - userOff {
        if restarts > 0 {
            if healthySince == nil {
                healthySince = Date()
                say("recovered externals=\(c) after \(restarts) restart(s)")
                cooldownUntil = Date.distantPast  // "假恢复"（刚回来又掉）应立刻重试
            } else if Date().timeIntervalSince(healthySince!) >= 10 {
                restarts = 0  // 稳定 10 秒才清零：否则"建-掉-建-掉"每次都清零，3 次上限永远不生效
            }
        }
        bad = 0; return
    }
    healthySince = nil
    if userOff > 0 { bad = 0; return }  // 用户禁用的屏不是故障，交给 DisplayLink 面板处理
    bad += 1  // 1s 一次
    guard bad >= 10, Date() > cooldownUntil, Date() > wakeGraceUntil, restarts < 3 else { return }
    restarts += 1
    say("externals=\(c) < \(expected), restarting DisplayLinkUserAgent (#\(restarts))")
    cooldownUntil = Date().addingTimeInterval(10)
    bad = 0
    restartAgent()
}
// 启动时先读一次偏好：权限失效要立刻能看见，而不是等到用户关屏时才发现保护没生效
_ = disabledByUser()
if prefsReadFailed { say("警告：读不到 DisplayLink 偏好（需要完全磁盘访问权限），用户关屏保护失效") }
say("started")
RunLoop.main.run()
