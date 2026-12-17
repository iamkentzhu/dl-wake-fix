// dl-winlayout save|restore|check — 记录/还原各 App 窗口位置（辅助功能 API）
// 单独成二进制：辅助功能授权绑定 cdhash，守护逻辑改动不应让授权失效
import AppKit
import ApplicationServices

let store = NSHomeDirectory() + "/Library/Scripts/dl-wake-fix/layout.json"
// 本次恢复中已处理过的窗口（pid:窗口号），每次恢复开始时由守护进程删除。
// 一个窗口每次恢复只摆一次：之后用户手动拖动不再被拽回（2026-12-03 发现多轮还原和用户抢窗口）
let doneStore = store + ".done"

@_silgen_name("_AXUIElementGetWindow") func _AXUIElementGetWindow(_ e: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError
func windowKey(_ e: AXUIElement) -> String? {
    var pid: pid_t = 0, wid: CGWindowID = 0
    guard AXUIElementGetPid(e, &pid) == .success, _AXUIElementGetWindow(e, &wid) == .success, wid != 0 else { return nil }
    return "\(pid):\(wid)"
}

struct Win: Codable { var bundle: String; var title: String; var x, y, w, h: Double }

func attr<T>(_ e: AXUIElement, _ k: String) -> T? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v as? T : nil
}
func frame(_ w: AXUIElement) -> CGRect? {
    guard let p: AXValue = attr(w, kAXPositionAttribute), let s: AXValue = attr(w, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p, .cgPoint, &pt); AXValueGetValue(s, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

// 每个普通 App 的可移动窗口（排除最小化、全屏、非标准窗口）
func currentWindows() -> [(bundle: String, title: String, el: AXUIElement, f: CGRect)] {
    var out: [(String, String, AXUIElement, CGRect)] = []
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        guard let b = app.bundleIdentifier else { continue }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let wins: [AXUIElement] = attr(ax, kAXWindowsAttribute) else { continue }
        for w in wins {
            if (attr(w, kAXSubroleAttribute) as String?) != kAXStandardWindowSubrole { continue }
            if (attr(w, kAXMinimizedAttribute) as Bool?) == true { continue }
            if (attr(w, "AXFullScreen") as Bool?) == true { continue }
            guard let f = frame(w), f.width > 50, f.height > 50 else { continue }
            out.append((b, (attr(w, kAXTitleAttribute) as String?) ?? "", w, f))
        }
    }
    return out
}

func save() {
    let ws = currentWindows().map { Win(bundle: $0.bundle, title: $0.title, x: $0.f.minX, y: $0.f.minY, w: $0.f.width, h: $0.f.height) }
    let data = try! JSONEncoder().encode(ws)
    try! data.write(to: URL(fileURLWithPath: store + ".tmp"))
    _ = try? FileManager.default.removeItem(atPath: store)
    try! FileManager.default.moveItem(atPath: store + ".tmp", toPath: store)
    print("saved \(ws.count) windows")
}

func onAnyScreen(_ r: CGRect) -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    let c = CGPoint(x: r.midX, y: r.minY + 10)
    return ids.prefix(Int(n)).contains { CGDisplayBounds($0).contains(c) }
}

// 把目标收敛到所在屏的物理范围：先保尺寸平移到屏内，窗口比屏还大才压缩。
// 目标本身超出屏幕时 AX 设不进去，读回永远对不上，会每轮重试并和用户抢窗口
// （2026-12-16：Gemini 的基准记成 3069,-58 1274x1570，右下都超出 D2，连续 5 轮 not settled）
func clampToScreen(_ r: CGRect) -> CGRect {
    let p = CGPoint(x: r.midX, y: r.minY + 10)
    guard let f = NSScreen.screens.first(where: { $0.frame.contains(p) })?.frame else { return r }
    let w = min(r.width, f.width), h = min(r.height, f.height)
    return CGRect(x: min(max(r.minX, f.minX), f.maxX - w),
                  y: min(max(r.minY, f.minY), f.maxY - h),
                  width: w, height: h)
}

func restore() {
    guard let data = FileManager.default.contents(atPath: store),
          var saved = try? JSONDecoder().decode([Win].self, from: data) else { print("no layout"); return }
    let cur = currentWindows()
    var pending: [(AXUIElement, CGRect, Win)] = []
    var unmatched: [(bundle: String, title: String, el: AXUIElement, f: CGRect)] = []
    // 先按 bundle+标题精确匹配
    for c in cur {
        if let i = saved.firstIndex(where: { $0.bundle == c.bundle && $0.title == c.title }) {
            pending.append((c.el, c.f, saved.remove(at: i)))
        } else { unmatched.append(c) }
    }
    // 标题变了：同一 App 两边都只剩一个窗口时配对
    for c in unmatched {
        let s = saved.indices.filter { saved[$0].bundle == c.bundle }
        let u = unmatched.filter { $0.bundle == c.bundle }
        if s.count == 1 && u.count == 1 { pending.append((c.el, c.f, saved.remove(at: s[0]))) }
    }
    var done = Set((try? String(contentsOfFile: doneStore, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? [])
    var moved = 0, skipped = 0
    var toFix: [(AXUIElement, CGRect, CGRect, Win, String?)] = []
    func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 4 && abs(a.minY - b.minY) < 4 && abs(a.width - b.width) < 4 && abs(a.height - b.height) < 4
    }
    for (el, f, w) in pending {
        let key = windowKey(el)
        if let k = key, done.contains(k) { skipped += 1; continue }
        let raw = CGRect(x: w.x, y: w.y, width: w.w, height: w.h)
        guard onAnyScreen(raw) else { continue }  // 目标屏还没回来：不记 done，留给后续轮次
        let target = clampToScreen(raw)
        // 读回与原始基准一致也算到位：系统会拒绝把窗口往更负的 y 移（2026-12-17 实测 -59 都设不进去），
        // clamp 后的目标达不到，但窗口本身已在记录的位置上，不该每轮再拽一次
        if close(f, target) || close(f, raw) { if let k = key { done.insert(k) }; continue }
        var p = target.origin, s = target.size
        let pv = AXValueCreate(.cgPoint, &p)!, sv = AXValueCreate(.cgSize, &s)!
        // 先挪位置再改尺寸再挪一次：把窗口送到目标屏
        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sv)
        AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, pv)
        toFix.append((el, target, raw, w, key))
        moved += 1
        print("moved \(w.bundle) \"\(w.title.prefix(40))\" -> \(Int(w.x)),\(Int(w.y))")
    }
    // 跨屏时尺寸受来源屏限制（内建屏只有 1112 高），上面那次设尺寸不生效；窗口落到目标屏后
    // 等 0.5 秒单独设尺寸，再等 0.3 秒补位置（App 会自己挪一下）。2026-12-03 16:30 实测三次到位，
    // 其他顺序都不稳定。读回不对的窗口不记 done，留给后续轮次重试，避免缩小状态被存成新基准
    if !toFix.isEmpty {
        Thread.sleep(forTimeInterval: 0.5)
        for (el, t, _, _, _) in toFix { var s = t.size; AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!) }
        Thread.sleep(forTimeInterval: 0.3)
        for (el, t, _, _, _) in toFix { var p = t.origin; AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!) }
        Thread.sleep(forTimeInterval: 0.3)
        for (el, t, raw, w, key) in toFix {
            if let f = frame(el), close(f, t) || close(f, raw) { if let k = key { done.insert(k) } }
            else { print("not settled \(w.bundle) \"\(w.title.prefix(40))\" now \(frame(el).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "?"), will retry") }
        }
    }
    try? done.sorted().joined(separator: "\n").write(toFile: doneStore, atomically: true, encoding: .utf8)
    print("restored \(moved)/\(pending.count) matched, \(skipped) already handled, \(cur.count) current")
}

guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
    print("NOT_TRUSTED"); exit(2)
}
switch CommandLine.arguments.dropFirst().first {
case "save": save()
case "restore": restore()
default: print("trusted")
}
