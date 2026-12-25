import CoreGraphics
import Foundation

/// App names for one session, read once. Shared when a driver is replaced.
final class AppNames:@unchecked Sendable {
    let list=flight_names_new()
    deinit {flight_names_free(list)}
}

/// Inputs run one at a time. Foreground lookups and app names have queues of
/// their own, so a slow answer never holds up a tap. Close waits for all three.
/// Revocation uses the native cancellation flag so a pending gesture can
/// release its contact.
final class FlightDriver:@unchecked Sendable {
    private let work=DispatchQueue(label:"Mobile Dive • paired device",qos:.userInitiated)
    private let looks=DispatchQueue(label:"Mobile Dive • foreground",qos:.userInitiated)
    private let labels=DispatchQueue(label:"Mobile Dive • app names",qos:.userInitiated)
    let names:AppNames
    init(names:AppNames=AppNames()){self.names=names}
    private let link=TestRun()
    private var context:OpaquePointer? // Only touched on `looks`.
    private let lock=NSLock()
    private var cancelled=false
    private var stopped:Bool { lock.withLock{cancelled} }
    func stop(){lock.withLock{cancelled=true};link.cancel()}
    private func run<T:Sendable>(on queue:DispatchQueue,_ fn:@escaping @Sendable () -> T)async ->T {
        await withCheckedContinuation { c in queue.async{ c.resume(returning:fn()) } }
    }
    private func serial<T:Sendable>(_ fn:@escaping @Sendable () -> T)async ->T {await run(on:work,fn)}
    func open(_ pairing:Data,port:UInt16)async->FlightAttempt {
        let attempt:FlightAttempt=await serial { [self] in
            guard !stopped else {return .at(.dial,.cancelled,port:port)}
            let attempt=link.connect(pairing,port:port)
            guard attempt.opening == .ready else {return attempt}
            return stopped ? .at(.done,.cancelled,port:port) : attempt
        }
        guard attempt.opening == .ready else {return attempt}
        let ready=await run(on:looks) { [self] in
            context=flight_context_new()
            return context != nil
        }
        return ready ? attempt : .at(.done,.internalError,port:port)
    }
    /// Everything the first action would otherwise wait for. Sends no input.
    func prepare()async {
        async let hands:Void=serial { [self] in
            if !stopped,let device=link.device {_=flight_warm(device)}
        }
        async let apps:Void=run(on:labels) { [self] in
            if !stopped,let device=link.device {_=flight_names_load(names.list,device)}
        }
        _=await (hands,apps)
    }
    struct Sweep:Sendable {
        var port:UInt16?=nil
        var tried=0, milliseconds=0
        var answeredForAll=false
    }
    func sweep(skipping ports:[UInt16])async->Sweep {
        await serial { [self] in
            guard !stopped else {return Sweep()}
            var stats=FlightSweep()
            let port=ports.withUnsafeBufferPointer {flight_reach_sweep($0.baseAddress,$0.count,32000,link.stop,&stats)}
            return Sweep(port:port==0 ? nil:port,tried:Int(stats.tried),milliseconds:Int(stats.total_ms),answeredForAll:stats.silent>48)
        }
    }
    /// The setup test's single tap, limited to the middle of our own screen.
    func tapTarget(_ point:CGPoint)async->TapReceipt {
        await serial { [self] in stopped ? .failed : link.send(spot(point)) }
    }
    private let poseLock=NSLock()
    private var shown:ScreenPose?
    /// The screen in use, as last read.
    var pose:ScreenPose? {poseLock.withLock{shown}}
    /// Asks which screen is lit, beside the inputs. Touches follow the answer.
    @discardableResult func readPose(budget:UInt32=1500)async->ScreenPose? {
        await run(on:looks) { [self] in
            guard !stopped,let device=link.device,let raw=flight_screen_read(device,budget) else {return nil}
            defer {rr_string_free(raw)}
            let n=strnlen(raw,4097)
            guard n>0,n<=4096,let next=try? JSONDecoder().decode(ScreenPose.self,from:Data(bytes:raw,count:n)) else {return nil}
            poseLock.withLock{shown=next}
            return next
        }
    }
    private func spot(_ point:CGPoint)->CGPoint {
        guard let pose,pose.folds else {return point}
        return pose.touch(point)
    }
    func support() async -> FlightSupport {
        await serial { [self] in
            guard !stopped, let device=link.device else {return .unknown}
            return FlightSupport(rawValue:flight_image_probe(device)) ?? .unknown
        }
    }
    func installedImageStatus() async -> Int32 {
        await serial { [self] in
            guard !stopped,let device=link.device else {return 0}
            return flight_image_installed(device)
        }
    }
    func appleRequest(_ directory:URL) async -> Data? {
        await serial { [self] in
            guard !stopped,let device=link.device else {return nil}
            var bytes:UnsafeMutablePointer<UInt8>?
            var count=0
            let status=flight_image_request(device,directory.path,&bytes,&count)
            defer {if let bytes {flight_image_free(bytes,count)}}
            guard status==1,!stopped,let bytes,(1...262144).contains(count) else {return nil}
            return Data(bytes:bytes,count:count)
        }
    }
    func installSupport(_ directory:URL,ticket:Data) async -> Int32 {
        await serial { [self] in
            guard !stopped,let device=link.device,(1...1048576).contains(ticket.count) else {return 0}
            let status=ticket.withUnsafeBytes { raw in
                flight_image_install(device,directory.path,raw.bindMemory(to:UInt8.self).baseAddress,raw.count)
            }
            return status
        }
    }
    func close()async {
        stop()
        await run(on:labels) {}
        await run(on:looks) { [self] in
            if let context {flight_context_free(context);self.context=nil}
        }
        await serial { [self] in link.close()}
    }
    // Fixed category counters only, never screen content or app identities.
    private let statsLock=NSLock()
    private var failures=[String:Int]()
    var readFailures:[String:Int] {statsLock.withLock{failures}}
    private func resetReader() {
        if let context {flight_context_free(context)}
        context=flight_context_new()
    }
    private func read(_ timeout:UInt32)->FlightScene? {
        guard !stopped,let context,let d=link.device else {return nil}
        guard let raw=flight_context_read(context,d,timeout) else {return nil}
        defer {rr_string_free(raw)}
        let n=strnlen(raw,4097)
        guard n>0,n<=4096 else {return nil}
        let result=try? JSONDecoder().decode(FlightScene.self,from:Data(bytes:raw,count:n))
        if result?.valid != true {
            let category:String
            switch result?.reason {
            case "timeout":category="timeout"
            case "foreground","invalid-pid":category="foreground"
            case "ax-unavailable","ax-handshake","ax-closed","ax-connect":category="channel"
            case "busy":category="busy"
            default:category="other"
            }
            statsLock.withLock { failures[category,default:0]+=1 }
        }
        return result
    }
    /// Drop a stalled read channel, retaining the paired connection and HID.
    func reopenContext() async -> FlightScene? {
        await run(on:looks) { [self] in
            guard !stopped,context != nil else {return nil}
            resetReader()
            return read(1800)
        }
    }
    func current(budget:UInt32=950)async ->FlightScene? {
        await run(on:looks) {[self] in read(budget)}
    }
    func resolve(_ name:String)async->String? {
        guard LaunchName.valid(name) else {return nil}
        return await run(on:labels) {[self] in
            guard !stopped,let device=link.device,
                  let found=flight_resolve_application(names.list,device,name) else {return nil}
            defer {rr_string_free(found)}
            guard let id=String(validatingCString:found),!id.isEmpty,!stopped else {return nil}
            return id
        }
    }
    enum Delivery {case sent, changed, uncertain}
    // The only gesture allowed from inside Flight, before the live command
    // channel is armed. The caller has just verified sharing and owner focus.
    /// `stranger` is a stale answer iOS gave while this app was active.
    func issueHomeFromFlight(before:TimeInterval,stranger:Int32?=nil)async->Delivery {
        guard let front=await current(budget:900),front.valid,
              front.pid==ProcessInfo.processInfo.processIdentifier || (stranger != nil && front.pid==stranger) else {return .changed}
        return await serial{[self] in
            guard !stopped,let d=link.device,ProcessInfo.processInfo.systemUptime<before else {return .changed}
            return TapReceipt.consume(rr_device_button(d,"home")){rr_string_free($0)} == .accepted ? .sent:.uncertain
        }
    }
    /// Back to what was in front, known only by its process. The phone's own
    /// record says which app that is. Without an answer nothing moves.
    func bringBack(_ pid:Int32)async {
        await run(on:labels) { [self] in
            guard !stopped,pid>0,let device=link.device,
                  let said=flight_bring_back(names.list,device,pid) else {return}
            rr_string_free(said)
        }
    }
    /// Sends one gesture at once. The session follows the foreground app beside
    /// this and refuses commands meant for a previous one. Never sent twice.
    func issue(_ input:Gesture,app:String?=nil,before:TimeInterval)async ->Delivery {
        guard !Task.isCancelled else {return .changed}
        let layout = TypingLayout.current
        guard FlightPolicy.supports(input, layout: layout) else {return .changed}
        let aborted = CancelFlag()
        return await withTaskCancellationHandler {
            await serial { [self] in
                guard !stopped,!aborted.isCancelled,let d=link.device,ProcessInfo.processInfo.systemUptime<before else {return .changed}
                let p:UnsafeMutablePointer<CChar>?
                switch input.staying {
                case .open:
                    guard let app else {return .changed}
                    p=rr_device_activate(d,app)
                case let .tap(x,y):
                    let at=spot(CGPoint(x:x,y:y))
                    p=rr_device_tap(d,at.x,at.y)
                case let .hold(x,y,t):
                    let at=spot(CGPoint(x:x,y:y))
                    let clamped=min(max(t,Gesture.minHold),Gesture.maxHold)
                    p=rr_device_swipe(d,at.x,at.y,at.x,at.y,UInt32(clamped*1000))
                case let .drag(x,y,a,b,t):
                    let from=spot(CGPoint(x:x,y:y)),to=spot(CGPoint(x:a,y:b))
                    let clamped=min(max(t,Gesture.minDrag),Gesture.maxDrag)
                    p=rr_device_swipe(d,from.x,from.y,to.x,to.y,UInt32(clamped*1000))
            case let .text(text):
                guard let strokes = layout.strokes(for: text) else { return .changed }
                p = strokes.withUnsafeBufferPointer { rr_device_type_layout(d, $0.baseAddress, $0.count) }
            case .enter:p=rr_device_type(d,"\n")
            case .erase:p=rr_device_type(d,"\u{8}")
            case .home:p=rr_device_button(d,"home")
            case .spotlight:p=rr_device_button(d,"spotlight")
            case .switcher:p=rr_device_button(d,"appswitcher")
            }
                return TapReceipt.consume(p){rr_string_free($0)} == .accepted ? .sent : .uncertain
            }
        } onCancel: {
            aborted.cancel()
        }
    }
}

/// Thread-safe per-gesture cancellation flag so a cancelled Task never dispatches a queued touch.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
