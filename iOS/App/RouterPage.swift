import SwiftUI
import UIKit

/// The second way in: models its owner picks, paid for through OpenRouter.
struct RouterPage: View {
    let connect: () -> Void
    /// Says what was wrong with the key, or nothing once it is saved.
    let paste: (String) async -> String?
    let close: () -> Void
    /// Use Mobile Dive with local dictation and no key for now.
    var skip: (() -> Void)? = nil
    @State private var trouble: String?
    @State private var checking = false

    var body: some View {
        FlightPage(title: "OpenRouter", id: "router.done", close: close) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Pick your own models").font(.title.weight(.bold)).tracking(-0.8).accessibilityAddTraits(.isHeader)
                Text("No ChatGPT plan needed. Experimental.")
                    .foregroundStyle(FlightPalette.detail).lineSpacing(3)
            }
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6)
            FlightSection {
                FlightRow(title: "Pay as you go", note: "About 7¢ a request, 22¢ an hour. $1 to start", icon: "creditcard.fill", hue: .mint)
                FlightRow(title: "What is shared", note: "ElevenLabs hears you. Your model sees the screen", icon: "eye.fill", hue: .lilac)
            }
        } bottom: {
            VStack(spacing: 6) {
                if let trouble {
                    Text(trouble).font(.subheadline.weight(.medium)).multilineTextAlignment(.center).padding(.bottom, 4)
                        .accessibilityIdentifier("router.trouble")
                }
                Button("Connect OpenRouter", action: connect).buttonStyle(FlightButton()).accessibilityIdentifier("router.connect")
                Button(checking ? "Checking…" : "Paste a key instead", action: add).buttonStyle(FlightTextButton()).disabled(checking)
                    .accessibilityIdentifier("router.paste")
                if let skip, EarsChoice.isLocal {
                    Button("Continue without a key · local voice", action: skip).buttonStyle(FlightTextButton())
                        .accessibilityIdentifier("router.skip")
                }
            }
            .frame(maxWidth: 370).frame(maxWidth: .infinity).padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 6)
        }
    }
    private func add() {
        guard let key = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), RouterVault.plausible(key) else {
            trouble = "Copy your OpenRouter key first. / Copiez d’abord votre clé OpenRouter."
            return
        }
        checking = true
        trouble = nil
        Task {
            trouble = await paste(key)
            checking = false
        }
    }
}
