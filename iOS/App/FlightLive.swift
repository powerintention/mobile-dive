import SwiftUI
import UIKit
import Combine
import AVFAudio

/// The phone owns all stages. No remote input is accepted until the owner
/// has shared both tracks and iOS has identified a stable foreground app.
@MainActor final class FlightLive: ObservableObject {
    let account=GlideAccount()
    private let desk = NoticeDesk()
    private lazy var notices = SessionNotices.local(desk) { [weak self] words in self?.speak(words) }
    private lazy var voice = SpokenReply(microphone)
    private func speak(_ words:String){if phase == .live {voice.say(words)}}
    @Published private(set) var signedIn=false
    @Published private(set) var signingIn=false
    @Published private(set) var phase=SoloPhase.idle {
        didSet {
            controls.update(phase, checking: checking)
        }
    }
    /// What went wrong, with its steps. The report has the same facts as text.
    @Published private(set) var fault:FlightFault?
    private(set) var report=""
    @Published private(set) var status=""
    @Published private(set) var level:Float=0
    @Published private(set) var lastAnswer:String?
    /// A step Skydive won't take without its owner.
    @Published private(set) var ask:OwnerAsk?
    @Published private(set) var activeSeconds=0
    @Published private(set) var events=0
    @Published private(set) var checking=false
    @Published private(set) var checked=false
    @Published private(set) var supportStep:SupportStep = .idle
    @Published private(set) var readyForLogin=false
    @Published private(set) var needsPairing=false
    @Published private(set) var installedHere=false
    private var preparing=false
    /// What happens by itself once the last try has closed.
    private enum Follow {case retry, prepare, start}
    private var follow:Follow?
    private var tries=0, prepared=false, resume=false
    /// A process iOS named as in front while this app was active.
    private var stranger:Int32?
    private var rejoins=0, spoken=0
    /// When its owner last asked for something or the answer to it ended, and
    /// when the local route was last told the call goes on.
    private var askedAt=0.0, renewedAt=0.0
    /// Since when this call has been up. Never, while it is dialled again.
    private var lineUp=0.0
    private var stuck=false
    private let microphone=MicRoute()
    /// The app Skydive opened last, while it is still the one in front.
    private var lastApp:String?
    /// The process in front before the owner came here.
    private var outside:Int32=0
    private var link:FlightPath?
    private var restoreData=false
    private var connector:FlightConnector?
    private var ticket=UUID()
    private var driver:FlightDriver?
    private var tunnel:RecoveryTunnel?
    private var capture:PhoneCapture?
    private var session:(any PhoneCall)?
    private var auth:Task<Void,Never>?
    private var call:Task<Void,Never>?
    private var monitor:Task<Void,Never>?
    private var watchdog:Task<Void,Never>?
    let controls = CallControlSync()
    fileprivate private(set) var closing: Task<Void, Never>?
    private var pickerTime = UIBackgroundTaskIdentifier.invalid
    private let activity=ControlActivity()
    private var frontWatch:Task<Void,Never>?
    private var frontGate=ControlFrontGate()
    private var launched=0.0, started=0.0, lastContext=0.0,changed=0.0
    private var lastAudit=0.0
    private var pid:Int32=0
    private var revision:UInt64=0
    private var pending=false
    /// A requested switch changes the app in front once, a moment later.
    private var arriving=0.0
    private var tapped=0.0
    private var recovery=ControlRecovery()
    private var recoveryCount=0
    private var retiredReads=[String:Int]()
    private var frames=0, rejected=0, taps=0, switches=0
    private var latencies=[Int]()
    private var now:TimeInterval {ProcessInfo.processInfo.systemUptime}
    private var app:UIApplication {UIApplication.shared}
    /// Who runs the phone. Changed between calls only.
    @Published private(set) var brain=Brain.chosen
    /// With local dictation, Mobile Dive can be set up and started without an OpenRouter key.
    private var connected:Bool {brain.routed ? RouterSetup.saved.localReady || RouterVault.saved || EarsChoice.isLocal : account.signedIn}
    func use(_ next:Brain){
        guard phase == .idle,!signingIn,next != brain else {return}
        Brain.chosen=next;brain=next;signedIn=connected;lastAnswer=nil;dismissError()
    }
    private func dial()->any PhoneCall {
        brain.routed ? RouterCall(setup:.saved) : PhoneSession()
    }
    private var knownPhase="idle"
    init(){
        controls.publish()
        signedIn=connected
        desk.onChoice={ [weak self] id,yes in self?.choose(id,yes) }
        desk.onReply={ [weak self] words in self?.reply(words) }
        voice.onSpoken={ [weak self] note in
            guard let self,self.spoken<12 else {return}
            self.spoken+=1
            self.link?.mark("spoke",note:note)
        }
        desk.onUnseen={ [weak self] in
            guard let self,self.phase == .live else {return}
            Task {await self.comeForward()}
        }
    }
    func foreground(){
        controls.publish()
        // The owner may be here to answer. The call goes on until they stop it.
        if phase == .live {voice.begin(systemSpeech:capture?.systemSpeech ?? false)}
        guard phase == .idle,!signingIn else {return}
        account.restoreIfNeeded();signedIn=connected
        if let fault,fault.awaitsReturn,!(fault == .panelOpen && tries>2) {again(fault)}
    }
    /// The phone locked. iOS closes its controls and the screen with it.
    func locked(){
        finish(phase == .live ? .session("Your iPhone locked, so the call ended. Start again when you’re ready."):nil,code:"locked")
    }

    // MARK: Answering Skydive
    func allow(_ yes:Bool){
        guard let ask else {return}
        choose(ask.id,yes)
        goBack()
    }
    private func choose(_ id:UUID,_ yes:Bool){
        guard phase == .live,ask?.id==id else {return}
        session?.answer(id,yes)
        askedAt=now
        voice.stop()
        ask=nil
        desk.withdraw()
    }
    @discardableResult func reply(_ words:String)->Bool {
        guard phase == .live,session?.say(words)==true else {return false}
        askedAt=now
        voice.stop()
        goBack()
        return true
    }
    /// Back to where Skydive was working, once the owner has answered here.
    private func goBack(){
        guard phase == .live,app.applicationState == .active,let driver else {return}
        let app=lastApp,pid=outside
        Task {
            if let app {_=await driver.issue(.open("App"),app:app,before:now+3)}
            else {await driver.bringBack(pid)}
        }
    }
    /// Without notifications there is no other way to show a question.
    private func comeForward() async {
        guard phase == .live,app.applicationState != .active,let driver,let own=Bundle.main.bundleIdentifier else {return}
        _=await driver.issue(.open("Mobile Dive"),app:own,before:now+3)
    }
    func dismissError(){fault=nil;status="";checked=false}
    func clear(){guard phase == .idle else {return};dismissError();lastAnswer=nil}
    func pairingChanged(){
        guard phase == .idle else {return}
        needsPairing=false;installedHere=false;checked=false;readyForLogin=false;supportStep = .idle;fault=nil
    }
    /// With `next`, that account also becomes the one in use. Leaving the
    /// sign-in page goes back to the one before.
    func signIn(_ next:Brain?=nil){
        guard phase == .idle,!signingIn else {return}
        let before=brain
        if let next {use(next)}
        guard !signedIn else {return}
        signingIn=true;dismissError()
        auth=Task{
            defer {signingIn=false;signedIn=connected;auth=nil}
            do { if brain.routed {try await account.routerLogin()} else {try await account.browserLogin()} }
            catch is CancellationError {Brain.chosen=before;brain=before}
            catch { explain(.account((error as? GlideError)?.message ?? "Couldn’t sign in. Check your internet connection and try again.",at:brain.account)) }
        }
    }
    func cancelSignIn(){auth?.cancel()}
    /// Saves an OpenRouter key its owner copied and switches to it. Says what was wrong otherwise.
    func connect(key:String) async -> String? {
        do {
            guard try await RouterCatalog.accepts(key) else {return "OpenRouter didn’t accept that key."}
            guard phase == .idle,!signingIn else {return "Finish the call first."}
            try RouterVault.write(key)
        }
        catch {return (error as? GlideError)?.message ?? "Couldn’t reach OpenRouter. Check your connection."}
        use(.mix);signedIn=connected;dismissError()
        return nil
    }
    /// Local dictation needs no key. Mobile Dive's own mix listens locally from now on.
    func useLocalVoice(){
        guard phase == .idle,!signingIn else {return}
        EarsChoice.current = .local
        if brain != .mix {Brain.chosen = .mix;brain = .mix}
        signedIn=connected;lastAnswer=nil;dismissError()
    }
    /// The listening engine or the language changed in Settings.
    func voiceChoiceChanged(){signedIn=connected}
    func signOut(){
        guard !signingIn,phase == .idle else {return}
        do {if brain.routed {try RouterVault.clear()} else {try account.logout()};signedIn=connected;lastAnswer=nil;dismissError()}
        catch {explain(.account("Unlock your phone and try again."))}
    }

    private func explain(_ problem:FlightFault?,path:FlightPath?=nil) {
        fault=problem
        if problem != nil || path != nil {report=(path ?? FlightPath()).report(problem)}
    }

    // Fixed milestones and counts only. Never store a frame, app name,
    // search string, credential, answer, service message or pairing data.
    private func audit(_ code:String){
        knownPhase=code
        let times=latencies.sorted()
        let readFailures=retiredReads.merging(driver?.readFailures ?? [:],uniquingKeysWith:+)
        let report:[String:Any]=["lookups":readFailures,"reconnections":recoveryCount,"commands":session?.counters ?? [:],"phase":code,"events":events,"taps":taps,"navigation":switches,
            "frames":frames,"mic":session?.voice.deliveredFrames ?? 0,"dropped":session?.voice.droppedFrames ?? 0,
            "rejected":rejected,"seconds":activeSeconds,"views":Int(revision),
            "medianTapMS":times.isEmpty ? 0:times[times.count/2],"updated":Int(Date().timeIntervalSince1970)]
        if let d=try? JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]) {
            try? d.write(to:URL.documentsDirectory.appending(path:"flight-live.json"),options:[.atomic,.completeFileProtection])
        }
    }
    func start(){
        guard signedIn,phase == .idle,!signingIn,app.applicationState == .active,app.isProtectedDataAvailable else {return}
        guard PairStore.present else {explain(.pairSaved);return}
        guard AVAudioApplication.shared.recordPermission != .denied else {explain(.microphone);return}
        fresh()
        begin(test:false)
    }
    func checkConnection(){
        guard phase == .idle,!signingIn,app.applicationState == .active,app.isProtectedDataAvailable,PairStore.present else {return}
        fresh()
        begin(test:true)
    }
    private func fresh(){tries=0;prepared=false;resume=false;follow=nil}
    /// The owner came back after sorting out what stopped setup.
    private func again(_ fault:FlightFault){
        guard app.isProtectedDataAvailable,PairStore.present else {return}
        let install=fault.fix == .prepare, count=tries
        fresh();tries=count+1
        begin(test:true,prepare:install)
    }
    func prepareControls(){
        guard supportStep == .offer,phase == .idle,!signingIn,
              app.applicationState == .active,app.isProtectedDataAvailable,PairStore.present else {return}
        fresh();prepared=true
        begin(test:true,prepare:true)
    }
    private func begin(test:Bool,prepare:Bool=false,fromControl:Bool=false,path initialPath:FlightPath?=nil){
        let id=UUID(),route=RecoveryTunnel(),control=FlightDriver(),path=initialPath ?? FlightPath()
        ticket=id;tunnel=route;driver=control;link=path
        checking=test;checked=false;restoreData=false
        preparing=prepare;installedHere=false
        if test {readyForLogin=false}
        supportStep = prepare ? .checking : .idle
        path.mark(prepare ? "prepare" : (test ? "check":"start"))
        phase = .waking;status="Starting the local connection…";fault=nil;lastAnswer=nil
        retiredReads.removeAll();recoveryCount=0
        pending=false;taps=0;events=0;switches=0;frames=0;rejected=0;latencies=[];activeSeconds=0
        ask=nil;stranger=nil;stuck=false;spoken=0;rejoins=0;lastApp=nil;outside=0
        launched=now;started=0;lastContext=0;arriving=0;tapped=0;lastAudit=0;revision=0;pid=0
        audit("opening")
        app.isIdleTimerDisabled=test // Auto-Lock would end a download or check.
        watchdog=Task{[weak self] in
            while !Task.isCancelled {
                do{try await Task.sleep(for:.milliseconds(180))}catch{return}
                guard let self,self.ticket==id else {return}
                self.tick(id)
            }
        }
        if fromControl {askFirst(id,path:path);return}
        let opener=FlightConnector(route:route,driver:control,path:path,host:.init(
            check:{[weak self] in guard let self else {throw CancellationError()};try self.check(id)},
            waitActive:{[weak self] in try await self?.waitActive(id,limit:$0)},
            say:{[weak self] in self?.status=$0},
            leaveCellular:prepare ? nil : {[weak self] in try await self?.leaveCellular(id,path:path)},
            renewed:{[weak self] in self?.tunnel=$0;self?.driver=$1}))
        connector=opener
        call=Task{
            do {
                if !test {
                    await SessionNotices.requestIfNeeded()
                    try check(id)
                    try await waitActive(id,limit:8)
                }
                let data=try PairStore.read()
                // The owner's own VPN may be the only way to the download, and
                // starting ours disconnects it. So download first.
                let files=prepare ? try await download(id,path:path) : nil
                launched=now
                path.mark("route-start")
                try await route.start(service:FlightPort.remembered() ?? FlightPort.usual)
                try check(id)
                path.mark("route-up")
                try await waitActive(id,limit:6)
                try await openLocal(data,id:id,connector:opener,path:path,files:files)
                try check(id)
                guard app.applicationState == .active else {throw CancellationError()}
                if test {
                    if prepare {FlightAssets.discard()} // iOS has the image now.
                    checked=true;readyForLogin=true
                    if resume && signedIn {resume=false;follow = .start}
                    finish(nil,code:"check-passed")
                } else {
                    guard signedIn else {throw CancellationError()}
                    // While the owner chooses what to share, so that the first
                    // tap and the first app to open don't wait.
                    let ready=opener.driver
                    var pose=await ready.readPose()
                    if pose==nil {pose=await ready.readPose()}
                    if let pose,pose.folds {path.fact("Screens",pose.note)}
                    try check(id)
                    if app.applicationState != .active {try await waitActive(id,limit:6)}
                    Task {await ready.prepare()}
                    path.mark("picker")
                    present(id)
                }
            } catch is CancellationError {if ticket==id {stop()}}
            catch is SupportOffer {
                guard ticket==id else {return}
                readyForLogin=false
                // Carry on into the download. The setup screen said so before.
                if prepared {supportStep = .offer}
                else {prepared=true;resume = !test;supportStep = .checking;follow = .prepare}
                finish(nil,code:"setup-needed")
            }
            catch {
                guard ticket==id else {return}
                var problem=readable(error)
                if preparing && problem == .panelOpen {problem = .paused}
                if problem == .pairingRejected {needsPairing=true;path.mark("pairing-rejected")}
                let setup=preparing || (40...59).contains(problem.code)
                if setup || problem.fix != .retry {readyForLogin=false}
                if problem.passes,tries<3,app.applicationState == .active {tries+=1;follow = .retry}
                finish(problem,code:setup ? "setup-stopped" : (knownPhase=="connected" ? "context-unavailable":"connection-failed"))
            }
        }
    }

    private func openLocal(_ data:Data,id:UUID,connector:FlightConnector,path:FlightPath,files:URL?=nil,afterInstall:Bool=false) async throws {
        if preparing && path.kind != .wifi {throw FlightFault.supportWiFi}
        try await connector.open(data)
        try check(id)
        needsPairing=false
        audit("connected")
        status="Checking controls…"
        guard try await verifySupport(id,data:data,connector:connector,path:path,files:files,afterInstall:afterInstall) else {return}
        try await verifyFront(id,control:connector.driver,path:path)
        if restoreData {
            path.mark("waiting-on")
            status="Controls connected. Now turn Airplane Mode off, or Cellular Data back on, and return here."
            try await waitPath(id,path:path,online:true)
            restoreData=false
            status="Verifying the connection…"
            try await waitActive(id,limit:6)
            guard connector.route.connected else {path.mark("route-down");throw FlightFault.vpnLost}
            try await verifyFront(id,control:connector.driver,path:path)
            path.mark("restored")
        }
    }
    /// iOS closes its pairing service while cellular is the only network. It
    /// opens again on Wi-Fi or offline, and a link made then keeps working after
    /// cellular returns. The owner changes the setting, never Mobile Dive.
    private func leaveCellular(_ id:UUID,path:FlightPath) async throws {
        path.mark("waiting-off")
        restoreData=true
        status="iOS can’t open controls on cellular alone. Turn on Airplane Mode in Control Center, then close Control Center. You’ll turn it off again in a moment."
        try await waitPath(id,path:path,online:false)
        restoreData=path.kind != .wifi
        status="Checking iPhone controls…"
        path.mark("retry-after-change")
    }

    // Production preflight, setup and local checks all use the same verified
    // link. An install is allowed only on the dedicated consent action.
    private func verifySupport(_ id:UUID, data:Data, connector:FlightConnector,
                               path:FlightPath, files:URL?, afterInstall:Bool) async throws -> Bool {
        try check(id)
        let control=connector.driver
        let state=await control.support()
        try check(id)
        path.mark(state.stage)
        if let problem=state.fault(afterInstall:afterInstall) {throw problem.traced(state.stage)}
        if state == .ready {
            if checking {
                // A pre-existing setup can use a legacy mount. A fresh
                // Cryptex installation must also appear in the new inventory.
                let installed=await control.installedImageStatus()
                try check(id)
                path.mark(installed == 1 ? "image-present" : (installed == 2 ? "image-other":"inventory-unavailable"))
                if afterInstall && installed != 1 {throw FlightFault.settling.traced("inventory \(installed)")}
            }
            if !preparing { supportStep = .idle }
            return true
        }
        guard !afterInstall else {throw FlightFault.settling.traced(state.stage)}
        guard checking, preparing, let files else {throw SupportOffer()}

        try await installImage(id,files:files,connector:connector,path:path)
        try check(id)
        supportStep = .verifying
        path.mark("refresh-services")
        // Service discovery was captured when the first connection opened.
        // Recreate the route too, so nothing from before the install remains.
        var previous=connector
        for delay in [2200,3500,6000] {
            await previous.driver.close()
            try check(id)
            guard await previous.route.close() else {throw FlightFault.vpnStop}
            try check(id)
            try await Task.sleep(for:.milliseconds(delay))
            try await waitActive(id,limit:6)
            guard path.kind == .wifi else {throw FlightFault.supportWiFi}
            let next=previous.successor()
            self.connector=next;driver=next.driver;tunnel=next.route
            try await next.route.start(service:FlightPort.remembered() ?? FlightPort.usual)
            try check(id)
            try await waitActive(id,limit:6)
            do {
                try await openLocal(data,id:id,connector:next,path:path,afterInstall:true)
                if !installedHere {path.mark("verified-after-refresh")}
                return false
            } catch let problem as FlightFault where problem == .settling && delay < 6000 {
                // Some developer services register later than the image.
                // This is only another inventory check, never another write.
                path.mark("wait-for-services")
                previous=next
            }
        }
        throw FlightFault.settling
    }

    private func download(_ id:UUID,path:FlightPath) async throws -> URL {
        path.mark("image-download")
        supportStep = .downloading(0)
        do {
            let folder=try await FlightAssets.prepare { [weak self] percent in
                Task { @MainActor [weak self] in
                    guard let self,self.ticket==id,case .downloading(let last)=self.supportStep,
                          (last...100).contains(percent) else {return}
                    self.supportStep = .downloading(percent)
                }
            }
            try check(id)
            path.mark("image-verified",note:FlightAssets.source)
            supportStep = .connecting
            return folder
        } catch is CancellationError {throw CancellationError()}
        catch {path.mark("download-failed",note:FlightAssets.source);throw error}
    }

    private func installImage(_ id:UUID, files:URL, connector:FlightConnector, path:FlightPath) async throws {
        let control=connector.driver
        func allowed() throws {
            try check(id)
            guard app.applicationState == .active else {throw FlightFault.paused}
            guard connector.route.connected else {throw FlightFault.vpnLost}
            guard path.kind == .wifi else {throw FlightFault.supportWiFi}
        }
        try allowed()
        supportStep = .signing
        guard let request=await control.appleRequest(files) else {throw FlightFault.request}
        try allowed()
        path.mark("ticket-request")
        let signature:Data
        do {signature=try await FlightAssets.ticket(for:request)}
        catch is CancellationError {throw CancellationError()}
        catch {path.mark("ticket-failed");throw error}
        try allowed()
        path.mark("image-install")
        supportStep = .installing
        let installed=await control.installSupport(files,ticket:signature)
        try check(id)
        switch installed {
        case 1: installedHere=true;path.mark("image-confirmed")
        case 2: path.mark("image-arrived-elsewhere")
        default:
            // The service can restart as the new image becomes available.
            // Reopen once for a read-only check. Never resend the installation.
            path.mark("image-unconfirmed")
            let label:String
            switch installed {
            case -1: label="install-guard"
            case -2: label="install-connection"
            case -3: label="install-header"
            case -4: label="install-payload"
            case -5: label="install-interrupted"
            case -6: label="install-declined"
            case -7: label="inventory-pending"
            default: label="install-unknown"
            }
            path.mark(label)
            if installed == -1 {throw FlightFault.install.traced(label)}
        }
    }

    private func verifyFront(_ id:UUID,control:FlightDriver,path:FlightPath) async throws {
        try check(id)
        let own=ProcessInfo.processInfo.processIdentifier
        var front=await control.current(budget:3800)
        // A stalled reader is separate from the link, and iOS can hold on to an
        // old answer. Ask again on a new channel before believing either.
        for pause in [0,400,900] {
            try check(id)
            if front?.valid==true,front?.pid==own {break}
            path.mark("context-retry",note:front?.valid==true ? "other":front?.reason)
            try await Task.sleep(for:.milliseconds(pause))
            front=await control.reopenContext()
        }
        try check(id)
        guard let front,front.valid else {
            path.mark("context-failed",note:front?.reason);throw FlightFault.foreground.traced(front?.reason ?? "no reply")
        }
        guard front.pid != own else {stranger=nil;path.mark("front");return}
        // iOS itself says this app is active, which a stale lookup can't undo.
        guard app.applicationState == .active else {path.mark("context-other");throw FlightFault.panelOpen}
        stranger=front.pid
        path.mark("front-differs")
    }

    private func waitPath(_ id:UUID,path:FlightPath,online:Bool) async throws {
        let deadline=now+32
        var gate=StartGate()
        while now<deadline {
            try check(id)
            // A shared VPN can keep the path up in Airplane Mode. What matters
            // is that cellular isn't the network.
            let changed=online ? path.kind == .wifi || path.kind == .cellular :
                                  path.kind != .cellular && path.kind != .unknown
            if gate.sample(active:changed && app.applicationState == .active,at:now){return}
            try await Task.sleep(for:.milliseconds(120))
        }
        path.mark("change-timeout")
        throw FlightFault.networkChange
    }
    private func readable(_ e:Error)->FlightFault {
        if let fault=e as? FlightFault {return fault}
        if let problem=e as? FlightAssets.Problem {return problem.fault.traced("\(problem) · \(FlightAssets.source)")}
        if let glide=e as? GlideError {return glide.account ? .account(glide.message,at:brain.account) : .service(glide.message,by:brain.routed ? "OpenRouter" : "Skydive")}
        let code=e as NSError
        return .service("Couldn’t reach \(brain.routed ? "OpenRouter" : "OpenAI").",by:brain.routed ? "OpenRouter" : "Skydive").traced("\(code.domain) \(code.code)")
    }
    private func check(_ id:UUID)throws {
        try Task.checkCancellation()
        guard ticket==id,app.isProtectedDataAvailable else {throw CancellationError()}
    }
    private func waitActive(_ id:UUID,limit:Double)async throws{
        var gate=StartGate()
        let end=now+limit
        while now<end {
            try check(id)
            if gate.sample(active:app.applicationState == .active,at:now){return}
            try await Task.sleep(for:.milliseconds(75))
        }
        throw FlightFault.panelOpen
    }
    private func present(_ id:UUID,fromControl:Bool=false){
        let service=dial(), sound=microphone
        sound.use(service.voice)
        let screen=PhoneCapture(pose:driver?.pose.flatMap{$0.folds ? $0:nil}){data in sound.push(data)}
        session=service;capture=screen;phase = .sharing;status=""
        if fromControl {
            screen.onPicker={ [weak self,weak service] in
                guard let self,self.ticket==id else {return}
                self.link?.mark("picker-request")
                if let rtc=service as? PhoneSession {
                    rtc.onStartup={ [weak self] step in
                        if self?.ticket==id {self?.link?.mark(step)}
                    }
                    rtc.prepareOffer()
                }
            }
            screen.onApproval={ [weak self] in
                guard let self,self.ticket==id,self.phase == .sharing else {throw CancellationError()}
                self.link?.mark("approved")
                try self.activity.begin { [weak self] in
                    if self?.ticket==id {self?.stop()}
                }
                self.prepareControlLink(id)
            }
            if SpeechChoice.aloud,BetterVoice.shared.reads("en") {
                let prepared=screen.prepareControlPlayback { voice.begin(systemSpeech:false) }
                link?.mark(prepared ? "voice-output-ready":"voice-output-unavailable")
            }
        }
        screen.onEnd={ [weak self] failure in
            guard let self,self.ticket==id else {return}
            if let (step,code)=self.capture?.failure {self.link?.mark(step.rawValue,note:String(code))}
            if failure != nil,self.phase == .sharing,self.capture?.systemSpeech==true {
                self.link?.mark("system-media-failed")
            }
            self.finish(failure.map{.session($0)},code:failure==nil ? "share-ended":"capture-error")
        }
        screen.onReady={ [weak self,weak service,weak screen] in
            guard let self,self.ticket==id,let service,let screen else {return}
            self.phase = .connecting;self.status=fromControl ? "Connecting…" : "Tap outside the sharing panel to continue."
            self.endPickerTime()
            if screen.systemSpeech {self.link?.mark("system-speech")}
            self.voice.begin(systemSpeech:screen.systemSpeech)
            self.link?.mark("media-ready")
            self.audit("sharing")
            self.call=Task{
                do {
                    if fromControl {
                        try await self.openFromControl(id)
                    } else {
                        try await self.waitActive(id,limit:36)
                        try self.check(id)
                        guard let control=self.driver,let path=self.link,self.tunnel?.connected==true else {throw FlightFault.vpnLost}
                        try await self.verifyFront(id,control:control,path:path)
                        await self.followFold(id,driver:control)
                        guard self.app.applicationState == .active else {throw CancellationError()}
                        self.status="Keep Mobile Dive open."
                    }
                    try self.check(id)
                    self.link?.mark("pre-service")
                    self.audit("connecting")
                    try await service.connect(account:self.account,capture:screen,earlier:nil)
                } catch is CancellationError {if self.ticket==id {self.stop()}}
                catch {
                    let failure=self.readable(error)
                    let code=self.knownPhase=="opening-home" ? "home-failed" :
                        (fromControl && self.knownPhase != "connecting" ? "control-failed":"service-failed")
                    self.dropped(id,service,failure,code:code)
                }
            }
        }
        wire(service,id)
        service.onConnected={ [weak self] in
            guard let self else {throw CancellationError()}
            if fromControl {
                try self.checkControl(id)
                self.link?.mark("channel-open")
                self.frontWatch?.cancel()
                self.frontWatch=nil
                let top=try await self.controlFront(id)
                try self.activate(id,top:top,after:self.now)
                return
            }
            try await self.home(id)
        }
        audit("picker")
        screen.present()
    }
    private func wire(_ service:any PhoneCall,_ id:UUID){
        service.valid={ [weak self] in self?.mediaReady(id)==true }
        service.clear={ [weak self] in self?.ready(id)==true }
        service.onAnswer={ [weak self] value in
            guard let self,self.ticket==id else {return}
            self.lastAnswer=value
            self.notices.answer(value)
        }
        service.onStep={ [weak self] event in
            guard let self,self.ticket==id,!self.recovery.paused else {return}
            switch event {
            case .failed:break
            case .success:self.notices.recovered()
            case .review:self.notices.issue("Skydive skipped a step it isn’t allowed to take. Tell it what to do instead.")
            }
        }
        service.onFrame={ [weak self] in if self?.ticket==id {self?.frames+=1} }
        service.onError={ [weak self,weak service] reason in
            if let self,let service {self.dropped(id,service,reason,code:"service-end")}
        }
        service.onHangup={ [weak self] in if self?.ticket==id {self?.finish(nil,code:"hangup")} }
        service.onAsk={ [weak self] request in
            guard let self,self.ticket==id,self.phase == .live else {return false}
            self.ask=request
            self.speak("Is this OK? "+request.text)
            if self.app.applicationState != .active,await !self.desk.show(request) {await self.comeForward()}
            return self.ticket==id
        }
        service.onAsked={ [weak self] request in
            guard let self,self.ask?.id==request.id || self.ask==nil else {return}
            self.ask=nil
            self.desk.withdraw()
        }
        service.onTrouble={ [weak self] note in
            if self?.ticket==id {self?.link?.mark("skydive-said",note:note)}
        }
        service.perform={ [weak self] action in
            guard let self else {throw CancellationError()}
            return try await self.deliver(action,id:id)
        }
    }
    /// The owner is still sharing, so a call that dropped is dialled again on
    /// the same screen and microphone. Nothing that was planned is repeated.
    private func dropped(_ id:UUID,_ service:any PhoneCall,_ reason:FlightFault?,code:String){
        guard ticket==id,session===service else {return}
        // A long call may drop now and then. Only drops in a row count.
        if now-lineUp>60 {rejoins=0}
        guard phase == .live,rejoins<3,service.mayRejoin,let capture,capture.latestFrame != nil,now-capture.lastAudioAt<3 else {
            finish(reason,code:code);return
        }
        rejoins+=1
        askedAt=max(askedAt,service.busyAt)
        lineUp = .infinity
        link?.mark("rejoin",note:code)
        ask=nil;desk.withdraw()
        let next=dial(), wait=rejoins
        next.resume(after:service)
        service.close()
        session=next
        microphone.use(next.voice)
        wire(next,id)
        next.onConnected={ [weak self,weak next] in
            guard let self,let next else {throw CancellationError()}
            try self.check(id)
            self.revision &+= 1;self.changed=self.now
            next.changeView(self.revision,after:self.now-0.001)
            next.arm()
            self.lineUp=self.now
            self.link?.mark("rejoined")
        }
        let earlier=lastAnswer
        call=Task {
            do {
                try await Task.sleep(for:.milliseconds(500*wait*wait))
                try self.check(id)
                try await next.connect(account:self.account,capture:capture,earlier:earlier ?? "")
            } catch is CancellationError {}
            catch {self.dropped(id,next,self.readable(error),code:"rejoin-failed")}
        }
    }
    private func home(_ id:UUID)async throws {
        try check(id)
        guard let driver,let capture,session != nil,phase == .connecting else {throw CancellationError()}
        if app.applicationState != .active {try await waitActive(id,limit:6)}
        guard capture.latestFrame != nil,now-capture.lastAudioAt<2 else {throw FlightFault.noMedia}
        audit("opening-home")
        let departed=now
        guard await driver.issueHomeFromFlight(before:now+1.4,stranger:stranger) == .sent else {throw FlightFault.home}
        try check(id)
        let end=now+6
        while now<end {
            try await Task.sleep(for:.milliseconds(40))
            try check(id)
            if app.applicationState == .background,now-departed>0.55,capture.lastFrameAt>departed,
               let front=await driver.current(),front.valid,let top=front.pid,
               top != ProcessInfo.processInfo.processIdentifier,
               capture.latestFrame != nil,now-capture.lastAudioAt<1.6,app.applicationState == .background {
                try activate(id,top:top,after:departed)
                return
            }
        }
        throw FlightFault.home
    }
    private func activate(_ id:UUID,top:Int32,after boundary:Double)throws {
        try check(id)
        guard let session,let capture,phase == .connecting,app.applicationState == .background,
              top>0,top != ProcessInfo.processInfo.processIdentifier else {throw CancellationError()}
        guard tunnel?.connected==true else {throw FlightFault.vpnLost}
        guard capture.latestFrame != nil,now-capture.lastAudioAt<1.6 else {throw FlightFault.noMedia}
        recovery.restored();recoveryCount=0
        pid=top;outside=top;revision=1;changed=boundary;lastContext=now;started=now;lineUp=now
        askedAt=now;renewedAt=now
        phase = .live;status=""
        activity.connected()
        session.changeView(revision,after:boundary)
        session.arm()
        link?.mark("live")
        audit("live")
        supervise(id)
    }
    private func ready(_ id:UUID)->Bool {
        mediaReady(id) && !recovery.paused
    }
    private func mediaReady(_ id:UUID)->Bool {
        guard ticket==id,phase == .live,app.applicationState == .background,app.isProtectedDataAvailable,
              let capture,capture.latestFrame != nil,now-capture.lastAudioAt<2 else {return false}
        return true
    }
    private func adopt(_ front:FlightScene,since start:Double,force:Bool=false) {
        guard let top=front.pid,top>0 else {return}
        lastContext=now
        // Still the stale answer after an app was opened. Say so in the report.
        if top==stranger,switches>0,now>arriving+2,!stuck {stuck=true;link?.mark("front-stuck")}
        guard top != pid || force else {return}
        let own=ProcessInfo.processInfo.processIdentifier
        if top != own,pid != own,now>=arriving {lastApp=nil}
        pid=top
        if top != own,!stuck {outside=top}
        // The switch that asked for this app already began a new view.
        guard force || now>=arriving else {return}
        revision &+= 1;changed=start
        session?.changeView(revision,after:start)
    }
    private func supervise(_ id:UUID) {
        monitor=Task { [weak self] in
            while !Task.isCancelled {
                // Beside the inputs, never in front of them.
                do {try await Task.sleep(for:.milliseconds(250))}catch{return}
                guard let self,self.ticket==id,self.phase == .live,let driver=self.driver else {return}
                let previous=self.lastContext
                let wasPaused=self.recovery.paused
                let action=self.recovery.step(at:self.now,lastValid:previous)
                if !wasPaused && self.recovery.paused {
                    self.session?.fence()
                    self.recoveryCount+=1
                    self.notices.recovered()
                    self.notices.stalled()
                    self.audit("recovering")
                }
                let front:FlightScene?
                switch action {
                case .poll:front=await driver.current(budget:2000)
                case .reopenContext:front=await driver.reopenContext()
                case .replaceDriver:front=await self.replaceDriver(id,old:driver)
                }
                guard self.ticket==id else {continue}
                await self.followFold(id,driver:driver)
                guard self.ticket==id else {continue}
                if let front,front.valid {
                    let resumed=self.recovery.paused
                    if resumed {
                        self.notices.recovered()
                    }
                    self.recovery.restored()
                    self.adopt(front,since:previous,force:resumed)
                }
            }
        }
    }

    /// A phone with two screens can be folded, opened or turned at any time.
    /// Follow the lit screen, and drop what was meant for the other one.
    private func followFold(_ id:UUID,driver:FlightDriver) async {
        guard let known=capture?.pose,known.folds,let next=await driver.readPose(),
              ticket==id,self.driver===driver,next != known else {return}
        link?.fact("Screens",next.note)
        link?.mark("fold",note:"using \(next.id) turned \(next.turn)")
        let since=now
        capture?.follow(next)
        guard phase == .live else {return}
        revision &+= 1;changed=since
        session?.changeView(revision,after:since)
    }

    /// Reuse only the already approved, still-connected local route. Never
    /// request pairing, start a new VPN or replay an action in the background.
    private func replaceDriver(_ id:UUID,old:FlightDriver) async ->FlightScene? {
        guard tunnel?.connected==true,let data=try? PairStore.read() else {return nil}
        let replacement=FlightDriver(names:old.names)
        let opened=await replacement.open(data,port:FlightPort.remembered() ?? FlightPort.usual)
        if opened.opening == .ready,old.pose?.folds == true {await replacement.readPose()}
        guard opened.opening == .ready,
              ticket==id,!Task.isCancelled,let front=await replacement.current(budget:2000),
              front.valid,ticket==id,phase == .live,driver===old,!Task.isCancelled else {
            await replacement.close()
            return nil
        }
        retiredReads.merge(old.readFailures,uniquingKeysWith:+)
        driver=replacement
        Task {await replacement.prepare()}
        await old.close()
        return front
    }
    /// Nobody has asked for anything lately. Until then the local route, which
    /// ends without its app, is told once a minute that the call goes on.
    private func forgotten()->Bool {
        if ask != nil || voice.talking {askedAt=now}
        if QuietLimit.over(now-max(askedAt,session?.busyAt ?? 0),sound:level>0.2) {return true}
        if now-renewedAt>=60 {
            renewedAt=now
            // Long calls can outlive the control's cached phase.
            controls.publish(renewal:true)
            Task {_=await tunnel?.progress()}
        }
        return false
    }
    private func tick(_ id:UUID){
        if !app.isProtectedDataAvailable {stop();return}
        if let capture {level=capture.level}
        if phase != .live {
            if case .downloading = supportStep {return} // Its own limits apply.
            if now-launched >= (preparing ? 260 : 170) {finish(.setupTimeout,code:"timeout")}
            return
        }
        activeSeconds=Int(now-started)
        if forgotten() {finish(nil,code:"quiet");return}
        if let capture,now-capture.lastAudioAt>MicWatch.limit+2 {finish(.noMedia,code:"audio-stopped");return}
        if now-lineUp>8 && app.applicationState != .active && (frames==0 || session?.voice.deliveredFrames==0) {
            finish(.noMedia,code:"no-media");return
        }
        if now-lastAudit>3 {audit("live");lastAudit=now}
    }

    private func deliver(_ command:Gesture,id:UUID) async throws ->Bool {
        guard ticket==id else {return false}
        // An app too busy to say it is in front holds up the taps. Leaving it is
        // safe wherever the phone is, and often the only way on.
        func open()->Bool {command.navigation ? mediaReady(id):ready(id)}
        guard open(),!pending,FlightPolicy.supports(command),let driver,let capture,
              let frame=capture.latestFrame,let service=session,service.alive else {rejected+=1;return false}
        pending=true
        defer {if self.ticket==id {pending=false}}
        let origin=now,view=revision
        guard ScreenFrame.hasContrast(frame) else {rejected+=1;return false}
        let requested:String?
        if case let .open(name)=command {
            requested=await driver.resolve(name)
            try check(id)
            guard requested != nil else {rejected+=1;return false}
        } else {requested=nil}
        if command.types,now<tapped+0.2 {
            // A web page takes a moment to focus the field that was tapped.
            // Sent at once, the first letter was lost.
            try await Task.sleep(for:.seconds(tapped+0.2-now))
        }
        try check(id)
        // The monitor follows the foreground app beside this. A switch it saw
        // began a new revision, and this command belongs to the old one. Asking
        // again here cost up to 0.95 s in front of a tap on a heavy web page.
        let deadline=origin+(command.navigation ? 4.5:1.55)
        guard now<deadline,open(),revision==view,service.alive else {rejected+=1;return false}
        if command.navigation {arriving=deadline}
        let sent=await driver.issue(command,app:requested,before:deadline)
        try check(id)
        guard sent == .sent else {arriving=0;rejected+=1;return false}
        events+=1
        switch command {
        case .tap:tapped=now;taps+=1;latencies.append(Int(1000*(now-origin)))
        case .hold:tapped=now;taps+=1
        default:break
        }
        guard command.navigation else {return true}
        lastApp=requested
        switches+=1
        let issued=now
        // iOS reports Home as in front about a second after the press.
        arriving=issued+1.8
        service.fence()
        // Accept the first actual transition instead of sleeping on every launch.
        while capture.lastFrameAt<=issued,now<issued+0.4 {
            try await Task.sleep(for:.milliseconds(15))
            try check(id)
        }
        // Nothing moved: this screen was already the destination.
        let moved=capture.lastFrameAt>issued
        revision &+= 1;changed=issued
        service.changeView(revision,after:moved ? issued : capture.lastFrameAt-0.001)
        return true
    }
    func stop(){follow=nil;tries=9;finish(nil,code:"stopped")}
    private func finish(_ reason:FlightFault?,code:String){
        guard phase != .idle && phase != .stopping else {return}
        let grace=app.beginBackgroundTask(withName:"Close local control")
        endPickerTime()
        frontWatch?.cancel()
        frontWatch=nil
        if !checking {
            let message = code=="quiet" ? "The call ended after 2 minutes without a request." : reason?.message
            notices.finish(message)
        }
        voice.finish()
        ticket=UUID()
        app.isIdleTimerDisabled=false
        phase = .stopping
        let path=link
        if started>0 {
            path?.fact("Call","\(Int(now-started)) s · \(taps) taps · \(switches) app switches · \(session?.errors ?? 0) Skydive errors")
        }
        if let shared=capture?.note {path?.fact("Shared picture",shared)}
        path?.mark(code,note:reason?.label)
        let restore=restoreData
        let oldDriver=driver,route=tunnel,screen=capture
        let next=follow,test=checking,install=preparing
        follow=nil
        status=next==nil ? "":"Trying again…"
        ask=nil;desk.withdraw()
        oldDriver?.stop()
        retiredReads.merge(oldDriver?.readFailures ?? [:],uniquingKeysWith:+)
        driver=nil;tunnel=nil;capture=nil;connector=nil
        call?.cancel();monitor?.cancel();watchdog?.cancel()
        call=nil;monitor=nil;watchdog=nil
        audit(code)
        session?.close();session=nil
        screen?.onReady=nil;screen?.onEnd=nil
        let cleanup = Task { @MainActor in
            defer {
                closing = nil
                // Keep background time until the final refresh, without
                // delaying the intent or a subsequent start.
                let confirmation = controls.pending
                let ended = ticket
                Task { [self] in
                    await confirmation?.value
                    if !test, ticket == ended, phase == .idle, controls.awaitingIdle {
                        path?.mark(CallControl.idleWasRead() ? "control-idle-read" : "control-idle-pending")
                    }
                    path?.close()
                    if grace != .invalid { app.endBackgroundTask(grace) }
                }
            }
            await screen?.stop()
            await activity.end()
            await oldDriver?.close()
            let off=await route?.close() ?? true
            path?.mark(off ? "closed":"vpn-check")
            var problem=off ? reason : .vpnStop
            if !off {audit("vpn-check")}
            let offline=restore && path?.kind != .cellular
            if offline {
                problem=problem ?? .restoreCellular
                if problem?.steps.contains(FlightFault.restoreStep)==false {problem?.steps.insert(FlightFault.restoreStep,at:0)}
            }
            let kept=path
            if let next,off,!offline,problem==nil || next == .retry,app.applicationState == .active,app.isProtectedDataAvailable {
                if next == .retry {try? await Task.sleep(for:.milliseconds(700*tries))}
                if phase == .stopping,app.applicationState == .active,tries<9 {
                    kept?.mark("again",note:problem?.label);kept?.close()
                    link=nil;level=0;pending=false;phase = .idle
                    begin(test:next == .start ? false:next == .prepare ? true:test,prepare:next == .prepare || (next == .retry && install))
                    return
                }
            }
            status=""
            // The owner already agreed to the download. Let Try again resume it.
            supportStep = supportStep == .offer || (preparing && problem?.fix == .prepare) ? .offer : .idle
            link=nil;checking=false;preparing=false
            level=0;pending=false;phase = .idle;signedIn=connected
            explain(problem,path:kept)
            if fault != nil {lastAnswer=nil;checked=false}
            if !off {supportStep = .idle;readyForLogin=false}
        }
        closing = cleanup
    }
}

/// SwiftUI may not have created its first window when the button is pressed.
/// Keep one owner of setup, the local route and the call across both entry points.
@MainActor enum ControlHost {
    static let setup=FlightModel()
    static let live=FlightLive()

    static func press(_ target:CallDestination) async throws {
        let received=ProcessInfo.processInfo.systemUptime
        // The system may show an old action. Never toggle the real call
        // in response to a stale button. Refresh it from the current state.
        guard target != .refresh, target == live.controls.state.action else {
            if let closing = live.closing { await closing.value }
            else { live.controls.publish() }
            return
        }
        if target == .stop {
            _=CallRequest.shared.take()
            live.stop()
            // WidgetKit queries the value as soon as perform() returns.
            await live.closing?.value
            return
        }
        guard live.phase == .idle,!live.signingIn,!setup.busy,!setup.pairing else {return}
        guard UIApplication.shared.applicationState == .background else {
            // Mobile Dive itself was underneath Control Center.
            CallRequest.shared.ask(.start)
            return
        }
        if let fault=missing {
            // Control Center doesn't open the app or show why nothing happened.
            live.tell(fault == .microphone ? fault.message:"Open Mobile Dive and finish setup first.")
            throw fault
        }
        try await live.startFromControl(received:received)
    }

    /// The Action button, a shortcut or Siri. False if the app has to open for it.
    static func toggle() async throws -> Bool {
        let next=live.controls.state.action
        if next == .start {
            guard live.phase == .idle,!live.signingIn,!setup.busy,!setup.pairing,missing == nil,
                  UIApplication.shared.applicationState == .background else {return false}
        }
        try await press(next)
        return true
    }
    /// What the owner still has to do in the app before a call can start elsewhere.
    private static var missing:FlightFault? {setup.repairSuggested ? .pairSaved:live.missing}
}

extension FlightLive {
    fileprivate func tell(_ words:String){notices.finish(words)}
    fileprivate var missing:FlightFault? {
        account.restoreIfNeeded();signedIn=connected
        guard PairStore.present,!needsPairing else {return .pairSaved}
        guard signedIn,supportStep == .idle,UserDefaults.standard.bool(forKey:"flight.completedSetup") else {return .session("Finish setup first.")}
        return AVAudioApplication.shared.recordPermission == .granted ? nil:.microphone
    }
    fileprivate func startFromControl(received:Double) async throws {
        try Task.checkCancellation()
        guard phase == .idle,!signingIn,app.applicationState == .background,
              app.isProtectedDataAvailable else {throw CancellationError()}
        fresh()
        begin(test:false,fromControl:true,path:FlightPath(start:received))
        // Keep the recording intent alive through the system decision and
        // audio activation. ScreenCaptureKit owns the lifetime after that.
        let id=ticket,screen=capture
        do {
            await screen?.startApprovedCapture()
            try Task.checkCancellation()
            // On cancel the intent must release preflight playback before
            // returning, even when there was never a stream or Live Activity.
            if ticket != id {
                await screen?.stop()
                await closing?.value
            }
        } catch {
            if ticket==id {stop()}
            await screen?.stop()
            await closing?.value
            throw error
        }
    }

    /// The sharing panel comes first, so that Cancel leaves the VPN alone.
    private func askFirst(_ id:UUID,path:FlightPath){
        frontGate=ControlFrontGate()
        pickerTime=app.beginBackgroundTask(withName:"Request screen sharing") { [weak self] in
            guard let self,self.ticket==id,self.phase == .sharing else {return}
            self.finish(.session("The sharing panel was open too long. Start again."),code:"picker-expired")
        }
        guard pickerTime != .invalid else {finish(.setupTimeout,code:"picker-unavailable");return}
        path.mark("control-picker")
        present(id,fromControl:true)
    }

    private func endPickerTime(){
        guard pickerTime != .invalid else {return}
        app.endBackgroundTask(pickerTime)
        pickerTime = .invalid
    }

    private func checkControl(_ id:UUID)throws {
        try check(id)
        guard phase == .connecting,app.applicationState == .background else {throw CancellationError()}
        guard let capture,capture.latestFrame != nil,capture.lastAudioAt>0,
              now-capture.lastAudioAt<2 else {throw FlightFault.noMedia}
    }

    /// Only read-only discovery while the approved stream starts.
    private func prepareControlLink(_ id:UUID) {
        guard let route=tunnel,let control=driver,let path=link else {return}
        route.checkExistingRoute()
        connector=FlightConnector(route:route,driver:control,path:path,host:.init(
            check:{[weak self] in guard let self else {throw CancellationError()};try self.checkControl(id)},
            waitActive:{_ in throw FlightFault.panelOpen},say:{_ in}))
    }

    /// No VPN changes or pairing access until both approved tracks arrive.
    private func openFromControl(_ id:UUID) async throws {
        try checkControl(id)
        guard let route=tunnel,let control=driver,let path=link,let opener=connector else {throw CancellationError()}
        let data=try PairStore.read()
        path.mark("route-start")
        try await route.start(service:FlightPort.remembered() ?? FlightPort.usual,
                              launch:.control(allowSwitch:ControlVPN.maySwitch()))
        try checkControl(id)
        path.mark("route-up")
        (session as? PhoneSession)?.gatherCandidates()
        try await opener.open(data,allowRecovery:false)
        try checkControl(id)
        audit("connected")
        async let pose=control.readPose()
        let state=await control.support()
        try checkControl(id)
        path.mark(state.stage)
        guard state == .ready else {
            throw state.fault(afterInstall:false) ?? FlightFault.session("Open Mobile Dive to set up iPhone controls.")
        }
        Task {await control.prepare()}
        if let pose=await pose,pose.folds {
            try checkControl(id)
            capture?.follow(pose)
            path.fact("Screens",pose.note)
        }
        _=try await controlFront(id)
        // A second independent interval runs during service signaling. Even
        // after a good interval, onConnected must perform one fresh read.
        frontGate=ControlFrontGate()
        frontWatch=Task { [weak self] in
            do {
                while !Task.isCancelled {
                    guard let self,self.ticket==id else {return}
                    _=try await self.sampleFront(id,driver:control)
                    try await Task.sleep(for:.milliseconds(100))
                }
            } catch {
                if !Task.isCancelled,self?.ticket==id {self?.frontGate=ControlFrontGate()}
            }
        }
    }

    private func sampleFront(_ id:UUID,driver:FlightDriver) async throws -> Int32? {
        try checkControl(id)
        let front=await driver.current(budget:1500)
        try checkControl(id)
        guard tunnel?.connected==true else {throw FlightFault.vpnLost}
        return frontGate.sample(front?.valid == true ? front?.pid:nil,at:now)
    }

    private func controlFront(_ id:UUID) async throws -> Int32 {
        guard let driver else {throw CancellationError()}
        let end=now+6
        while now<end {
            if let top=try await sampleFront(id,driver:driver),
               let frame=capture?.latestFrame,ScreenFrame.hasContrast(frame) {return top}
            try await Task.sleep(for:.milliseconds(95))
        }
        throw FlightFault.foreground
    }
}

extension FlightAssets.Problem {
    var fault: FlightFault {
        switch self {
        case .wifi: return .supportWiFi
        case .storage: return .storage
        case .mirror: return .download
        case .integrity, .oversized: return .integrity
        case .request: return .request
        case .apple: return .apple
        case .denied, .malformed: return .denied
        }
    }
}

/// The shared microphone goes to one call at a time. A call that is dialled
/// again takes it over without asking the owner to share twice.
final class MicRoute:@unchecked Sendable {
    private let lock=NSLock()
    private weak var input:(any VoiceInput)?
    private var speaking=false,muted=false
    /// Mean square levels: the room before the voice, and while it speaks.
    private var room=0.0,heard=0.0,count=0.0
    func use(_ next:any VoiceInput){lock.withLock{input=next}}
    /// Mobile Dive is about to speak. Muted, the call gets silence, not a gap.
    func speaking(muted:Bool){lock.withLock{
        if !speaking {heard=0;count=0}
        speaking=true;self.muted=muted
    }}
    /// It has finished. Says how loud the voice came back.
    func listening()->String {
        lock.withLock {
            speaking=false;muted=false
            func level(_ power:Double)->Int {Int((10*log10(max(power,1e-9))).rounded())}
            return "heard \(level(count>0 ? heard/count:0)) dB, room \(level(room)) dB"
        }
    }
    func push(_ data:Data){
        let power=data.withUnsafeBytes { bytes in
            let samples=bytes.bindMemory(to:Int16.self)
            return samples.reduce(0.0){let x=Double($1)/32768;return $0+x*x}/Double(max(1,samples.count))
        }
        let (target,silent)=lock.withLock { ()->((any VoiceInput)?,Bool) in
            if speaking {heard+=power;count+=1} else {room=room==0 ? power:room*0.98+power*0.02}
            return (input,muted)
        }
        target?.pushPCM(silent ? Data(count:data.count):data)
    }
}
