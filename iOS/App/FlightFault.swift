import Foundation

/// A failure the owner can act on. The code is stable: it appears on screen, in
/// the copied report and in Docs/Troubleshooting.md. Never reuse a number.
struct FlightFault: Error, Equatable, Sendable {
    enum Fix: Equatable, Sendable { case retry, pair, prepare, appSettings, signIn, none }
    let code: Int
    let title: String
    /// What happened, in one or two sentences.
    let message: String
    /// What to do, in order. Shown as a numbered list.
    var steps: [String] = []
    var fix: Fix = .retry
    /// Fixed words and numbers for the report. Never device or account text.
    var trace: String? = nil

    var label: String { "MD-\(code)" }
    /// Often gone a moment later, so setup tries again by itself first. Nothing
    /// here needs the owner, repeats an input or writes to iOS without a check.
    var passes: Bool { [21, 22, 31, 35, 36, 37, 39, 42, 44, 45, 46, 49, 51, 60, 61, 64].contains(code) }
    /// Waits for something the owner does elsewhere. Coming back is the retry.
    var awaitsReturn: Bool { [38, 40, 41, 52, 61].contains(code) }
    func traced(_ text: String) -> Self {
        var copy = self
        copy.trace = text
        return copy
    }
    static func == (a: Self, b: Self) -> Bool { a.code == b.code }
}
extension FlightFault: LocalizedError { var errorDescription: String? { message } }

extension FlightFault {
    // MARK: 10–19 Pairing
    static let localNetwork = Self(code: 10, title: "Allow Local Network",
        message: "iOS blocked Mobile Dive from finding this iPhone.",
        steps: ["Tap Open Settings and turn on Local Network.",
                "If it’s missing, open Settings → Privacy & Security → Local Network and turn on Mobile Dive.",
                "Come back and try again."], fix: .appSettings)
    static let pairWiFi = Self(code: 11, title: "Join Wi-Fi to pair",
        message: "iOS only pairs over Wi-Fi. The network doesn’t need internet access.",
        steps: ["Turn off Airplane Mode and join a Wi-Fi network you trust.",
                "If you’re away from Wi-Fi, another phone’s hotspot works.",
                "Tap Pair again."], fix: .pair)
    static let pairTimeout = Self(code: 12, title: "Pairing timed out",
        message: "iOS didn’t get a confirmation before Mobile Dive had to stop waiting.",
        steps: ["Tap Pair again, then go straight to Settings → Privacy & Security → Developer Mode.",
                "If Developer Mode isn’t listed, wait 10 seconds, close Settings from the app switcher and open it again. It can appear while Mobile Dive is waiting to pair.",
                "Turn on Developer Mode if it’s off. After the restart, unlock, confirm and pair again.",
                "Choose Mobile Dive and approve."], fix: .pair)
    static let pairDeclined = Self(code: 13, title: "Pairing didn’t finish",
        message: "iOS opened the connection but didn’t confirm the pairing.",
        steps: ["Tap Pair again and choose Mobile Dive in Developer Mode.",
                "If it fails twice, restart your iPhone."], fix: .pair)
    static let pairLocked = Self(code: 14, title: "Keep your iPhone unlocked",
        message: "The phone locked before pairing finished.",
        steps: ["Unlock your iPhone and tap Pair again."], fix: .pair)
    static let pairSaved = Self(code: 15, title: "Pair this iPhone again",
        message: "Mobile Dive couldn’t read its saved pairing.",
        steps: ["Unlock your iPhone and tap Pair again."], fix: .pair)
    static let pairSetup = Self(code: 16, title: "Couldn’t start pairing",
        message: "Mobile Dive couldn’t open its pairing service.",
        steps: ["Close Mobile Dive from the app switcher and open it again.",
                "Tap Pair again. If it still fails, restart your iPhone."], fix: .pair)

    // MARK: 20–29 Local VPN
    static let vpnPermission = Self(code: 20, title: "Allow the local VPN",
        message: "iOS needs your approval to add Mobile Dive Local. It only connects this iPhone to itself.",
        steps: ["Tap Try again, then Allow, and enter your passcode.",
                "On a work or school iPhone, an administrator may block VPNs."])
#if DIVE_EXTERNAL_VPN
    static let vpnStart = Self(code: 21, title: "Connect your Loopback VPN",
        message: "This sideload build of Mobile Dive uses your external VPN to route 10.7.0.1 back to this device (for example WireGuard Loopback).",
        steps: ["Open WireGuard (or StosVPN / sing-box) and turn on your Loopback VPN profile.",
                "Wait 2–3 seconds for the VPN badge to appear.",
                "Return to Mobile Dive and tap Try again."])
#else
    static let vpnStart = Self(code: 21, title: "The local VPN didn’t start",
        message: "Another VPN or a VPN rule may be holding the connection.",
        steps: ["In Settings → General → VPN & Device Management, disconnect other VPNs.",
                "Turn off Connect On Demand for any VPN that keeps coming back.",
                "Tap Try again."])
#endif
    static let vpnLost = Self(code: 22, title: "The local VPN stopped",
        message: "Something turned off Mobile Dive Local while it was in use. That’s usually another VPN reconnecting.",
        steps: ["Turn off Connect On Demand for your other VPN, or disconnect it for now.",
                "Tap Try again."])
    static let vpnStop = Self(code: 23, title: "Turn off the local VPN",
        message: "Mobile Dive couldn’t confirm that Mobile Dive Local is off.",
        steps: ["In Settings → General → VPN & Device Management → VPN, turn off Mobile Dive Local.",
                "Come back and try again."])

    // MARK: 30–39 Opening controls
    static let cellular = Self(code: 30, title: "Start once without cellular",
        message: "iOS refuses new control connections while cellular is the only network.",
        steps: ["Join Wi-Fi, or turn on Airplane Mode in Control Center.",
                "Tap Try again and wait for Mobile Dive to connect.",
                "Turn cellular back on when asked. The session keeps working."])
    static let notFound = Self(code: 31, title: "Controls aren’t running",
        message: "iOS isn’t offering its control service on this iPhone right now.",
        steps: ["Check that Developer Mode is on in Settings → Privacy & Security.",
                "Join Wi-Fi.",
                "Restart your iPhone, unlock it and try again. A restart starts the service again."])
    static let occupied = Self(code: 32, title: "Another VPN is answering",
        message: "Something else replied at the address Mobile Dive uses to reach this iPhone.",
        steps: ["Disconnect other VPN, proxy and ad-blocking apps.",
                "Tap Try again. If it still happens, restart your iPhone."])
    static let pairingRejected = Self(code: 33, title: "Pair this iPhone again",
        message: "iOS no longer recognizes this pairing. That happens after a passcode change, a reset or removing Mobile Dive in Developer Mode.",
        steps: ["Join Wi-Fi and tap Pair again.",
                "Choose Mobile Dive in Settings → Privacy & Security → Developer Mode."], fix: .pair)
    static let identity = Self(code: 34, title: "That wasn’t this iPhone",
        message: "The device that answered couldn’t prove it’s the iPhone you paired. Mobile Dive stopped before sending anything.",
        steps: ["Disconnect other VPNs and try again.",
                "If you restored or replaced this iPhone, pair it again."], fix: .pair)
    static let verification = Self(code: 35, title: "The pairing check stalled",
        message: "iOS answered, then stopped before confirming the pairing.",
        steps: ["Keep the phone unlocked and tap Try again.",
                "If it fails twice, restart your iPhone.",
                "Still stuck? Open Settings here and choose Pair again."])
    static let tunnel = Self(code: 36, title: "The control connection stalled",
        message: "iOS recognized this iPhone but didn’t finish opening its secure control connection. Mobile Dive already tried again.",
        steps: ["Restart your iPhone, unlock it and try again.",
                "Disconnect other VPNs.",
                "If it continues, choose Pair again in Settings here."])
    static let services = Self(code: 37, title: "iOS controls didn’t respond",
        message: "The secure connection opened, but iOS didn’t list its control services.",
        steps: ["Wait a few seconds and tap Try again.", "If it fails twice, restart your iPhone."])
    static let locked = Self(code: 38, title: "Unlock your iPhone",
        message: "iOS only opens controls while the phone is unlocked.",
        steps: ["Unlock your iPhone and tap Try again."])
    static let internalProblem = Self(code: 39, title: "Something went wrong in Mobile Dive",
        message: "The connection couldn’t start inside the app.",
        steps: ["Close Mobile Dive from the app switcher and open it again.",
                "If it keeps happening, tap Details and send the report."])

    // MARK: 40–59 Developer support
    static let developerMode = Self(code: 40, title: "Turn on Developer Mode",
        message: "iOS only offers these controls while Developer Mode is on.",
        steps: ["Open Settings → Privacy & Security → Developer Mode and turn it on.",
                "Restart, unlock, tap Turn On and enter your passcode.",
                "Come back and tap Try again."])
    static let supportWiFi = Self(code: 41, title: "Join Wi-Fi",
        message: "Setup downloads 20.5 MB and needs Wi-Fi once. You can use cellular afterward.",
        steps: ["Join a Wi-Fi network with internet access.", "Tap Try again."], fix: .prepare)
    static let download = Self(code: 42, title: "The download didn’t finish",
        message: "Mobile Dive couldn’t get Apple’s control files from GitHub or its backup, jsDelivr. Finished files are kept.",
        steps: ["Check that this Wi-Fi has internet access.",
                "If your network blocks both sites, connect your usual VPN and tap Try again. The download runs before the local VPN starts."],
        fix: .prepare)
    static let storage = Self(code: 43, title: "Free up some space",
        message: "Mobile Dive couldn’t save the control files. Setup needs about 60 MB.",
        steps: ["Check Settings → General → iPhone Storage.", "Tap Try again."], fix: .prepare)
    static let integrity = Self(code: 44, title: "The files didn’t match",
        message: "A downloaded file wasn’t the one Mobile Dive expects, so nothing was installed.",
        steps: ["Tap Try again to download a fresh copy.",
                "If it repeats, try another network. Some networks replace downloads."], fix: .prepare)
    static let request = Self(code: 45, title: "iOS didn’t give a signing request",
        message: "The phone stopped before Mobile Dive could ask Apple to approve the control files.",
        steps: ["Keep the phone unlocked and tap Try again.", "If it fails twice, restart your iPhone."], fix: .prepare)
    static let apple = Self(code: 46, title: "Couldn’t reach Apple",
        message: "Apple has to approve the control files for this iPhone, and its signing server didn’t answer.",
        steps: ["Check that this Wi-Fi has internet access.",
                "Turn off content filters or DNS blockers. They often block gs.apple.com.",
                "Tap Try again."], fix: .prepare)
    static let denied = Self(code: 47, title: "Apple didn’t approve this version",
        message: "Apple’s signing server declined these control files for this iPhone.",
        steps: ["Check TestFlight for a newer Mobile Dive.",
                "If you’re on an iOS beta, support may arrive after Apple’s next release."], fix: .prepare)
    static let install = Self(code: 48, title: "iOS didn’t install the controls",
        message: "Apple approved the files, but iOS didn’t confirm the installation. Mobile Dive won’t repeat it without checking first.",
        steps: ["Tap Try again to check what’s installed.", "If it still isn’t ready, restart your iPhone and check once more."])
    static let settling = Self(code: 49, title: "iOS is still getting ready",
        message: "The controls are installed, and iOS hasn’t started them yet.",
        steps: ["Wait 30 seconds, then tap Try again.", "If it takes longer, restart your iPhone."])
    static let existing = Self(code: 50, title: "Restart your iPhone",
        message: "Apple’s control files are installed, but the controls aren’t running.",
        steps: ["Restart your iPhone and unlock it.", "Tap Try again.",
                "If you use Xcode with this iPhone, connecting it once also updates the files."])
    static let inventory = Self(code: 51, title: "Couldn’t check what’s installed",
        message: "iOS didn’t say whether the control files are already there, so Mobile Dive left everything alone.",
        steps: ["Keep the phone unlocked, stay on Wi-Fi and tap Try again.", "If it fails twice, restart your iPhone."])
    static let paused = Self(code: 52, title: "Setup paused",
        message: "Mobile Dive left the screen before setup finished.",
        steps: ["Keep Mobile Dive open and tap Try again. Finished downloads are kept."], fix: .prepare)

    // MARK: 60–69 Screen and input
    static let foreground = Self(code: 60, title: "iOS isn’t sharing screen state",
        message: "Controls opened, but iOS didn’t say which app is in front. Only one device can ask at a time.",
        steps: ["Unplug this iPhone from your Mac, or close Xcode, Device Hub and Accessibility Inspector.",
                "Close other apps that control this iPhone.",
                "Restart your iPhone if it still happens."])
    static let panelOpen = Self(code: 61, title: "Come back to Mobile Dive",
        message: "A system panel stayed open, so setup stopped.",
        steps: ["Close the panel, keep Mobile Dive on screen and tap Try again."])
    static let networkChange = Self(code: 62, title: "The network didn’t change in time",
        message: "Mobile Dive was waiting for you to change Airplane Mode or Cellular Data.",
        steps: ["Turn cellular back on if you still need it.", "Tap Try again when you’re ready."])
    static let home = Self(code: 63, title: "The Home Screen didn’t open",
        message: "Mobile Dive couldn’t confirm a safe place to start.",
        steps: ["Keep the phone unlocked and upright, then start again."])
    static let setupTimeout = Self(code: 64, title: "Setup took too long",
        message: "Mobile Dive stopped so the local VPN wouldn’t stay on.",
        steps: ["Tap Try again.", "If it repeats, restart your iPhone."])

    static let restoreCellular = Self(code: 65, title: "Turn cellular back on",
        message: "Mobile Dive stopped while this iPhone was offline.",
        steps: [restoreStep], fix: .retry)
    static let restoreStep = "Turn off Airplane Mode, or turn Cellular Data back on in Control Center."

    // MARK: 70–79 Session
    static func session(_ message: String) -> Self {
        Self(code: 70, title: "Session ended", message: message)
    }
    static let microphone = Self(code: 71, title: "Microphone is off",
        message: "Skydive can’t hear you without the microphone.",
        steps: ["Tap Open Settings and turn on Microphone."], fix: .appSettings)
    static let noMedia = Self(code: 72, title: "Skydive isn’t getting your screen",
        message: "The screen or microphone stopped reaching OpenAI.",
        steps: ["Start again, turn on Microphone and choose Share Entire Screen.",
                "Check your internet connection. If you normally use a VPN, open the guide from Details to keep it connected."])
    static func service(_ message: String, by name: String = "Skydive") -> Self {
        Self(code: 73, title: "Couldn’t reach \(name)", message: message,
             steps: ["Check your internet connection and try again.",
                     "If you normally use a VPN, Mobile Dive Local replaced it for this call. Open the guide from Details to share one VPN instead."])
    }
    static func account(_ message: String, at name: String = "ChatGPT") -> Self {
        Self(code: 74, title: "\(name) needs attention", message: message, fix: .signIn)
    }
    static func refused(_ trouble: ServiceTrouble) -> Self {
        let message: String, steps: [String]
        switch trouble.kind {
        case .usage:
            message = "Your account has reached its Skydive limit."
            steps = ["Check your Skydive usage in ChatGPT.", "Start again after it resets."]
        case .access:
            return Self(code: 76, title: "This account can’t use Skydive",
                message: "OpenAI turned down this ChatGPT account. Mobile Dive is free and has no plan of its own.",
                steps: ["Check your ChatGPT plan. Pro and Business Premium include Skydive. Plus only has a limited trial.",
                        "In the EEA, the UK and Switzerland, only Business Premium includes it.",
                        "To use another account, sign out in Mobile Dive and connect ChatGPT again."]).traced(trouble.note)
        case .setup:
            message = "Skydive didn’t accept how Mobile Dive started the call."
            steps = ["Update Mobile Dive in TestFlight, then try again.",
                     "If it’s up to date, tap Details and send the report."]
        case .expired:
            message = "The call reached the longest time Skydive allows."
            steps = ["Tap Try again to start a new one."]
        case .backlog, .unacknowledged, .rejected, .other:
            message = "Skydive reported a problem and couldn’t continue. Your setup is fine."
            steps = ["Tap Try again.", "If it keeps happening, tap Details and send the report."]
        }
        return Self(code: 75, title: "Skydive stopped the call", message: message, steps: steps).traced(trouble.note)
    }

    /// OpenAI answered the request to start a call with something else.
    static func declined(_ status: Int, _ reply: Data) -> Self {
        let event = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] ?? [:]
        guard !(500...599).contains(status) else {
            return Self.service("Skydive isn’t available right now. OpenAI had a problem starting the call.").traced("HTTP \(status)")
        }
        let trouble = ServiceTrouble(event, status: status)
        return Self.refused(trouble).traced("HTTP \(status) \(trouble.note)")
    }

    static let guide = URL(string: "https://github.com/PallavAg/mobile-dive/blob/main/Docs/Troubleshooting.md")!
    var link: URL { URL(string: Self.guide.absoluteString + "#" + label.lowercased()) ?? Self.guide }

    /// Every fixed entry, for tests and for checking the guide.
    static let all: [Self] = [.localNetwork, .pairWiFi, .pairTimeout, .pairDeclined, .pairLocked, .pairSaved, .pairSetup,
        .vpnPermission, .vpnStart, .vpnLost, .vpnStop,
        .cellular, .notFound, .occupied, .pairingRejected, .identity, .verification, .tunnel, .services, .locked, .internalProblem,
        .developerMode, .supportWiFi, .download, .storage, .integrity, .request, .apple, .denied, .install, .settling, .existing, .inventory, .paused,
        .foreground, .panelOpen, .networkChange, .home, .setupTimeout, .restoreCellular,
        .session("Ended."), .microphone, .noMedia, .service("Unavailable."), .account("Expired."),
        .refused(ServiceTrouble([:])), .refused(ServiceTrouble([:], status: 403))]
}

/// An error from Skydive, reduced to fixed words. Its own text can quote what
/// was typed or shown, so that text is never kept, displayed or reported.
struct ServiceTrouble: Equatable, Sendable {
    enum Kind: String, Sendable {
        case backlog, unacknowledged, rejected, usage, access, expired, setup, other
    }
    let kind: Kind
    /// Skydive's short name for the error, only if it looks like a name.
    let code: String

    /// `status` is the answer to starting a call. It says more than the text.
    init(_ event: [String: Any], status: Int? = nil) {
        let body = event["error"] as? [String: Any]
        func field(_ name: String) -> String { body?[name] as? String ?? event[name] as? String ?? "" }
        let named = [field("code"), body?["type"] as? String ?? ""].first { !$0.isEmpty } ?? ""
        let plain = !named.isEmpty && named.utf8.count <= 40 &&
            named.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
        code = plain ? named : "unnamed"
        let text = (event["error"] as? String ?? field("message")).lowercased()
        func says(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if let status {
            kind = [401, 403].contains(status) ? .access : status == 429 ? .usage : .setup
            return
        }
        switch code {
        case "usage_limit_reached", "insufficient_quota": kind = .usage
        case "session_expired": kind = .expired
        case "invalid_session": kind = .setup
        case "forbidden", "unauthorized", "access_denied", "permission_denied", "not_entitled": kind = .access
        default:
            if says("awaiting results") { kind = .backlog }
            else if says("outstanding input") { kind = .unacknowledged }
            else if says("computer-profile event") { kind = .rejected }
            else if says("not entitled", "access denied", "permission denied", "not have access") { kind = .access }
            else { kind = .other }
        }
    }
    var note: String { "\(code) \(kind.rawValue)" }
    /// During a call an error turns down one message or drops what was planned,
    /// and Skydive looks again. It closes the call itself when it is over.
    /// Only these can't get better by carrying on.
    var ends: Bool { kind == .usage || kind == .expired }
}

/// What the search for the pairing service established, apart from any one try.
struct FlightFinding: Equatable, Sendable {
    var last = FlightAttempt.at(.dial, .timeout)
    var cellularOnly = false
    var searched = false
    var answeredForAll = false
    var localNetworkDenied = false
    var developerMode: Bool? = nil
}

extension FlightFault {
    /// Name the most useful cause. Developer Mode comes first because every
    /// later symptom can follow from it.
    static func opening(_ finding: FlightFinding) -> Self {
        let opening = finding.last.opening
        if finding.developerMode == false || opening == .developerMode { return .developerMode }
        switch opening {
        case .pairing: return .pairingRejected
        case .identity: return .identity
        case .locked: return .locked
        case .verification: return .verification
        case .listener, .transport: return .tunnel
        case .discovery: return .services
        case .refused, .unreachable, .timeout, .silent:
            if finding.cellularOnly { return .cellular }
            if finding.answeredForAll { return .occupied }
            if finding.localNetworkDenied && !finding.searched { return .localNetwork }
            return .notFound
        case .developerMode: return .developerMode
        case .ready, .local, .stopped: return .internalProblem
        }
    }
}
