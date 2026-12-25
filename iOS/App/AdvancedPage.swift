import SwiftUI

/// Any model by name, and the settings sent with it. Everything left alone
/// stays the way we tested it.
struct AdvancedPage: View {
    @Binding var setup: RouterSetup

    var body: some View {
        ChoicePage(title: "Advanced") {
            OwnModel(setup: $setup)
            FlightSection(title: "Settings", inset: 18) {
                Option(title: "Thinking", choice: $setup.tuning.thinking, choices: [(.off, "Off")] + [
                    (.minimal, "Minimal"), (.low, "Low"), (.medium, "Medium"), (.high, "High")])
                Option(title: "Picture size", choice: $setup.tuning.side, choices: [(768, "Small"), (1024, "Medium"), (1536, "Large")])
                Option(title: "Tap positions", choice: $setup.tuning.pixels, choices: [(true, "Pixels"), (false, "Thousandths")])
                Option(title: "Temperature", choice: $setup.tuning.temperature, choices: [0, 0.3, 0.7, 1].map { ($0, $0.formatted()) })
            }
            FlightSection(title: "Timing") {
                Switch(title: "Start before I finish", note: "Opens apps as you name them", icon: "bolt.fill", hue: .lilac, on: $setup.eager)
                Switch(title: "Instant commands", note: "Such as “Open Maps”, “Ouvre Plans”, “Abre Mapas” (EN/FR/ES)", icon: "forward.fill", hue: .sky, on: $setup.instant)
            }
            TrajectorySettingsSection()
            FlightSection(title: "Extra instructions") {
                Words(text: $setup.tuning.words.words, prompt: "Always use metric units.", id: "ai.words")
            }
            FlightSection(title: "Request JSON", footer: trouble) {
                Words(text: $setup.tuning.json.words, prompt: #"{"top_p": 0.9}"#, code: true, id: "ai.json")
            }
            if setup.changes > 0 {
                Button("Reset settings") {
                    withAnimation { setup.tuning = .init(); setup.eager = true; setup.instant = true }
                }
                .buttonStyle(FlightButton(.quiet)).accessibilityIdentifier("ai.reset")
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    private var trouble: LocalizedStringKey? {
        let json = setup.tuning.json?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return json.isEmpty || RouterTuning.object(json) != nil ? nil : "Not valid JSON yet, so it’s left out."
    }
}

private extension Optional where Wrapped == String {
    /// A text field needs words, and none of them means nothing was set.
    var words: String {
        get { self ?? "" }
        set { self = newValue.isEmpty ? nil : newValue }
    }
}

private struct OwnModel: View {
    @Binding var setup: RouterSetup
    @State private var name = ""
    @State private var state = Note.none
    @State private var work: Task<Void, Never>?
    @FocusState private var writing: Bool
    private enum Note: Equatable { case none, looking, testing, unknown, said(LocalizedStringKey, good: Bool) }
    private var typed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var currentId: String { setup.isEmbeddedGGUF ? setup.embeddedGGUF.displayModelName : (setup.isLocal ? setup.local.effectiveModel : setup.hands.id) }
    private var fresh: Bool { !typed.isEmpty && typed != currentId }

    var body: some View {
        FlightSection(title: "Model", footer: "It has to see pictures and use tools.", inset: 18) {
            HStack(spacing: 10) {
                TextField("maker/model", text: $name).font(.body.monospaced()).focused($writing)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.done)
                    .onSubmit { if fresh { look() } }
                    .accessibilityLabel("Model name").accessibilityIdentifier("ai.model")
                if fresh {
                    Button("Use", action: look).font(.body.weight(.semibold)).foregroundStyle(FlightPalette.action)
                        .disabled(state == .looking).accessibilityIdentifier("ai.model.use")
                }
            }
            .padding(.horizontal, 18).frame(minHeight: 58)
            HStack(spacing: 10) {
                note.font(.subheadline).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if state == .looking || state == .testing { ProgressView() }
                else if state == .unknown { action("Use anyway") { take(.named(typed)) } }
                else if !fresh { action("Test", test).accessibilityIdentifier("ai.model.test") }
            }
            .padding(.horizontal, 18).padding(.vertical, 8).frame(minHeight: 58)
        }
        .onAppear { name = currentId }
        .onDisappear { work?.cancel() }
        .onChange(of: name) { if state != .looking { state = .none } }
    }
    private func action(_ title: LocalizedStringKey, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run).font(.body.weight(.semibold)).foregroundStyle(FlightPalette.action).frame(minHeight: 44)
    }
    private var note: Text {
        switch state {
        case .looking: Text("Looking it up…").foregroundStyle(FlightPalette.detail)
        case .testing: Text("Asking for one tap…").foregroundStyle(FlightPalette.detail)
        case .unknown: Text("OpenRouter lists no such model that sees and uses tools.").foregroundStyle(FlightPalette.detail)
        case .said(let words, let good): Text(words).foregroundStyle(good ? FlightPalette.sea : FlightPalette.ink)
        case .none: Text(fresh ? "Not in use yet" : "In use: \(setup.activeModelName)").foregroundStyle(FlightPalette.detail)
        }
    }
    private func look() {
        writing = false
        let wanted = typed
        if setup.isLocal {
            setup.local.model = wanted
            name = wanted
            state = .none
            return
        }
        state = .looking
        work = Task {
            do {
                let list = try await RouterCatalog.models()
                guard !Task.isCancelled, wanted == typed else { state = .none; return }
                if let found = RouterCatalog.find(wanted, in: list) { take(found) } else { state = .unknown }
            } catch { state = .said("Couldn’t reach OpenRouter. Try again.", good: false) }
        }
    }
    private func take(_ model: RouterModel) {
        setup.hands = model
        name = model.id
        state = .none
    }
    private func test() {
        writing = false
        state = .testing
        work = Task {
            let outcome = await RouterProbe.run(setup)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .hit(let seconds): state = .said("Hit the target in \(ModelPrice.seconds(seconds)).", good: true)
            case .turned(let pixels):
                setup.tuning.pixels = pixels
                state = .said("Hit the target counting in \(pixels ? "pixels" : "thousandths"), so taps now do too.", good: true)
            case .missed: state = .said("Missed the target. It may not suit this.", good: false)
            case .failed(let why): state = .said("\(why)", good: false)
            }
        }
    }
}

/// A setting that is ours until its owner picks another.
private struct Option<Value: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var choice: Value?
    let choices: [(value: Value, name: String)]
    var body: some View {
        HStack {
            Text(title).font(.body.weight(.medium)).frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
            Picker(title, selection: $choice) {
                Text("Automatic").tag(Value?.none)
                ForEach(choices, id: \.value) { Text($0.name).tag(Value?.some($0.value)) }
            }
            .labelsHidden().pickerStyle(.menu).tint(choice == nil ? FlightPalette.detail : FlightPalette.action)
        }
        .padding(.leading, 18).padding(.trailing, 8).frame(minHeight: 54)
    }
}

private struct Words: View {
    @Binding var text: String
    let prompt: String
    var code = false
    let id: String
    var body: some View {
        TextField(prompt, text: $text, axis: .vertical).lineLimit(2...8)
            .font(code ? .callout.monospaced() : .body)
            .textInputAutocapitalization(code ? .never : .sentences).autocorrectionDisabled(code)
            .keyboardType(code ? .asciiCapable : .default)
            .padding(.horizontal, 18).padding(.vertical, 14).accessibilityIdentifier(id)
    }
}
