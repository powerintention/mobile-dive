import SwiftUI

/// Who runs the phone, and the choices that change how. Everything applies from
/// the next call.
struct YourAIPage: View {
    let brain: Brain
    let use: (Brain) -> Void
    let close: () -> Void
    @State private var setup = RouterSetup.saved

    var body: some View {
        FlightPage(title: "Your AI", id: "ai.done", close: close) {
            VStack(spacing: 10) {
                Choice(title: "Skydive", note: "On your ChatGPT plan", chosen: brain == .skydive, id: "ai.skydive") { use(.skydive) }
                Choice(title: "Your own mix", note: "OpenRouter or local OpenAI-compatible server", chosen: brain == .mix, id: "ai.mix") { use(.mix) }
            }
            if brain == .mix { MixSections(setup: $setup) } else {
                Text("OpenAI hears you and sees your screen.").modifier(SmallPrint())
            }
        }
        .onChange(of: setup) { _, next in RouterSetup.saved = next }
    }
}
struct SmallPrint: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.footnote).foregroundStyle(FlightPalette.detail).lineSpacing(2)
            .padding(.horizontal, 16).fixedSize(horizontal: false, vertical: true)
    }
}

private struct Choice: View {
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let chosen: Bool
    let id: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(note).font(.footnote).foregroundStyle(FlightPalette.detail)
                }
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(chosen ? FlightPalette.sea : FlightPalette.detail.opacity(0.4))
            }
            .padding(.horizontal, 18).padding(.vertical, 14).contentShape(Rectangle())
            .flightCard()
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(FlightPalette.sea.opacity(chosen ? 0.6 : 0), lineWidth: 1.5))
        }
        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : []).accessibilityIdentifier(id)
    }
}

private struct MixSections: View {
    @Binding var setup: RouterSetup
    @State private var credit: Double?
    @State private var last = RouterTally.last

    var body: some View {
        FlightSection(title: "Provider") {
            Picker("Provider", selection: $setup.provider) {
                ForEach(RouterProvider.allCases) { option in
                    Text(option.name).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .accessibilityIdentifier("ai.provider")
        }
        if setup.isLocal {
            LocalEndpointSection(setup: $setup)
            FlightSection {
                NavigationLink { EarsPage(ears: $setup.ears) } label: {
                    FlightRow(title: "Hears you", note: "\(EarsChoice.isLocal ? EarsChoice.local.name : setup.ears.name)", icon: "ear.fill", hue: .rose) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("ai.ears")
                NavigationLink { AdvancedPage(setup: $setup) } label: {
                    FlightRow(title: "Advanced", note: setup.changes == 0 ? nil : "\(setup.changes) changed",
                        icon: "slider.horizontal.3", hue: .lilac) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("ai.advanced")
            }
            if let last {
                FlightSection(footer: localFooter) {
                    FlightRow(title: "Last call", note: "\(words(last))", icon: "clock.fill", hue: .lilac)
                }
            } else {
                Text(localFooter).modifier(SmallPrint())
            }
        } else {
            FlightSection(footer: footer) { Tradeoff(setup: $setup).padding(18) }
            FlightSection {
                NavigationLink { HandsPage(hands: $setup.hands) } label: {
                    FlightRow(title: "Sees and taps", note: "\(setup.hands.name)", icon: "hand.tap.fill", hue: .sky) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("ai.hands")
                NavigationLink { EarsPage(ears: $setup.ears) } label: {
                    FlightRow(title: "Hears you", note: "\(EarsChoice.isLocal ? EarsChoice.local.name : setup.ears.name)", icon: "ear.fill", hue: .rose) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("ai.ears")
                NavigationLink { AdvancedPage(setup: $setup) } label: {
                    FlightRow(title: "Advanced", note: setup.changes == 0 ? nil : "\(setup.changes) changed",
                        icon: "slider.horizontal.3", hue: .lilac) { RowArrow() }
                }
                .buttonStyle(RowButton()).accessibilityIdentifier("ai.advanced")
            }
            FlightSection(footer: "\(EarsChoice.isLocal ? "On-device dictation hears you." : "ElevenLabs hears you.") \(setup.hands.maker) sees your screen.") {
                if let last {
                    FlightRow(title: "Last call", note: "\(words(last))", icon: "clock.fill", hue: .lilac)
                }
                Link(destination: URL(string: "https://openrouter.ai/activity")!) {
                    FlightRow(title: "OpenRouter credit", icon: "creditcard.fill", hue: .mint) {
                        HStack(spacing: 6) {
                            if let credit { Text(credit, format: .currency(code: "USD")).font(.subheadline.weight(.semibold)).monospacedDigit() }
                            RowArrow(leaves: true)
                        }
                    }
                }
                .buttonStyle(RowButton())
            }
            .task { credit = await RouterCatalog.credit() }
        }
    }
    private var localFooter: LocalizedStringKey {
        let voice = EarsChoice.isLocal ? "On-device dictation hears you." : "ElevenLabs hears you."
        return "\(voice) Your local server (\(setup.local.effectiveModel)) sees your screen. No OpenRouter key needed."
    }
    private var footer: LocalizedStringKey? {
        if setup.hands.passed == nil { return "Not tested by us." }
        return setup.tuning.changes > 0 ? "Tested without your own settings." : nil
    }
    /// What the choices above did for its owner, in numbers only.
    private func words(_ tally: RouterTally) -> String {
        ["\(tally.requests) \(tally.requests == 1 ? "request" : "requests")", tally.each.map { ModelPrice.seconds($0) + " a step" }, ModelPrice.words(tally.dollars * 100)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The three tested places between fast and careful, and what each one means.
private struct Tradeoff: View {
    @Binding var setup: RouterSetup
    private var place: Binding<Double> {
        Binding(get: { Double((setup.preset ?? .balanced).rawValue) }, set: { value in
            guard let preset = RouterSetup.Preset(rawValue: Int(value.rounded())), preset != setup.preset else { return }
            setup.hands = preset.model
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.bold)).tracking(-0.4)
            VStack(spacing: 6) {
                Slider(value: place, in: 0...2, step: 1) { Text("Speed or accuracy") } minimumValueLabel: {
                    Image(systemName: "hare.fill")
                } maximumValueLabel: {
                    Image(systemName: "scope")
                }
                .tint(FlightPalette.sea).opacity(setup.preset == nil ? 0.45 : 1).accessibilityIdentifier("ai.tradeoff")
                .accessibilityValue(Text(title))
                HStack { Text("Faster"); Spacer(); Text("More accurate") }.font(.caption).foregroundStyle(FlightPalette.detail)
            }
            if setup.hands.passed != nil {
                HStack(alignment: .top, spacing: 10) {
                    Fact(value: setup.hands.pace.map(ModelPrice.seconds), label: "a step")
                    Fact(value: setup.hands.passed.map { "\($0) of \(RouterModel.trials)" }, label: "tests passed")
                    Fact(value: setup.hands.each.map(ModelPrice.words), label: "a request")
                }
            }
        }
    }
    private var title: LocalizedStringKey {
        switch setup.preset {
        case .fastest: "Fastest"
        case .balanced: "Balanced"
        case .careful: "Most careful"
        case nil: "Your own pick"
        }
    }
}
private struct Fact: View {
    let value: String?
    let label: LocalizedStringKey
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value ?? "–").font(.headline).monospacedDigit().contentTransition(.numericText())
            Text(label).font(.caption).foregroundStyle(FlightPalette.detail).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}
enum ModelPrice {
    static func words(_ cents: Double) -> String {
        cents < 1 ? "under 1¢" : cents < 100 ? "\(Int(cents.rounded()))¢" : (cents / 100).formatted(.currency(code: "USD"))
    }
    static func seconds(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(1)))) s" }
}
private extension RouterModel {
    var each: Double? { cents.map { $0 / 10 } }
}

private struct EarsPage: View {
    @Binding var ears: RouterSetup.Ears
    var body: some View {
        ChoicePage(title: "Hears you") {
            FlightSection(footer: "Both understand many languages.", inset: 18) {
                ForEach(RouterSetup.Ears.allCases) { option in
                    Pick(title: "\(option.name)", note: option.foresees ? "Can tell when you’re about to finish" : "Waits until you’ve finished",
                        chosen: option == ears) { ears = option }
                }
            }
        }
    }
}

private struct HandsPage: View {
    @Binding var hands: RouterModel
    @State private var others = [RouterModel]()
    @State private var failed = false
    @State private var query = ""
    private var found: [RouterModel] {
        let words = query.trimmingCharacters(in: .whitespaces)
        let known = Set(RouterModel.tested.map(\.id))
        return others.filter { !known.contains($0.id) && (words.isEmpty || $0.name.localizedStandardContains(words) || $0.maker.localizedStandardContains(words)) }
    }
    var body: some View {
        ChoicePage(title: "Sees and taps") {
            if query.isEmpty {
                FlightSection(title: "Tested on an iPhone screen", footer: "Time a step, tests passed, cost a request.", inset: 18) {
                    ForEach(RouterModel.tested) { model in row(model) }
                }
            }
            if !RouterModel.tested.contains(where: { $0.id == hands.id }), query.isEmpty {
                FlightSection(title: "Your pick", inset: 18) { row(hands) }
            }
            FlightSection(title: "Everything else on OpenRouter", footer: "Not tested by us. Some will miss.", inset: 18) {
                if found.isEmpty {
                    Text(failed ? "Couldn’t load the list. Check your connection." : others.isEmpty ? "Loading…" : "No match.")
                        .font(.subheadline).foregroundStyle(FlightPalette.detail).padding(18).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(found.prefix(query.isEmpty ? 12 : 40)) { model in row(model) }
                }
            }
        }
        .searchable(text: $query, prompt: "Search models")
        .task {
            guard others.isEmpty else { return }
            do { others = try await RouterCatalog.models(); failed = others.isEmpty } catch { failed = true }
        }
    }
    private func row(_ model: RouterModel) -> some View {
        Pick(title: "\(model.name)", note: "\(facts(model))", chosen: model.id == hands.id) { hands = model }
    }
    private func facts(_ model: RouterModel) -> String {
        [model.maker, model.pace.map(ModelPrice.seconds), model.passed.map { "\($0) of \(RouterModel.trials)" },
         model.each.map { (model.pace == nil && $0 >= 1 ? "about " : "") + ModelPrice.words($0) }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// A second level inside the sheet, with the same sky and cards.
struct ChoicePage<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) { content }
                .frame(maxWidth: 560).frame(maxWidth: .infinity)
                .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 28)
        }
        .background { FlightSky(calm: true) }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }
}
private struct Pick: View {
    let title: LocalizedStringKey
    let note: LocalizedStringKey
    let chosen: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    Text(note).font(.footnote).foregroundStyle(FlightPalette.detail)
                }
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if chosen { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(FlightPalette.sea) }
            }
            .padding(.horizontal, 18).padding(.vertical, 13).contentShape(Rectangle())
        }
        .buttonStyle(RowButton()).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Local / LAN OpenAI-compatible server settings (llama.cpp, MLX-VLM, Ollama, LM Studio).
private struct LocalEndpointSection: View {
    @Binding var setup: RouterSetup
    @State private var probeState: ProbeNote = .idle
    @State private var probeTask: Task<Void, Never>?
    private enum ProbeNote: Equatable { case idle, testing, said(String, good: Bool) }

    var body: some View {
        FlightSection(title: "Local server", footer: urlFooter, inset: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL").font(.caption).foregroundStyle(FlightPalette.detail)
                TextField(LocalEndpoint.defaultURL, text: $setup.local.baseURL)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityIdentifier("ai.local.url")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Model name").font(.caption).foregroundStyle(FlightPalette.detail)
                    Spacer()
                    Menu("Presets") {
                        ForEach(LocalEndpoint.suggestedModels, id: \.self) { preset in
                            Button(preset) { setup.local.model = preset }
                        }
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(FlightPalette.action)
                }
                TextField("LFM3-VL-2B, Qwen3.5-4B, gemma-4-E2B…", text: $setup.local.model)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("ai.local.model")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            VStack(alignment: .leading, spacing: 4) {
                Text("API key (optional)").font(.caption).foregroundStyle(FlightPalette.detail)
                SecureField("Leave empty if no auth", text: $setup.local.apiKey)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("ai.local.key")
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            HStack(spacing: 10) {
                probeLabel.font(.subheadline).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if probeState == .testing {
                    ProgressView()
                } else {
                    Button("Test") { runProbe() }
                        .font(.body.weight(.semibold)).foregroundStyle(FlightPalette.action)
                        .disabled(!setup.local.isValid)
                        .accessibilityIdentifier("ai.local.test")
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 10).frame(minHeight: 52)
        }
        .onDisappear { probeTask?.cancel() }
        .onChange(of: setup.local) { _, _ in if probeState != .testing { probeState = .idle } }
    }

    private var urlFooter: LocalizedStringKey {
        if let resolved = setup.local.completionsURL {
            return "Endpoint: \(resolved.absoluteString) · 90 s timeout · single request (no 2.2 s retry)."
        }
        return "Enter a valid http:// or https:// address (e.g. http://127.0.0.1:8080/v1)."
    }

    private var probeLabel: Text {
        switch probeState {
        case .idle:
            return Text(setup.local.isValid ? "Ready · no OpenRouter key needed" : "Invalid URL")
                .foregroundStyle(setup.local.isValid ? FlightPalette.sea : FlightPalette.detail)
        case .testing:
            return Text("Testing local server…").foregroundStyle(FlightPalette.detail)
        case .said(let msg, let good):
            return Text(msg).foregroundStyle(good ? FlightPalette.sea : FlightPalette.ink)
        }
    }

    private func runProbe() {
        probeState = .testing
        let snapshot = setup
        probeTask?.cancel()
        probeTask = Task {
            let outcome = await RouterProbe.run(snapshot)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .hit(let seconds):
                probeState = .said("Hit target in \(ModelPrice.seconds(seconds)).", good: true)
            case .turned(let pixels):
                setup.tuning.pixels = pixels
                probeState = .said("Hit target in \(pixels ? "pixels" : "thousandths") (updated).", good: true)
            case .missed:
                probeState = .said("Answered, but missed target. Check vision & tools.", good: false)
            case .failed(let why):
                probeState = .said(why, good: false)
            }
        }
    }
}
