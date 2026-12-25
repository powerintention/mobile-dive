import Foundation
import Security

// The test runner's default Keychain access group is the only shared space.
// The app's credentials are in its own, separate default group. Nothing
// listens on a TCP port for input. Each side owns its own status slot.
enum LinkBox {
    enum Slot: String { case control, request, state, answer, wake }
    enum Problem: Error { case unavailable(OSStatus), oversized, invalid }
    static var clock: Double { ProcessInfo.processInfo.systemUptime }
    #if DIVE_ONE
    // No interprocess channel in the one-app development build. A control
    // request, nonce or reply cannot survive process termination.
    @MainActor private static var entries:[Slot:Data]=[:]
    @MainActor static func load<T:Decodable>(_ slot:Slot,_ type:T.Type)->T? {
        guard let data=entries[slot] else {return nil}
        return try? JSONDecoder().decode(type,from:data)
    }
    @MainActor static func put<T:Encodable>(_ slot:Slot,_ value:T)throws {
        let data=try JSONEncoder().encode(value)
        guard data.count<=3072 else {throw Problem.oversized}
        entries[slot]=data
    }
    @MainActor static func clear(_ slot:Slot){entries[slot]=nil}
    #else
    static func identity(_ slot: Slot) -> [String:Any] {
        var query: [String:Any] = [kSecClass as String:kSecClassGenericPassword,
            kSecAttrService as String:"local.divelab.solo.control.v2",
            kSecAttrAccount as String:slot.rawValue,
            kSecAttrSynchronizable as String:false]
        if let group = Bundle.main.infoDictionary?["StartLinkGroup"] as? String {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }
    static func load<T:Decodable>(_ slot:Slot, _ type:T.Type) -> T? {
        var q=identity(slot)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result)==errSecSuccess,
              let d=result as? Data, d.count<=3072 else {return nil}
        return try? JSONDecoder().decode(type, from:d)
    }
    static func put<T:Encodable>(_ slot:Slot,_ value:T) throws {
        let data=try JSONEncoder().encode(value)
        guard data.count<=3072 else {throw Problem.oversized}
        let q=identity(slot)
        let fields:[String:Any]=[kSecValueData as String:data,kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result=SecItemUpdate(q as CFDictionary,fields as CFDictionary)
        if result==errSecItemNotFound {
            result=SecItemAdd(q.merging(fields){_,v in v} as CFDictionary,nil)
        }
        guard result==errSecSuccess else {throw Problem.unavailable(result)}
    }
    static func clear(_ slot:Slot) {SecItemDelete(identity(slot) as CFDictionary)}
    #endif
}

struct Connection: Codable {
    enum Mode:String,Codable {case local, live}
    let runner:UUID
    let id:UUID
    let mode:Mode
    var tick:Double
    func fresh(_ now:Double) -> Bool { now >= tick && now - tick < 2.5 }
    func same(as other:Connection) -> Bool {
        runner==other.runner && id==other.id && mode==other.mode
    }
}
enum Gesture:Codable, Equatable {
    case tap(Double,Double), hold(Double,Double,Double), drag(Double,Double,Double,Double,Double), text(String), enter, erase
    case home, spotlight, switcher, open(String)
    /// Long enough for iOS to open a menu.
    static let press=0.9
    /// Hard safety bounds on long gestures so a model or cancellation can never stick a touch.
    static let minHold=0.5, maxHold=3.0
    static let minDrag=0.15, maxDrag=0.65
    var navigation:Bool {
        switch self {case .home,.spotlight,.switcher,.open:return true;default:return false}
    }
    var types:Bool {
        switch self {case .text,.enter,.erase:return true;default:return false}
    }
    /// One stroke that scrolls what is at `place`, the middle of it. High on the
    /// screen means that something covers the rest, such as a keyboard. A finger
    /// that starts there moves nothing, so it starts close to `place`.
    static func stroke(_ far:Double,ahead:Bool,sideways:Bool,at place:CGPoint?)->(CGPoint,CGPoint) {
        let middle=(sideways ? place?.x:place?.y).map(Double.init) ?? 0.5
        let lane=min(max((sideways ? place?.y:place?.x).map(Double.init) ?? 0.5,0.1),0.9)
        let covered = !sideways && middle<0.43
        // Mirrored for the other way. It ends clear of the clock.
        let start=min(max((ahead ? middle:1-middle)+min(far/2,ahead && covered ? 0.13:0.35),0.12+min(far,0.3)),0.85)
        let end=max(start-far,0.12)
        func point(_ v:Double)->CGPoint {
            let v=ahead ? v:1-v
            return sideways ? CGPoint(x:v,y:lane):CGPoint(x:lane,y:v)
        }
        return (point(start),point(end))
    }
    /// A finger that starts on the bottom edge leaves the app: iOS takes it for
    /// its own way Home, or to the app before. Start just above it.
    var staying:Gesture {
        let edge=0.955
        switch self {
        case let .hold(x,y,d):
            return .hold(x,y,min(max(d,Self.minHold),Self.maxHold))
        case let .drag(x,y,u,v,d):
            let clamped=min(max(d,Self.minDrag),Self.maxDrag)
            if y>edge,x != u || v<edge { return .drag(x,edge,u,min(v,edge),clamped) }
            return .drag(x,y,u,v,clamped)
        default:
            return self
        }
    }
    var valid:Bool {
        func good(_ x:Double,_ y:Double)->Bool {x.isFinite && y.isFinite && x>=0 && x<1 && y>=0 && y<1}
        switch self {
        case let .tap(x,y):return good(x,y)
        case let .hold(x,y,d):return good(x,y) && (Self.minHold...Self.maxHold).contains(d)
        case let .drag(x,y,u,v,d):return good(x,y) && good(u,v) && (Self.minDrag...Self.maxDrag).contains(d) && (x != u || y != v)
        case .text(let s):return !LaunchName.reserved(s) && (1...128).contains(s.utf8.count) && !s.unicodeScalars.contains{CharacterSet.controlCharacters.contains($0)}
        case .open(let name):return LaunchName.valid(name)
        case .home,.spotlight,.switcher,.enter,.erase:return true
        }
    }
}
struct Input: Codable {
    let id:UUID
    let runner:UUID
    let call:UUID
    let tick:Double
    let gesture:Gesture
    var view:UInt64=0
    func accepts(_ link:Connection, now:Double) -> Bool {
        link.fresh(now) && link.mode == .live && runner==link.runner && call==link.id && now>=tick && now-tick<1.25 && gesture.valid
    }
}
struct Reply:Codable {
    let id:UUID
    let call:UUID
    let ok:Bool
    var view:UInt64=0
    var changedAt:Double=0
    var dispatchMS:Int=0
    var costMS:Int=0
    var changed:Bool=false
    var usedDirect:Bool=false
}
struct Beacon:Codable {
    enum Status:String,Codable {
        case ready, opening, controlling, tested, failed, homeUnavailable, uncertain, left, expired, protected, stopped
    }
    let runner:UUID
    let call:UUID?
    let state:Status
    let tick:Double
    var view:UInt64=0
    var changedAt:Double=0
    var echo:UUID?=nil
    func alive(_ now:Double) -> Bool {state != .stopped && now>=tick && now-tick<4.5}
}

/// Owned by one runner for its entire lifetime. Claim before delivery, including
/// actions whose outcome later becomes uncertain, so A → B → A cannot repeat A.
struct ReplayGuard {
    private var used = Set<UUID>()

    mutating func claim(_ input: Input, on link: Connection, now: Double) -> Bool {
        input.accepts(link, now: now) && used.insert(input.id).inserted
    }
}
