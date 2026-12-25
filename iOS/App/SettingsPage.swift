import AVFAudio
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// What to do once the page has closed. Setup needs the screen to itself.
enum SettingsStep { case signIn, router, pair, test, check, guide, forget }

enum ActionButton {
    static let steps = "In iPhone Settings, open Action Button, swipe to Controls and choose Mobile Dive. Press it from any app to start a call and again to end it. You can also say “Hey Siri, start Mobile Dive.”"
}

enum ControlButton {
    static let steps = "Open Control Center, tap +, then Add a Control and choose Mobile Dive. Press it from any app, choose Share Entire Screen and start talking. Press it again to end the call."
}

/// How answers sound. Kept on this phone.
enum SpeechChoice {
    static let speaks = "flight.speaks", better = "flight.betterVoice", listens = "flight.listensWhileSpeaking"
    static var aloud: Bool { UserDefaults.standard.bool(forKey: speaks) }
    /// The microphone stays open while Mobile Dive speaks.
    static var open: Bool { UserDefaults.standard.object(forKey: listens) as? Bool ?? true }
}

struct SettingsPage: View {
    let paired: Bool
    let signedIn: Bool
    let canSignIn: Bool
    let brain: Brain
    let use: (Brain) -> Void
    let go: (SettingsStep) -> Void
    let signOut: () -> Void
    let close: () -> Void
    var voiceChanged: () -> Void = {}
    @Environment(\.scenePhase) private var scene
    @State private var microphone = AVAudioApplication.shared.recordPermission
    @State private var alerts: UNAuthorizationStatus?
    @State private var choosing = false
    @State private var mix = RouterSetup.saved
    @AppStorage(ControlVPN.key) private var switchVPN = ControlVPN.defaultValue
    /// iOS hasn't asked yet, or hasn't said.
    private var unknown: Bool { alerts == nil || alerts == .notDetermined }

    var body: some View {
        FlightPage(title: "Settings", close: close) {
            SettingsSummary(paired: paired, signedIn: signedIn, muted: microphone == .denied, brain: brain)
            FlightSection {
                Status(title: "This iPhone", icon: "iphone", hue: .sky, state: paired ? "Paired" : "Pair", good: paired,
                    id: "settings.pair") { go(.pair) }
                Button { choosing = true } label: {
                    FlightRow(title: "Your AI", note: "\(brain.routed ? (mix.isEmbeddedGGUF ? "GGUF · \(mix.activeModelName)" : mix.isLocal ? "Local · \(mix.activeModelName)" : "Your own mix with \(mix.hands.name)") : "Skydive by OpenAI")", icon: "sparkles", hue: .lilac) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("settings.brain")
                Status(title: LocalizedStringKey(brain.routed ? (mix.isEmbeddedGGUF ? "GGUF embarqué" : mix.isLocal ? "Local server" : brain.account) : brain.account), icon: "person.fill", hue: .mint, state: signedIn ? "Connected" : "Connect", good: signedIn,
                    id: "account") { go(canSignIn ? .signIn : paired ? .guide : .pair) }
                Status(title: "Microphone", note: microphone == .undetermined ? "iOS asks when you start your first call" : nil,
                    icon: "mic.fill", hue: .rose, state: microphone == .granted ? "On" : microphone == .denied ? "Turn on" : nil,
                    good: microphone == .granted ? true : microphone == .denied ? false : nil, leaves: true, id: "settings.mic",
                    action: AppSettings.open)
                Status(title: "Notifications", note: "So \(brain.name) can ask you things while you use other apps",
                    icon: "bell.fill", hue: .lilac,
                    state: alerts == .authorized ? "On" : unknown ? nil : "Turn on",
                    good: alerts == .authorized ? true : unknown ? nil : false, leaves: true, id: "notifications",
                    action: AppSettings.notifications)
            }
            SettingsVoice(changed: voiceChanged)
            TrajectorySettingsSection()
            PiloesMvpSettingsSection()
            FlightSection {
                KeyboardChoice()
                DisclosureGroup { Text(ActionButton.steps) } label: {
                    FlightRow(title: "Action button", note: "Start a call with one press", icon: "button.programmable", hue: .sky)
                }
                .disclosureGroupStyle(FlightDisclosure()).accessibilityIdentifier("flight.action")
                DisclosureGroup { Text(ControlButton.steps) } label: {
                    FlightRow(title: "Control Center", note: "Start a call without leaving your app", icon: "switch.2", hue: .lilac)
                }
                .disclosureGroupStyle(FlightDisclosure()).accessibilityIdentifier("flight.control")
                Switch(title: "Replace another VPN", note: "For calls from Control Center", icon: "network", hue: .mint, on: $switchVPN)
            }
            if paired {
                FlightSection(title: "Something not working?",
                    footer: "Checks use a local VPN that may disconnect another VPN. No screen sharing or call.") {
                    Step(title: "Check connection", note: "See if this iPhone can be controlled", icon: "antenna.radiowaves.left.and.right",
                        hue: .sky, id: "check") { go(.check) }
                    Step(title: "Test one tap", note: "Watch Mobile Dive tap a target", icon: "hand.tap.fill", hue: .lilac, id: "test") { go(.test) }
                    Step(title: "Pair again", note: "If iOS stopped accepting this pairing", icon: "link", hue: .mint, id: "settings.repair") { go(.pair) }
                    Step(title: "Setup guide", note: "Go through setup from the start", icon: "list.bullet", hue: .rose, id: "guide") { go(.guide) }
                    Outside(title: "Fix a problem", note: "Look up a code such as MD-31", icon: "wrench.and.screwdriver.fill", hue: .sky,
                        link: FlightFault.guide)
                }
            } else {
                FlightSection(title: "Something not working?") {
                    Step(title: "Setup guide", note: "Go through setup from the start", icon: "list.bullet", hue: .rose, id: "guide") { go(.guide) }
                    Outside(title: "Fix a problem", note: "Look up a code such as MD-31", icon: "wrench.and.screwdriver.fill", hue: .sky,
                        link: FlightFault.guide)
                }
            }
            SettingsPrivacy(paired: paired, signedIn: signedIn, brain: brain, forget: { go(.forget) }, signOut: signOut)
            FlightSection(title: "About") {
                Outside(title: "GitHub", note: "PallavAg/mobile-dive", icon: "chevron.left.forwardslash.chevron.right", hue: .sky,
                    link: URL(string: "https://github.com/PallavAg/mobile-dive")!)
                Outside(title: "X", note: "@pallavmac", icon: "at", hue: .lilac, link: URL(string: "https://x.com/pallavmac")!)
            }
            Text("Mobile Dive \(Bundle.main.version)").font(.footnote).foregroundStyle(FlightPalette.detail)
                .frame(maxWidth: .infinity).textSelection(.enabled)
        }
        .sheet(isPresented: $choosing, onDismiss: { mix = .saved; voiceChanged() }) {
            YourAIPage(brain: brain, use: use) { choosing = false }
        }
        .task(id: scene) {
            guard scene == .active else { return }
            microphone = AVAudioApplication.shared.recordPermission
            alerts = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
    }
}

/// The one answer most people open this page for.
private struct SettingsSummary: View {
    let paired: Bool
    let signedIn: Bool
    let muted: Bool
    let brain: Brain
    private var words: (title: LocalizedStringKey, note: LocalizedStringKey) {
        if !paired { return ("Set up this iPhone", "Pair it on Wi-Fi, then connect \(brain.account).") }
        if !signedIn { return ("Almost ready", "Connect \(brain.account) to start talking.") }
        if muted { return ("\(brain.name) can’t hear you", "Turn on the microphone to start talking.") }
        return ("Ready to go", "Start a call and say what you need.")
    }
    var body: some View {
        HStack(spacing: 16) {
            FlightCloud(symbol: paired && signedIn && !muted ? "checkmark" : nil, paused: true).frame(width: 74, height: 74)
            VStack(alignment: .leading, spacing: 3) {
                Text(words.title).font(.title2.weight(.bold)).tracking(-0.6).accessibilityAddTraits(.isHeader)
                Text(words.note).font(.subheadline).foregroundStyle(FlightPalette.detail)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 6).padding(.top, 4)
    }
}

/// Something that is either in order or one tap from it.
private struct Status: View {
    let title: LocalizedStringKey
    var note: LocalizedStringKey?
    let icon: String
    let hue: FlightHue
    let state: LocalizedStringKey?
    /// Nil while there is nothing to say yet.
    let good: Bool?
    var leaves = false
    let id: String
    let action: () -> Void

    private var row: some View {
        FlightRow(title: title, note: good == true ? nil : note, icon: icon, hue: hue) {
            if let state {
                HStack(spacing: 6) {
                    if good == true { Image(systemName: "checkmark.circle.fill").accessibilityHidden(true) }
                    Text(state)
                    if good == false { RowArrow(leaves: leaves) }
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(good == true ? FlightPalette.sea : FlightPalette.action)
            }
        }
    }
    var body: some View {
        if good == false {
            Button(action: action) { row }.buttonStyle(RowButton()).accessibilityIdentifier("flight." + id)
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

private struct KeyboardChoice: View {
    @AppStorage(TypingLayout.preference) private var selected = TypingLayout.defaultID
    @State private var choosing = false
    @State private var query = ""

    var body: some View {
        Button { choosing = true } label: {
            FlightRow(title: "Keyboard", note: LocalizedStringKey(TypingLayout.selected(selected).name),
                      icon: "keyboard", hue: .sky) { RowArrow() }
        }
        .buttonStyle(RowButton()).accessibilityIdentifier("flight.keyboard")
        .sheet(isPresented: $choosing, onDismiss: { query = "" }) {
            NavigationStack {
                List {
                    Section {
                        choice(.screen)
                    } footer: {
                        Text("Taps the keys you see. Slower, but works in any language.")
                    }
                    Section("Match your iPhone’s keyboard") {
                        ForEach(TypingLayout.layouts.filter {
                            query.isEmpty || $0.name.localizedStandardContains(query) || $0.id.hasPrefix(query.lowercased())
                        }) { choice($0) }
                    }
                }
                .navigationTitle("Keyboard")
                .searchable(text: $query, prompt: "Find a layout")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { choosing = false } } }
            }
        }
    }

    private func choice(_ layout: TypingLayout) -> some View {
        Button {
            selected = layout.id
            choosing = false
        } label: {
            HStack {
                Text(verbatim: layout.name).foregroundStyle(.primary)
                Spacer()
                if layout.id == selected { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(layout.id == selected ? .isSelected : [])
    }
}

private struct SettingsVoice: View {
    var changed: () -> Void = {}
    @AppStorage(SpeechChoice.speaks) private var speaks = false
    @AppStorage(SpeechChoice.listens) private var listens = true
    @AppStorage(VoiceLanguage.slot) private var language = VoiceLanguage.french.rawValue
    @AppStorage(EarsChoice.slot) private var ears = EarsChoice.local.rawValue
    var body: some View {
        FlightSection(title: "Voice", footer: ears == EarsChoice.local.rawValue
            ? LocalizedStringKey("Local dictation is free and stays on this device. " + (EarsState.note ?? ""))
            : "OpenRouter sends your voice to ElevenLabs, which is paid from your OpenRouter credit.") {
            FlightRow(title: "Language · Langue · Idioma", note: "Dictation, spoken replies and answers", icon: "globe", hue: .sky) {
                Picker("Language", selection: $language) {
                    ForEach(VoiceLanguage.allCases) { option in Text(option.name).tag(option.rawValue) }
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("flight.language")
            }
            FlightRow(title: "Hears you", note: "Speech to text", icon: "ear.fill", hue: .rose) {
                Picker("Hears you", selection: $ears) {
                    ForEach(EarsChoice.allCases) { option in Text(option.name).tag(option.rawValue) }
                }
                .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("flight.ears")
            }
            SpeakSwitch()
            if speaks {
                Switch(title: "Listen while speaking", note: "Talk over the answers any time", icon: "ear.fill", hue: .rose, on: $listens)
            }
        }
        .onChange(of: ears) { _, _ in changed() }
        .onChange(of: language) { _, _ in changed() }
    }
}

/// Local sovereign trajectory memory & 0-token replay controls.
struct TrajectorySettingsSection: View {
    @AppStorage(TrajectoryChoice.enabledKey) private var replayEnabled = true
    @AppStorage(SafetyChoice.enabledKey) private var sensitiveConfirm = true
    @State private var stats = TrajectoryStore.shared.stats()
    @State private var confirmingClear = false
    @State private var clearedNote: String?

    var body: some View {
        FlightSection(
            title: "Trajectoires locales (0 token)",
            footer: LocalizedStringKey(clearedNote ?? "Stockage 100 % local (trajectories.jsonl), indépendant du modèle LLM. Les gestes vérifiés se rejouent en 0 token avec repli automatique sur le modèle si l’écran ne change pas.")
        ) {
            Switch(
                title: "Rejeu 0-token appris (trajectoires locales)",
                note: "Rejouer les gestes vérifiés sans appeler le LLM",
                icon: "arrow.trianglehead.2.clockwise",
                hue: .mint,
                on: $replayEnabled
            )
            .accessibilityIdentifier("flight.trajectoryReplay")
            Switch(
                title: "Confirmation des actions sensibles",
                note: "Demander votre accord avant d’envoyer, publier, acheter/payer, installer ou supprimer (FR/ES/EN)",
                icon: "hand.raised.fill",
                hue: .rose,
                on: $sensitiveConfirm
            )
            .accessibilityIdentifier("flight.sensitiveConfirm")
            FlightRow(
                title: "Macros vocales nommées",
                note: "« Regarde-moi faire <nom> », puis « c’est bon » · rejouées en 0 token par leur nom (1 à 5 gestes)",
                icon: "wand.and.stars",
                hue: .lilac
            ) {
                Text("\(TrajectoryStore.shared.macroCount)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(FlightPalette.detail)
            }
            .accessibilityIdentifier("flight.macroCount")
            FlightRow(
                title: "Trajectoires mémorisées",
                note: LocalizedStringKey("\(stats.totalCount) mémorisées · \(stats.verifiedCount) vérifiées"),
                icon: "tray.full.fill",
                hue: .sky
            ) {
                Text("\(stats.verifiedCount)/\(stats.totalCount)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(FlightPalette.detail)
            }
            .accessibilityIdentifier("flight.trajectoryStats")
            Button { confirmingClear = true } label: {
                FlightRow(
                    title: "Effacer les trajectoires",
                    note: stats.hasBackup ? "Crée une sauvegarde trajectories.jsonl.bak" : "Sauvegarde de secours dans trajectories.jsonl.bak",
                    icon: "trash.fill",
                    hue: .rose
                )
            }
            .buttonStyle(RowButton())
            .disabled(stats.totalCount == 0)
            .opacity(stats.totalCount == 0 ? 0.5 : 1)
            .accessibilityIdentifier("flight.trajectoryClear")
            .confirmationDialog("Effacer les trajectoires locales ?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Effacer (avec sauvegarde .bak)", role: .destructive) {
                    let backedUp = TrajectoryStore.shared.clearWithBackup()
                    stats = TrajectoryStore.shared.stats()
                    clearedNote = backedUp
                        ? "Trajectoires effacées. Sauvegarde de secours enregistrée dans trajectories.jsonl.bak."
                        : "Trajectoires effacées."
                }
            } message: {
                Text("Une copie de secours sera conservée dans Application Support/MobileDive/trajectories.jsonl.bak.")
            }
        }
        .onAppear {
            stats = TrajectoryStore.shared.stats()
        }
    }
}

/// M5 PILOES Master MVP controls: dual-score threshold (0.60 default), Shortcuts/a-Shell bridge,
/// Set-of-Mark numbered overlay, and sovereign Oui/Non feedback counters.
struct PiloesMvpSettingsSection: View {
    @AppStorage(MasterChoice.thresholdKey) private var masterThreshold = MasterChoice.defaultThreshold
    @AppStorage(ShortcutsChoice.enabledKey) private var shortcutsBridgeEnabled = true
    @AppStorage(SetOfMarkChoice.enabledKey) private var setOfMarkEnabled = true
    @State private var feedbackStats = MasterFeedbackStore.shared.stats()
    @State private var pendingAttempt = MasterFeedbackStore.shared.latestPendingAttempt()
    @State private var confirmingClear = false
    @State private var statusNote: String?
    @State private var importingMission = false
    @State private var missionDraft = ""
    @State private var importedMissions: [ImportedMasterMission] = []
    @State private var selectedMission = 0
    @State private var exportText = ""

    private var thresholdLabel: String {
        let mode = masterThreshold >= MasterChoice.strictThreshold ? "Strict" : "MVP"
        return String(format: "%.2f (%@)", masterThreshold, mode)
    }

    var body: some View {
        FlightSection(
            title: "PILOES · Master MVP (M5)",
            footer: LocalizedStringKey(statusNote ?? "Seuil de confiance Master séparé du score de geste local (0,60 MVP par défaut, ajustable jusqu’à 0,95). Un vote Non rétrograde immédiatement la suggestion.")
        ) {
            FlightRow(
                title: "Seuil d’Intention Master",
                note: LocalizedStringKey("Actuel : \(thresholdLabel) · 0,60 MVP → 0,90+ strict"),
                icon: "dial.high.fill",
                hue: .lilac
            ) {
                Stepper(
                    "",
                    value: Binding(
                        get: { MasterChoice.clamp(masterThreshold) },
                        set: { masterThreshold = (MasterChoice.clamp($0) * 20).rounded() / 20 }
                    ),
                    in: MasterChoice.minThreshold...MasterChoice.maxThreshold,
                    step: 0.05
                )
                .labelsHidden()
            }
            .accessibilityIdentifier("flight.masterThreshold")
            Switch(
                title: "Pont Raccourcis & a-Shell mini (0 vision)",
                note: "Exécuter Raccourcis iOS et commandes a-Shell en 0 token avec garde-fou SafetyGate",
                icon: "terminal.fill",
                hue: .mint,
                on: $shortcutsBridgeEnabled
            )
            .accessibilityIdentifier("flight.shortcutsBridge")
            Switch(
                title: "Surcouche numérotée Set-of-Mark",
                note: "« Affiche les numéros », « Appuie sur 3 » en 0 token avec rejet si l’écran change",
                icon: "number.circle.fill",
                hue: .sky,
                on: $setOfMarkEnabled
            )
            .accessibilityIdentifier("flight.setOfMark")
            FlightRow(
                title: "Feedback Master souverain",
                note: LocalizedStringKey("\(pendingDescription)\nAuto OK : \(feedbackStats.autoSuccessCount) · Oui : \(feedbackStats.humanYesCount) · Non : \(feedbackStats.humanNoCount) · Rétrogradées : \(feedbackStats.demotedMissionCount)"),
                icon: "checkmark.seal.fill",
                hue: .sky
            ) {
                HStack(spacing: 8) {
                    Button("Oui") {
                        applyVote(MasterFeedbackStore.shared.recordHumanVoteForLatestAttempt(confirmed: true), confirmed: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(FlightPalette.sea)
                    .disabled(pendingAttempt == nil)
                    .accessibilityIdentifier("flight.masterFeedbackYes")
                    Button("Non") {
                        applyVote(MasterFeedbackStore.shared.recordHumanVoteForLatestAttempt(confirmed: false), confirmed: false)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(pendingAttempt == nil)
                    .accessibilityIdentifier("flight.masterFeedbackNo")
                }
            }
            Button { importingMission = true } label: {
                FlightRow(
                    title: "Importer une mission JSON",
                    note: "Fichier .json de la Master (M5 ou PILOES-Missions-36/37)",
                    icon: "square.and.arrow.down.fill",
                    hue: .mint
                )
            }
            .buttonStyle(RowButton())
            .accessibilityIdentifier("flight.masterMissionImport")
            .fileImporter(isPresented: $importingMission, allowedContentTypes: [.json, .plainText, .text]) { selection in
                importMissionFile(selection)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Ou collez / saisissez une mission")
                    .font(.subheadline.weight(.medium))
                TextField("JSON de mission, ou intention (ex. trouve budget)", text: $missionDraft, axis: .vertical)
                    .lineLimit(2...6)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("flight.masterMissionDraft")
                HStack(spacing: 8) {
                    Button("Charger") { loadMissionDraft() }
                        .buttonStyle(.bordered)
                        .disabled(missionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("flight.masterMissionLoad")
                    Button("Coller") {
                        if let pasted = UIPasteboard.general.string { missionDraft = pasted }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("flight.masterMissionPaste")
                }
            }
            .padding(.vertical, 4)
            if !importedMissions.isEmpty {
                if importedMissions.count > 1 {
                    Picker("Mission", selection: $selectedMission) {
                        ForEach(Array(importedMissions.enumerated()), id: \.offset) { index, item in
                            Text(verbatim: item.payload.intention).tag(index)
                        }
                    }
                    .pickerStyle(.menu)
                }
                if let item = selectedImportedMission {
                    FlightRow(
                        title: "Mission chargée",
                        note: LocalizedStringKey(missionSummary(item)),
                        icon: "target",
                        hue: .lilac
                    )
                }
            }
            Button { launchSelectedMission() } label: {
                FlightRow(
                    title: "Lancer la mission",
                    note: "Enregistre la tentative réelle : Oui / Non s’activent pour cette mission",
                    icon: "play.circle.fill",
                    hue: .mint
                )
            }
            .buttonStyle(RowButton())
            .disabled(importedMissions.isEmpty)
            .opacity(importedMissions.isEmpty ? 0.5 : 1)
            .accessibilityIdentifier("flight.masterMissionLaunch")
            Button { exportReport() } label: {
                FlightRow(
                    title: "Copier / Exporter le bilan JSONL",
                    note: "Copie le bilan vérifié, à coller dans PILOES-Missions-37",
                    icon: "doc.on.doc.fill",
                    hue: .sky
                )
            }
            .buttonStyle(RowButton())
            .accessibilityIdentifier("flight.masterReportExport")
            if !exportText.isEmpty {
                ShareLink(item: exportText) {
                    FlightRow(title: "Partager le bilan JSONL", icon: "square.and.arrow.up", hue: .sky)
                }
                .buttonStyle(RowButton())
                .accessibilityIdentifier("flight.masterReportShare")
            }
            Button { confirmingClear = true } label: {
                FlightRow(
                    title: "Effacer le journal Master",
                    note: feedbackStats.hasBackup ? "Sauvegarde existante : master_feedback.jsonl.bak" : "Sauvegarde réversible dans master_feedback.jsonl.bak",
                    icon: "trash.fill",
                    hue: .rose
                )
            }
            .buttonStyle(RowButton())
            .disabled(feedbackStats.totalEvents == 0)
            .opacity(feedbackStats.totalEvents == 0 ? 0.5 : 1)
            .accessibilityIdentifier("flight.masterFeedbackClear")
            .confirmationDialog("Effacer le journal Master local ?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Effacer (avec sauvegarde .bak)", role: .destructive) {
                    let backedUp = MasterFeedbackStore.shared.clearWithBackup()
                    refreshFeedback()
                    statusNote = backedUp
                        ? "Journal Master effacé (sauvegarde master_feedback.jsonl.bak)."
                        : "Journal Master effacé."
                }
            }
        }
        .onAppear {
            refreshFeedback()
        }
    }

    private var selectedImportedMission: ImportedMasterMission? {
        importedMissions.indices.contains(selectedMission) ? importedMissions[selectedMission] : nil
    }

    private func missionSummary(_ item: ImportedMasterMission) -> String {
        let path = item.payload.piloesPath.joined(separator: " → ")
        let decision: String
        switch item.decision {
        case .autoExecute: decision = "exécution automatique (≥ seuil)"
        case .askHuman: decision = "arbitrage humain requis (sous le seuil)"
        case .rejected: decision = "refusée"
        }
        let assumed = item.assumedMasterScore ? " · score Master absent, 0,60 supposé" : String(format: " · score Master %.2f", item.payload.masterIntentionScore)
        return "\(path) · \(item.payload.intention) · \(item.payload.missionId)\n\(decision)\(assumed)"
    }

    private func acceptImport(_ result: Result<[ImportedMasterMission], MasterMissionImportError>, source: String) {
        switch result {
        case .success(let missions):
            importedMissions = missions
            selectedMission = 0
            statusNote = "\(missions.count) mission\(missions.count > 1 ? "s" : "") chargée\(missions.count > 1 ? "s" : "") depuis \(source). Touchez « Lancer la mission »."
        case .failure(let error):
            importedMissions = []
            selectedMission = 0
            statusNote = error.message
        }
    }

    private func importMissionFile(_ selection: Result<URL, Error>) {
        do {
            let url = try selection.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: MasterMissionImporter.maxBytes + 1) ?? Data()
            acceptImport(MasterMissionImporter.parse(data: data), source: url.lastPathComponent)
        } catch {
            importedMissions = []
            statusNote = "Import interrompu. Aucune mission chargée."
        }
    }

    private func loadMissionDraft() {
        let text = missionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.hasPrefix("{") || text.hasPrefix("[") {
            acceptImport(MasterMissionImporter.parse(text: text), source: "le texte collé")
        } else {
            let payload = MasterMissionImporter.quickMission(intention: text)
            let decision = DualScoreGate.evaluate(payload, masterThreshold: MasterChoice.threshold)
            importedMissions = [ImportedMasterMission(payload: payload, decision: decision, sourceSchema: nil, assumedMasterScore: true)]
            selectedMission = 0
            statusNote = "Mission rapide chargée : \(text). Touchez « Lancer la mission »."
        }
    }

    private func launchSelectedMission() {
        guard importedMissions.indices.contains(selectedMission) else {
            statusNote = "Chargez d’abord une mission JSON."
            return
        }
        let item = importedMissions[selectedMission]
        let result = MasterMissionSession.shared.launch(item.payload, sourceSchema: item.sourceSchema)
        statusNote = result.message
        refreshFeedback()
    }

    private func exportReport() {
        let text = MasterFeedbackStore.shared.exportReportJSONL()
        guard !text.isEmpty else {
            exportText = ""
            statusNote = "Aucun bilan Master à exporter pour l’instant."
            return
        }
        exportText = text
        UIPasteboard.general.string = text
        let count = text.split(whereSeparator: \.isNewline).count
        statusNote = "Bilan JSONL copié (\(count) ligne\(count > 1 ? "s" : "")). Collez-le dans PILOES-Missions-37, ou partagez-le."
        refreshFeedback()
    }

    /// Exact mission awaiting a Oui / Non vote, or a clear "none" message.
    private var pendingDescription: String {
        guard let pendingAttempt else { return "Aucune mission récente en attente de vote" }
        let path = pendingAttempt.piloesPath.joined(separator: " → ")
        let head = path.isEmpty ? pendingAttempt.intention : "\(path) · \(pendingAttempt.intention)"
        return "En attente de vote : \(head) · \(pendingAttempt.missionId)"
    }

    private func refreshFeedback() {
        feedbackStats = MasterFeedbackStore.shared.stats()
        pendingAttempt = MasterFeedbackStore.shared.latestPendingAttempt()
    }

    private func applyVote(_ result: VoteAttributionResult, confirmed: Bool) {
        let vote = confirmed ? "Oui" : "Non"
        switch result {
        case .recorded(let attempt):
            statusNote = confirmed
                ? "Vote Oui attribué à \(attempt.missionId) (tentative \(attempt.attemptId))."
                : "Vote Non attribué à \(attempt.missionId) (tentative \(attempt.attemptId)) — suggestion rétrogradée."
        case .noPendingAttempt:
            statusNote = "Aucune mission récente en attente de vote \(vote)."
        case .alreadyVoted:
            statusNote = "Cette mission a déjà reçu un vote Oui / Non."
        case .rejectedUnattributed:
            statusNote = "Vote ignoré : identifiant de mission non attribuable."
        }
        refreshFeedback()
    }
}

/// Turning it on gets the voice ready. Nobody has to decide about that.
struct SpeakSwitch: View {
    @AppStorage(SpeechChoice.speaks) private var speaks = false
    private let voice = BetterVoice.shared
    var body: some View {
        Switch(title: "Speak replies", note: speaks ? LocalizedStringKey(voice.note) : "Hear the answers",
            icon: speaks ? "speaker.wave.2.fill" : "speaker.slash.fill", hue: .mint, on: $speaks)
            .monospacedDigit()
            .accessibilityIdentifier("flight.speak")
            .task(id: speaks) { if speaks { voice.get() } }
    }
}

struct Switch: View {
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let icon: String
    let hue: FlightHue
    @Binding var on: Bool
    var body: some View {
        FlightRow(title: title, note: note, icon: icon, hue: hue) {
            Toggle(title, isOn: $on).labelsHidden().tint(FlightPalette.sea)
        }
    }
}

private struct Step: View {
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let icon: String
    let hue: FlightHue
    let id: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            FlightRow(title: title, note: note, icon: icon, hue: hue) { RowArrow() }
        }
        .buttonStyle(RowButton()).accessibilityIdentifier("flight." + id)
    }
}

private struct Outside: View {
    let title: LocalizedStringKey
    var note: LocalizedStringKey?
    let icon: String
    let hue: FlightHue
    let link: URL
    var body: some View {
        Link(destination: link) {
            FlightRow(title: title, note: note, icon: icon, hue: hue) { RowArrow(leaves: true) }
        }
        .buttonStyle(RowButton())
    }
}

private struct SettingsPrivacy: View {
    let paired: Bool
    let signedIn: Bool
    let brain: Brain
    let forget: () -> Void
    let signOut: () -> Void
    @State private var leaving = false
    @State private var removing = false
    var body: some View {
        FlightSection(title: "Account and privacy",
            footer: brain.routed
                ? "What your calls send and cost is under Your AI. Mobile Dive is an independent app."
                : "Calls use your ChatGPT allowance. Mobile Dive is an independent app. Its experimental sign-in may appear as Codex.") {
            Outside(title: "Privacy", note: "What is shared, and with whom", icon: "hand.raised.fill", hue: .lilac,
                link: URL(string: "https://mobile-dive.web.app/privacy")!)
            if signedIn {
                Button { leaving = true } label: {
                    FlightRow(title: "Sign out of \(brain.account)", icon: "rectangle.portrait.and.arrow.right", hue: .rose)
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("flight.logout")
                .confirmationDialog("Sign out of Mobile Dive?", isPresented: $leaving, titleVisibility: .visible) {
                    Button("Sign out", role: .destructive, action: signOut)
                }
            }
            if paired {
                Button { removing = true } label: {
                    FlightRow(title: "Remove pairing", icon: "trash.fill", hue: .rose)
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("flight.forget")
                .confirmationDialog("Remove the pairing and local VPN?", isPresented: $removing, titleVisibility: .visible) {
                    Button("Remove pairing", role: .destructive, action: forget)
                } message: {
                    Text("Skydive can’t control this iPhone until you pair again.")
                }
            }
        }
    }
}

private extension Bundle {
    var version: String {
        let read = { (key: String) in self.object(forInfoDictionaryKey: key) as? String ?? "" }
        return "\(read("CFBundleShortVersionString")) (\(read("CFBundleVersion")))"
    }
}
