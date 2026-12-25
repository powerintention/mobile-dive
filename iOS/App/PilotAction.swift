// Adapted for iPhone input from JuanQuenga/skydive-ios / GlideCommands.swift,
// commit 10456012c84261a648005dc594c07bde4c5a5370 (Apache-2.0).
// Copyright 2026 Raynan Wuyep and cell-use contributors.
import Foundation
import CoreFoundation
import CoreGraphics

/// Coordinates are fractions of the full upright screen.
enum PilotAction: Equatable {
    case home, spotlight, switcher, open(String)
    case tap(CGPoint)
    case hold(CGPoint, TimeInterval)
    case openLink(CGPoint)
    case drag(CGPoint, CGPoint, TimeInterval)
    case type(String)
    case key(String)

    var scrolls: Bool {
        switch self {
        case .drag, .key("pageup"), .key("pagedown"), .key("end"): return true
        default: return false
        }
    }

    var changesView: Bool {
        switch self {
        case .tap, .hold, .openLink, .drag, .home, .spotlight, .switcher, .open: return true
        case .type: return false
        case .key(let key): return !["selectall", "backspace"].contains(key)
        }
    }
}

enum PilotCommand: Equatable {
    case action(PilotAction)
    case position
    case inspect
    case wait(Double)
}

/// Only a closed vocabulary is actionable. All other input is rejected, including
/// display coordinates outside the viewport, repeat counts and arbitrary hotkeys.
struct PilotCursor {
    let width: Int
    let height: Int
    /// Where the screen is in the picture. After a fold it has bars around it.
    let area: CGRect
    private(set) var point: CGPoint?
    var holding: Bool { contact != nil }
    private var contact: (start: CGPoint, began: TimeInterval)?

    init(width: Int, height: Int, area: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
        self.width = width
        self.height = height
        self.area = area
    }

    enum Invalid: Error { case bounds, unsupported, order }

    private func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    /// The same picture with nothing under way.
    var idle: Self { Self(width: width, height: height, area: area) }
    func showing(_ area: CGRect) -> Self { Self(width: width, height: height, area: area) }

    private func axis(_ value: Any?, last: CGFloat?, limit: Int, from start: CGFloat, across length: CGFloat) throws -> CGFloat {
        let size = Double(limit) * length, origin = Double(limit) * start
        guard let value else {
            guard let last else { throw Invalid.order }
            return last
        }
        let pixel: Double
        if let n = number(value) {
            pixel = n
        } else if let axis = value as? [String:Any], axis.count == 1 {
            if let n = number(axis["absolute"]) { pixel = n }
            else if let n = number(axis["relative"]), let last { pixel = origin + last * size + n }
            else { throw Invalid.bounds }
        } else { throw Invalid.bounds }
        guard pixel >= origin, pixel < origin + size else { throw Invalid.bounds }
        return (pixel - origin) / size
    }

    private func position(_ body: [String:Any], relativeTo prior: CGPoint?) throws -> CGPoint {
        try CGPoint(x: axis(body["x"], last: prior?.x, limit: width, from: area.minX, across: area.width),
                    y: axis(body["y"], last: prior?.y, limit: height, from: area.minY, across: area.height))
    }

    /// The finger rests before it lifts, so a full-screen post or video turns
    /// only past the middle, and the first quarter or so moves nothing. A quick
    /// swipe across much of the screen means the next one.
    private static func swipe(_ from: CGPoint, _ to: CGPoint, _ time: TimeInterval) -> PilotAction {
        let way = to.y - from.y
        guard time < 0.3, (0.4..<0.72).contains(abs(way)), abs(way) > 2 * abs(to.x - from.x) else { return .drag(from, to, time) }
        let up = way < 0, start = up ? from.y : 1 - from.y
        let end = max(start - 0.72, 0.12), begin = min(max(start, end + 0.72), 0.85)
        return .drag(CGPoint(x: from.x, y: up ? begin : 1 - begin), CGPoint(x: to.x, y: up ? end : 1 - end), time)
    }

    mutating func decode(_ body: [String:Any], now: TimeInterval) throws -> PilotCommand {
        guard let kind = body["type"] as? String,
              number(body["count"] ?? 1) == 1, number(body["clicks"] ?? 1) == 1 else { throw Invalid.unsupported }
        let modifiers = try Shortcut.modifiers(body["modifiers"])
        if let contact, now - contact.began > Gesture.maxHold { throw Invalid.order }
        guard contact == nil || ["computer.move", "computer.release", "computer.inspect",
                                 "computer.sleep", "computer.wait"].contains(kind) else { throw Invalid.order }
        if kind == "computer.hotkey" || kind == "computer.press" {
            let action = try Shortcut.action(body, modifiers: modifiers)
            switch action {
            case .home, .spotlight, .switcher: point = nil
            default: break
            }
            return .action(action)
        }
        let link = modifiers == ["cmd"] && (kind == "computer.click" || kind == "computer.move")
        guard modifiers.isEmpty || link,
              ["left", "right"].contains((body["button"] as? String ?? "left").lowercased()) else { throw Invalid.unsupported }
        // What a right click is on a computer, a long press is on a phone.
        let right = (body["button"] as? String)?.lowercased() == "right"
        guard !right || (kind == "computer.click" && !link) else { throw Invalid.unsupported }
        switch kind {
        case "computer.inspect": return .inspect
        case "computer.wait", "computer.sleep":
            let seconds = number(body["duration"] ?? body["seconds"]) ?? (number(body["ms"]) ?? 250) / 1000
            return .wait(min(2, max(0, seconds)))
        case "computer.text":
            guard let text = body["text"] as? String, !text.isEmpty, text.utf8.count <= 4096,
                  !text.contains("\0"),
                  !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .privateUse })
            else { throw Invalid.unsupported }
            let prefix = "[[skydive:open:"
            if text.hasPrefix(prefix), text.hasSuffix("]]") {
                let name = String(text.dropFirst(prefix.count).dropLast(2))
                guard body.keys.allSatisfy({ ["type","text","modifiers","count","clicks"].contains($0) }),
                      LaunchName.valid(name) else { throw Invalid.unsupported }
                point = nil
                return .action(.open(name))
            }
            guard !LaunchName.reserved(text) else { throw Invalid.unsupported }
            return .action(.type(text))
        case "computer.move", "computer.click":
            let next = try position(body, relativeTo: point)
            point = next
            if kind == "computer.move" { return .position }
            return .action(link ? .openLink(next) : right ? .hold(next, Gesture.press) : .tap(next))
        case "computer.drag", "computer.hold":
            guard body["key"] == nil || body["key"] as? String == "left" else { throw Invalid.unsupported }
            let still = body["to"] == nil && (kind == "computer.hold" && body["from"] == nil || body["x"] == nil && body["y"] == nil)
            let from = try position(body["from"] as? [String:Any] ?? (still ? body : [:]), relativeTo: point)
            if still {
                contact = (from, now)
                point = from
                return .position
            }
            let to = try position(body["to"] as? [String:Any] ?? body, relativeTo: from)
            guard from != to else { throw Invalid.bounds }
            point = to
            return .action(Self.swipe(from, to, 0.22))
        case "computer.release":
            guard let start = contact, let point else { throw Invalid.order }
            let end = try position(body, relativeTo: point)
            self.contact = nil
            self.point = end
            if start.start == end { return .action(.hold(end, min(Gesture.maxHold, max(Gesture.press, now - start.began)))) }
            return .action(Self.swipe(start.start, end, min(0.55, max(0.18, now - start.began))))
        case "computer.scroll":
            let dx = number(body["dx"] ?? body["delta_x"]) ?? 0
            let dy = number(body["dy"] ?? body["delta_y"] ?? body["y"]) ?? 0
            guard dx != 0 || dy != 0 else { throw Invalid.bounds }
            let horizontal = abs(dx) > abs(dy)
            let delta = horizontal ? dx : dy
            // A quick finger loses a little distance before the page follows it.
            // More than the instructions name is a distance in pixels.
            let distance = abs(delta) <= 3 ? 0.09 : abs(delta) <= 12 ? 0.27 : abs(delta) <= 40 ? 0.70
                : min(0.70, max(0.09, abs(delta) / Double(horizontal ? width : height)))
            let (from, to) = Gesture.stroke(distance, ahead: delta < 0, sideways: horizontal, at: point)
            return .action(.drag(from, to, 0.16))
        default: throw Invalid.unsupported
        }
    }

}

/// Device navigation is explicit. Browser aliases never acquire system meaning.
private enum Shortcut {
    private static let aliases = [
        "cmd": "cmd", "command": "cmd", "meta": "cmd", "super": "cmd", "⌘": "cmd",
        "⌃": "ctrl", "⇧": "shift", "⌥": "alt",
        "ctrl": "ctrl", "control": "ctrl", "shift": "shift", "alt": "alt", "option": "alt"
    ]

    private static func folded(_ token: String) -> String {
        if token.count == 1 { return token.lowercased() }
        return token.lowercased().filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
    }

    private static func modifier(_ token: String) -> String? {
        let word = folded(token)
        if let name = aliases[word] { return name }
        for side in ["left", "right"] {
            if word.hasPrefix(side) { return aliases[String(word.dropFirst(side.count))] }
            if word.hasSuffix(side) { return aliases[String(word.dropLast(side.count))] }
        }
        return nil
    }

    private static func expand(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .replacingOccurrences(of: "⌥", with: "alt+")
    }

    static func modifiers(_ input: Any?) throws -> Set<String> {
        guard let input else { return [] }
        let tokens: [String]
        if let names = input as? [String] { tokens = names }
        else if let name = input as? String { tokens = [name] }
        else { throw PilotCursor.Invalid.unsupported }
        var result = Set<String>()
        for word in tokens {
            if let m = modifier(word) { result.insert(m); continue }
            let parts = expand(word).split { $0 == "+" || $0 == "," || $0.isWhitespace }
            guard !parts.isEmpty else { throw PilotCursor.Invalid.unsupported }
            for item in parts {
                guard let m = modifier(String(item)) else { throw PilotCursor.Invalid.unsupported }
                result.insert(m)
            }
        }
        return result
    }

    private static func parts(_ raw: String) -> [String] {
        if raw.count == 1 { return [raw] }
        var value = expand(raw).trimmingCharacters(in: .whitespaces)
        // Preserve the actual key in Cmd++ or Cmd+-, including a literal '-'.
        if value.hasSuffix("++") { value = String(value.dropLast()) + "plus" }
        if value.hasSuffix("+-") { value = String(value.dropLast()) + "minus" }
        if value.hasSuffix("--") { value = String(value.dropLast()) + "minus" }
        // Allow Command-Shift-T and Command T while keeping named keys such
        // as Page Down, new_tab and Left Bracket as single tokens.
        var parts: [String] = []
        while let split = value.firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "_" || $0.isWhitespace }),
              let m = modifier(String(value[..<split])) {
            parts.append(m)
            value = String(value[split...].drop(while: { $0 == "+" || $0 == "-" || $0 == "_" || $0.isWhitespace }))
        }
        parts.append(value)
        return parts
    }

    static func action(_ body: [String: Any], modifiers: Set<String>) throws -> PilotAction {
        guard ["name","key","keys","character"].filter({ body[$0] != nil }).count == 1,
              body["text"] == nil, body["button"] == nil else { throw PilotCursor.Invalid.unsupported }
        let press = body["type"] as? String == "computer.press"
        if let character = body["character"] as? String {
            guard press, modifiers.isEmpty, printable(character) else {
                throw PilotCursor.Invalid.unsupported
            }
            return .type(character)
        }

        var mods = modifiers
        let raw: [String]
        if let name = (body["name"] ?? body["key"]) as? String {
            raw = [name]
        } else if let keys = body["keys"] as? [String] {
            raw = keys
        } else { throw PilotCursor.Invalid.unsupported }
        guard !raw.isEmpty, raw.count <= 5, raw.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }) else {
            throw PilotCursor.Invalid.unsupported
        }
        if let navigation = navigation(raw, modifiers: modifiers, press: press) {
            guard body.keys.allSatisfy({ ["type","name","key","keys","modifiers","count","clicks"].contains($0) }) else {
                throw PilotCursor.Invalid.unsupported
            }
            return navigation
        }
        if press, let letter = body["key"] as? String, modifiers.isEmpty, printable(letter) {
            return .type(letter)
        }
        let tokens = raw.flatMap(parts)
        var ordinary: String?
        for token in tokens {
            if let m = modifier(token) { mods.insert(m); continue }
            guard ordinary == nil, !token.isEmpty else { throw PilotCursor.Invalid.unsupported }
            ordinary = folded(token)
        }
        guard var key = ordinary else { throw PilotCursor.Invalid.unsupported }
        switch key {
        case "leftbracket", "bracketleft", "openbracket", "leftsquarebracket": key = "["
        case "rightbracket", "bracketright", "closebracket", "rightsquarebracket": key = "]"
        case "backslash", "reversesolidus": key = "\\"
        case "arrowleft", "leftarrow", "←": key = "left"
        case "arrowright", "rightarrow", "→": key = "right"
        case "arrowup", "uparrow", "↑": key = "up"
        case "arrowdown", "downarrow", "↓": key = "down"
        case "pgdn", "pgdown", "⇟": key = "pagedown"
        case "pgup", "⇞": key = "pageup"
        case "plus", "equals", "equal", "=": key = "+"
        case "hyphen", "minus", "−": key = "-"
        case "return", "keypadenter", "↵", "⏎", "\r", "\n": key = "enter"
        case "delete", "deletebackward", "⌫", "\u{7f}": key = "backspace"
        case "esc", "⎋": key = "escape"
        case "⇥", "\t": key = "tab"
        case " ", "spacebar": key = "space"
        default:
            if key.hasPrefix("key"), key.count == 4 { key = String(key.suffix(1)) }
            if key.hasPrefix("digit"), key.count == 6 { key = String(key.suffix(1)) }
        }

        if mods == ["cmd"] || mods == ["ctrl"] {
            if key.count == 1, "123456789".contains(key) { return .key("tab" + key) }
            switch key {
            case "t": return .key("newtab")
            case "w": return .key("closetab")
            case "l": return .key("address")
            case "a": return .key("selectall")
            case "r": return .key("reload")
            case "d": return .key("bookmark")
            case "f": return .key("find")
            case "g": return .key("findnext")
            case "[", "left": return .key("back")
            case "]", "right": return .key("forward")
            case "{", "pageup": return .key("previoustab")
            case "}", "pagedown": return .key("nexttab")
            case "tab" where mods.contains("ctrl"): return .key("nexttab")
            case "down", "end": return .key("end")
            case "up", "home": return .key("home")
            case "+": return .key("zoomin")
            case "-": return .key("zoomout")
            case "0": return .key("resetzoom")
            default: throw PilotCursor.Invalid.unsupported
            }
        }
        if mods == ["cmd","shift"] || mods == ["ctrl","shift"] {
            switch key {
            case "t": return .key("reopentab")
            case "[", "{", "left": return .key("previoustab")
            case "]", "}", "right": return .key("nexttab")
            case "tab" where mods.contains("ctrl"): return .key("previoustab")
            case "\\", "|": return .key("tabs")
            case "g": return .key("findprevious")
            case "+": return .key("zoomin")
            case "r": return .key("reload")
            default: throw PilotCursor.Invalid.unsupported
            }
        }
        if mods == ["alt","cmd"] {
            switch key {
            case "left": return .key("previoustab")
            case "right": return .key("nexttab")
            default: throw PilotCursor.Invalid.unsupported
            }
        }
        if mods == ["alt"] {
            switch key {
            case "left": return .key("back")
            case "right": return .key("forward")
            case "down": return .key("pagedown")
            case "up": return .key("pageup")
            default: throw PilotCursor.Invalid.unsupported
            }
        }
        if mods == ["shift"], key == "tab" { return .key("shift+tab") }
        if mods == ["shift"], key == "space" { return .key("pageup") }
        if mods == ["shift"], key == "f3" { return .key("findprevious") }
        guard mods.isEmpty else { throw PilotCursor.Invalid.unsupported }
        switch key {
        case "address", "addressbar", "focusaddress", "focusaddressbar", "openlocation", "locationbar": return .key("address")
        case "back", "browserback", "goback": return .key("back")
        case "forward", "browserforward", "goforward": return .key("forward")
        case "newtab", "opennewtab": return .key("newtab")
        case "closetab", "closecurrenttab": return .key("closetab")
        case "reopentab", "reopenclosedtab", "restoretab": return .key("reopentab")
        case "nexttab", "selectnexttab", "switchtonexttab": return .key("nexttab")
        case "previoustab", "prevtab", "selectprevioustab", "switchtoprevioustab": return .key("previoustab")
        case "showtabs", "taboverview", "showalltabs", "tabs": return .key("tabs")
        case "refresh", "reload", "reloadpage": return .key("reload")
        case "find", "findinpage", "findonpage": return .key("find")
        case "addbookmark", "bookmark", "bookmarkpage": return .key("bookmark")
        case "f3", "findnext": return .key("findnext")
        case "findprev", "findprevious": return .key("findprevious")
        case "space", "scrolldown": return .key("pagedown")
        case "scrollup": return .key("pageup")
        case "left", "right", "up", "down": return .key("arrow" + key)
        case "home", "tab", "pageup", "pagedown", "end", "selectall", "escape", "backspace",
             "enter", "zoomin", "zoomout", "resetzoom": return .key(key)
        default:
            if key.count == 4, key.hasPrefix("tab"), let suffix = key.last, "123456789".contains(suffix) {
                return .key(key)
            }
            throw PilotCursor.Invalid.unsupported
        }
    }

    private static func printable(_ value: String) -> Bool {
        value.count == 1 && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .privateUse && !CharacterSet.controlCharacters.contains($0)
        }
    }

    private static func navigation(_ keys: [String], modifiers: Set<String>, press: Bool) -> PilotAction? {
        if keys.count == 1, modifiers.isEmpty {
            switch keys[0].lowercased() {
            case "home": return .home
            case "show_desktop" where !press: return .home
            case "spotlight" where !press: return .spotlight
            case "app_switcher" where !press, "switcher" where !press: return .switcher
            default: break
            }
        }
        // Accept either an explicit Command modifier, a two-key chord, or
        // a single named chord. Never reinterpret Ctrl, Shift, or extra keys.
        let key: String
        if keys.count == 1, modifiers == ["cmd"] {
            key = keys[0].lowercased()
        } else if !press, keys.count == 2, modifiers.isEmpty, modifier(keys[0]) == "cmd" {
            key = keys[1].lowercased()
        } else if !press, keys.count == 1, modifiers.isEmpty {
            let chord = expand(keys[0]).split(separator:"+",omittingEmptySubsequences:false)
            guard chord.count == 2, modifier(String(chord[0])) == "cmd" else { return nil }
            key = String(chord[1])
        } else { return nil }
        switch key {
        case " ", "space", "spacebar": return .spotlight
        case "tab": return .switcher
        default: return nil
        }
    }
}

/// A new frame invalidates the rest of the received command batch. Only the
/// focus → edit → enter sequence may continue, in this very batch, on this
/// same tab and displayed view. A tab shortcut is never an edit.
struct PilotFocus {
    let tab: UUID?
    let view: UUID
    let address: Bool
    let newTab: Bool

    func permits(_ command: PilotCommand, tab current: UUID?, view revision: UUID,
                 addressActive: Bool) -> Bool {
        guard tab == current, view == revision, case .action(let action) = command else { return false }
        if newTab, action == .key("address") { return true }
        guard address == addressActive, !newTab || addressActive else { return false }
        switch action {
        case .type, .key("enter"), .key("backspace"), .key("selectall"): return true
        default: return false
        }
    }
}

enum PilotReceipt {
    static func result(id: String, success: Bool, elapsed: TimeInterval) -> [String:Any] {
        var item: [String:Any] = ["command_id": id, "status": success ? "succeeded" : "failed",
                                  "timestamp": Int(max(0, elapsed) * 1e6)]
        if !success { item["code"] = "execution_failed" }
        return item
    }

    /// Only acknowledge IDs and outcomes. No page text, entered text or reply
    /// text goes back in the command results.
    static func packet(_ results: [[String:Any]]) throws -> Data {
        let ack: [String:Any] = ["type": "computer.command.results", "event_id": UUID().uuidString,
                                 "results": results, "held_modifiers": [String]()]
        return try JSONSerialization.data(withJSONObject: ack)
    }
}

enum PilotReply {
    enum Kind:Equatable {
        case question,answer,note
        var icon:String {
            switch self {
            case .question: return "questionmark.bubble"
            case .answer: return "checkmark.circle"
            case .note: return "text.bubble"
            }
        }
        var title:String {
            switch self {
            case .question: return "Question"
            case .answer: return "Answer"
            case .note: return "Skydive"
            }
        }
    }

    static func kind(_ body:[String:Any], text:String) -> Kind {
        let ink = body["ink"] as? [String:Any] ?? body
        let raw = ((ink["text"] ?? body["text"]) as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if raw.hasPrefix("[help]") || text.hasSuffix("?") || text.hasSuffix("？") {return .question}
        return raw.hasPrefix("[done]") ? .answer:.note
    }

    /// Treat on-screen ink as text only. Never insert it into the webpage.
    static func text(_ body: [String:Any]) -> String? {
        let ink = body["ink"] as? [String:Any] ?? body
        let tool = (ink["tool"] ?? body["tool"]) as? String
        guard let tool, ["text1", "text"].contains(tool.lowercased()),
              let raw = (ink["text"] ?? body["text"]) as? String else { return nil }
        let scalars = raw.prefix(8192).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
        var text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["[done]","[help]"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }
}

extension PilotAction {
    var phoneGesture:Gesture? {
        switch self {
        case .open(let name):.open(name)
        case .home:.home
        case .spotlight:.spotlight
        case .switcher:.switcher
        case .tap(let p):.tap(p.x,p.y)
        case .hold(let p,let t):.hold(p.x,p.y,t)
        case .drag(let p,let q,let t):.drag(p.x,p.y,q.x,q.y,t)
        case .type(let text):.text(text)
        case .key("enter"):.enter
        case .key("backspace"):.erase
        default:nil
        }
    }
}
