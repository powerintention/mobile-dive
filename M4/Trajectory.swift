import Foundation

// An adapter must supply trusted state for the same player, in screen points.
// IDs are ephemeral. No labels, URLs, images or coordinates enter the journal.
enum Host: String, Codable { case safari, youtube }
enum Control: String, Codable, CaseIterable { case play, pause, expand }
struct Button: Equatable {
    let control: Control
    let x,y: Double // centre
}
struct Frame {
    var host: Host
    var player, window: Int
    var width, height: Double
    var playing, fullscreen, obstructed: Bool
    var buttons: [Button]
    var tick: Double // monotonic seconds
    func sameSurface(_ b: Frame) -> Bool {
        host == b.host && window == b.window && player == b.player &&
        width == b.width && height == b.height
    }
    func delta(from a: Frame) -> [String] {
        guard sameSurface(a) else { return ["reset"] }
        var changes = [String]()
        if playing != a.playing { changes.append("playing") }
        if fullscreen != a.fullscreen { changes.append("fullscreen") }
        if obstructed != a.obstructed { changes.append("obstructed") }
        for c in Control.allCases where buttons.filter({$0.control == c}) != a.buttons.filter({$0.control == c}) {
            changes.append(c.rawValue)
        }
        return changes
    }
    func target(_ c: Control) -> Button? {
        let hits = buttons.filter { $0.control == c }
        guard !obstructed, player > 0, window > 0, width.isFinite, height.isFinite,
              hits.count == 1, let b = hits.first, b.x >= 0, b.y >= 0, b.x < width, b.y < height,
              !buttons.contains(where: { $0.control != c && abs($0.x-b.x)<1 && abs($0.y-b.y)<1 })
        else { return nil }
        switch c {
        case .play: return playing ? nil : b
        case .pause: return playing ? b : nil
        case .expand: return fullscreen ? nil : b
        }
    }
}
struct Receipt: Codable {
    let host: Host
    let playing, fullscreen: Bool
    let command: Control
    let verified: Bool
    let at: Date
    func matches(_ c: Control, _ f: Frame) -> Bool {
        command == c && host == f.host && playing == f.playing && fullscreen == f.fullscreen
    }
}
struct Journal {
    private let file: URL
    private(set) var rows: [Receipt]
    init(_ url: URL) throws {
        file = url
        if FileManager.default.fileExists(atPath:url.path) {
            rows = Array(try JSONDecoder().decode([Receipt].self,from:Data(contentsOf:url)).suffix(50))
        } else { rows = [] }
    }
    private mutating func save(_ next: [Receipt]) throws {
        let data = try JSONEncoder().encode(next)
        #if os(iOS)
        try data.write(to:file,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:file,options:.atomic)
        #endif
        rows = next
    }
    mutating func erase() throws { try save([]) }
    // Call once per gesture attempt, including failures and interruptions.
    @discardableResult mutating func record(_ c: Control, before a: Frame, tapped: Button,
          after b: Frame, interrupted: Bool, now: Date = Date()) throws -> Bool {
        let effect: Bool
        switch c {
        case .play: effect = b.playing && a.fullscreen == b.fullscreen
        case .pause: effect = !b.playing && a.fullscreen == b.fullscreen
        case .expand: effect = b.fullscreen && a.playing == b.playing
        }
        let ok = !interrupted && !b.obstructed && a.target(c) == tapped && a.sameSurface(b)
            && b.tick > a.tick && b.tick-a.tick <= 3 && effect
        let r = Receipt(host:a.host,playing:a.playing,fullscreen:a.fullscreen,command:c,verified:ok,at:now)
        try save(Array((rows+[r]).suffix(50)))
        return ok
    }
    // No model, no network, no stored coordinates. Caller owns actual dispatch.
    func replay(_ c: Control, frame: Frame, tick: Double, permitted: Bool, now: Date = Date()) -> (Double,Double)? {
        guard permitted, tick >= frame.tick, tick-frame.tick <= 0.35,
              let last = rows.last(where: { $0.matches(c,frame) }), last.verified,
              (0...86400).contains(now.timeIntervalSince(last.at)), let b = frame.target(c)
        else { return nil }
        return (b.x/frame.width,b.y/frame.height)
    }
}

// In-memory sequencing. Only one proposed gesture may be outstanding.
// A new frame must independently confirm the result before advancing.
struct ReplayChain {
    private var remaining: [Control]
    private var pending: (Control,Frame,Button)?
    private var confirmed: Frame?
    private(set) var stopped = false
    var completed: Bool { !stopped && pending == nil && remaining.isEmpty }
    init?(_ steps: [Control]) {
        guard (1...5).contains(steps.count) else { return nil }
        remaining = steps
    }
    mutating func stop() { stopped = true; pending = nil; confirmed = nil }
    mutating func next(_ f: Frame, tick: Double, allowed: Set<Control>, journal: Journal) -> (Double,Double)? {
        guard !stopped, pending == nil, let c = remaining.first else { return nil }
        if let prior = confirmed {
            guard prior.sameSurface(f), prior.playing == f.playing, prior.fullscreen == f.fullscreen,
                  f.tick >= prior.tick, f.tick-prior.tick <= 3 else { stop(); return nil }
        }
        guard let tap = f.target(c), let xy = journal.replay(c,frame:f,tick:tick,permitted:allowed.contains(c)) else {
            stop(); return nil
        }
        pending = (c,f,tap)
        return xy
    }
    mutating func check(_ after: Frame, interrupted: Bool, journal: inout Journal) throws {
        guard !stopped, let (c,before,tap) = pending else { stop(); return }
        pending = nil
        do {
            guard try journal.record(c,before:before,tapped:tap,after:after,interrupted:interrupted)
            else { stop(); return }
        } catch { stop(); throw error }
        confirmed = after
        remaining.removeFirst()
    }
}
