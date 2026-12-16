// Shows 👍 / 👎 beside the right-click menu in apps that leave macOS Services out of that menu. Electron apps do,
// including the Claude desktop app. A click on a thumb closes the menu, then presses the matching Service's keyboard
// shortcut (⌃⌥⌘↑ or ⌃⌥⌘↓), so the Service saves the selected text the same way it does from any other app's menu.
// It also answers ratings.py on helper.sock with the selected text and the text on each side of it.
// It needs Accessibility (System Settings > Privacy & Security) to watch clicks, press keys and read the selection.
import Cocoa

// A selection request can outlive curl's timeout. Keep a closed socket local to that request.
func suppressBrokenPipe(_ client: Int32) -> Bool {
    var enabled: Int32 = 1
    return setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
}

let dir = NSString(string: "~/Library/Application Support/Highlight Feedback").expandingTildeInPath
let logPath = dir + "/helper.log"
let log: FileHandle? = {
    if !FileManager.default.fileExists(atPath: logPath) { FileManager.default.createFile(atPath: logPath, contents: nil) }
    return FileHandle(forWritingAtPath: logPath)
}()
func note(_ s: String) {
    log?.seekToEndOfFile()
    log?.write("\(ISO8601DateFormatter().string(from: Date())) \(s)\n".data(using: .utf8)!)
}

// Cocoa measures y upwards. Prefer the left of the menu, then above the click, then below it.
func panelOrigin(at cursor: NSPoint, size: NSSize, within frame: NSRect) -> NSPoint {
    var x = cursor.x - size.width - 6
    var y = cursor.y - size.height + 4
    if x < frame.minX {
        x = cursor.x
        y = cursor.y + 8
        if y + size.height > frame.maxY {
            y = cursor.y - size.height - 8
        }
    }
    return NSPoint(x: max(frame.minX, min(x, frame.maxX - size.width)),
                   y: max(frame.minY, min(y, frame.maxY - size.height)))
}

final class Helper {
    let panel: NSPanel
    let buttons: [NSTextField]
    var tap: CFMachPort?
    var electron: [String: Bool] = [:]
    var asked = false

    init() {
        let size = NSSize(width: 92, height: 34)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true   // clicks are taken by the event tap, before the open menu can swallow them
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .menu
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 8
        bg.layer?.masksToBounds = true
        buttons = ["👍", "👎"].enumerated().map { i, s in
            let f = NSTextField(labelWithString: s)
            f.font = .systemFont(ofSize: 20)
            f.alignment = .center
            f.frame = NSRect(x: CGFloat(i) * size.width / 2, y: 4, width: size.width / 2, height: 26)
            return f
        }
        buttons.forEach(bg.addSubview)
        panel.contentView = bg
    }

    // --- which apps need it ---------------------------------------------------------------------------------

    func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        if let known = electron[url.path] { return known }
        let yes = FileManager.default.fileExists(atPath: url.appendingPathComponent(
            "Contents/Frameworks/Electron Framework.framework").path)
        electron[url.path] = yes
        return yes
    }

    /// The app owning the topmost window under a point (CG coordinates, top-left origin).
    func appAt(_ p: CGPoint) -> NSRunningApplication? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowLayer as String] as? Int ?? 1) == 0 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(p),
               let pid = w[kCGWindowOwnerPID as String] as? pid_t {
                return NSRunningApplication(processIdentifier: pid)
            }
        }
        return NSWorkspace.shared.frontmostApplication
    }

    /// true/false when the app says whether text is selected, nil when it can't tell (then the panel shows).
    /// Asked before the click reaches the app, while its main thread is still free to answer.
    func hasSelection(_ app: NSRunningApplication) -> Bool? {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.15)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)   // Chromium's tree
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              var el = focused else { return nil }
        let deadline = Date().addingTimeInterval(0.4)
        for _ in 0..<12 where Date() < deadline {
            let e = el as! AXUIElement
            AXUIElementSetMessagingTimeout(e, 0.15)
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXSelectedTextAttribute as CFString, &v) == .success,
               let s = v as? String, !s.isEmpty { return true }
            // Web content (Chromium, WebKit) reports its selection as a text-marker range.
            var range: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, "AXSelectedTextMarkerRange" as CFString, &range) == .success, let r = range {
                var str: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(e, "AXStringForTextMarkerRange" as CFString, r, &str) == .success,
                   let s = str as? String {
                    return !s.isEmpty
                }
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXParentAttribute as CFString, &parent) == .success, let p = parent else { break }
            el = p
        }
        return nil
    }

    // --- the panel ------------------------------------------------------------------------------------------

    func show(at p: CGPoint) {
        // Cocoa coordinates have their origin at the bottom left of the main screen.
        let h = NSScreen.screens.first?.frame.height ?? 0
        let cursor = NSPoint(x: p.x, y: h - p.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main else { return }
        panel.setFrameOrigin(panelOrigin(at: cursor, size: panel.frame.size, within: screen.visibleFrame))
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    /// Which button a click (CG coordinates) is on: "up", "down" or nil.
    func button(at p: CGPoint) -> String? {
        guard panel.isVisible else { return nil }
        let h = NSScreen.screens.first?.frame.height ?? 0
        let q = NSPoint(x: p.x, y: h - p.y), f = panel.frame
        guard f.contains(q) else { return nil }
        return q.x < f.midX ? "up" : "down"
    }

    func press(_ key: CGKeyCode, _ flags: CGEventFlags) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    func rate(_ rating: String) {
        press(53, [])   // Escape closes the app's menu, which is still open: the click never reached it
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let arrow: CGKeyCode = rating == "up" ? 126 : 125
            self.press(arrow, [.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn, .maskNumericPad])
        }
    }

    // --- events ---------------------------------------------------------------------------------------------

    func handle(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
        case .rightMouseDown:
            hide()
            let p = event.location
            if let app = appAt(p) {   // Chromium builds its web tree only once asked; this gives it the menu's time
                DispatchQueue.global().async { Selection.wake(app.processIdentifier) }
            }
            if let app = appAt(p), isElectron(app) {
                let sel = hasSelection(app)
                if sel != false { show(at: p) }
            }
        case .leftMouseDown:
            if let b = button(at: event.location) {
                hide()
                DispatchQueue.main.async { self.rate(b) }
                return nil   // the click is ours
            }
            hide()
        case .keyDown, .otherMouseDown:
            hide()
        default:
            break
        }
        return event
    }

    func start() {
        let types: [CGEventType] = [.rightMouseDown, .leftMouseDown, .otherMouseDown, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                eventsOfInterest: mask, callback: { _, type, event, info in
            let h = Unmanaged<Helper>.fromOpaque(info!).takeUnretainedValue()
            if let out = h.handle(type, event) { return Unmanaged.passUnretained(out) }
            return nil
        }, userInfo: me)
        guard let tap else {
            if !asked {   // macOS's own prompt, once; then wait for the switch to be turned on
                note("no event tap: Accessibility not granted; asking")
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                AXIsProcessTrustedWithOptions(opts)
                asked = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.start() }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        note("started")
    }
}

// --- the text around the selection, for ratings.py -----------------------------------------------------------------------

enum Selection {
    static let around = 600   // characters of text taken on each side of the selection

    static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func param(_ e: AXUIElement, _ name: String, _ p: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(e, name as CFString, p, &v) == .success ? v : nil
    }

    static func element(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func marker(_ v: CFTypeRef?) -> AXTextMarker? {
        guard let v, CFGetTypeID(v) == AXTextMarkerGetTypeID() else { return nil }
        return (v as! AXTextMarker)
    }

    static func wake(_ pid: pid_t) {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    /// What Accessibility says about the selection in the front app: its text, up to `around` characters shown
    /// before and after it ("before", "after"). {"error": ...} when it can't tell.
    static func describe() -> [String: Any] {
        guard let front = NSWorkspace.shared.frontmostApplication else { return ["error": "no front app"] }
        let ax = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)   // Chromium, Electron
        let start = Date()
        var enhanced = false
        while true {
            if let found = find(ax) { return found }
            let waited = Date().timeIntervalSince(start)
            if waited > 1.5 { return ["error": "no selection found in \(front.localizedName ?? "the front app")"] }
            if waited > 0.5 && !enhanced {   // what VoiceOver sets; Chrome may wait for it to fill in its web tree
                AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                enhanced = true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// The selection, found from the focused element up.
    static func find(_ ax: AXUIElement) -> [String: Any]? {
        var el = element(attr(ax, kAXFocusedUIElementAttribute as String))
        for _ in 0..<40 {
            guard let e = el else { return nil }
            AXUIElementSetMessagingTimeout(e, 0.5)
            // Web content (Chromium, WebKit) reports its selection as a text-marker range.
            if let r = attr(e, "AXSelectedTextMarkerRange"), CFGetTypeID(r) == AXTextMarkerRangeGetTypeID(),
               let s = param(e, "AXStringForTextMarkerRange", r) as? String, !s.isEmpty {
                return web(e, r as! AXTextMarkerRange, s)
            }
            if let s = attr(e, kAXSelectedTextAttribute as String) as? String, !s.isEmpty {
                var out: [String: Any] = ["how": "text", "text": s]
                var range = CFRange()
                if let v = attr(e, kAXValueAttribute as String) as? String, let rv = attr(e, kAXSelectedTextRangeAttribute as String),
                   CFGetTypeID(rv) == AXValueGetTypeID(), AXValueGetValue(rv as! AXValue, .cfRange, &range) {
                    let ns = v as NSString, end = range.location + range.length
                    if range.location >= 0, end <= ns.length {
                        let from = max(0, range.location - around)
                        out["before"] = ns.substring(with: NSRange(location: from, length: range.location - from))
                        out["after"] = ns.substring(with: NSRange(location: end, length: min(around, ns.length - end)))
                    }
                }
                return out
            }
            el = element(attr(e, kAXParentAttribute as String))
        }
        return nil
    }

    static func web(_ el: AXUIElement, _ range: AXTextMarkerRange, _ text: String) -> [String: Any] {
        var area = el   // the web area holding the selection: its own start and end bound the page's text
        var up: AXUIElement? = el
        for _ in 0..<80 {
            guard let e = up else { break }
            if attr(e, kAXRoleAttribute as String) as? String == "AXWebArea" { area = e; break }
            up = element(attr(e, kAXParentAttribute as String))
        }
        let a = AXTextMarkerRangeCopyStartMarker(range), b = AXTextMarkerRangeCopyEndMarker(range)
        var out: [String: Any] = ["how": "web", "text": text]
        if let s = marker(attr(area, "AXStartTextMarker")),
           let t = param(area, "AXStringForTextMarkerRange", AXTextMarkerRangeCreate(nil, near(area, a, -around) ?? s, a)) as? String {
            out["before"] = String(t.suffix(around))
        }
        if let s = marker(attr(area, "AXEndTextMarker")),
           let t = param(area, "AXStringForTextMarkerRange", AXTextMarkerRangeCreate(nil, b, near(area, b, around) ?? s)) as? String {
            out["after"] = String(t.prefix(around))
        }
        return out
    }

    /// The marker `by` characters from m (clamped to the page), when the page can count; nil when it can't.
    static func near(_ area: AXUIElement, _ m: AXTextMarker, _ by: Int) -> AXTextMarker? {
        guard let i = param(area, "AXIndexForTextMarker", m) as? Int else { return nil }
        return marker(param(area, "AXTextMarkerForIndex", max(0, i + by) as CFNumber))
    }

    /// Answers every request on a Unix socket (HTTP) with describe() as JSON.
    static func serve(at path: String) {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard fd >= 0, bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { note("no socket at \(path)"); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { note("no socket at \(path): errno \(errno)"); return }
        Thread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                guard suppressBrokenPipe(c) else { close(c); continue }
                var wait = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
                var got = [UInt8](), buf = [UInt8](repeating: 0, count: 4096)
                while !got.suffix(4).elementsEqual([13, 10, 13, 10]) && got.count < 65536 {   // the request's head
                    let n = read(c, &buf, buf.count)
                    if n <= 0 { break }
                    got += buf[0..<n]
                }
                let body = (try? JSONSerialization.data(withJSONObject: describe())) ?? Data("{}".utf8)
                let head = "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
                let reply = Data(head.utf8) + body
                reply.withUnsafeBytes { p in
                    var sent = 0
                    while sent < p.count {
                        let n = write(c, p.baseAddress! + sent, p.count - sent)
                        if n <= 0 { break }
                        sent += n
                    }
                }
                close(c)
            }
        }.start()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let helper = Helper()
helper.start()
Selection.serve(at: dir + "/helper.sock")
app.run()
