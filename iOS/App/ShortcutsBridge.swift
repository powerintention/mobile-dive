import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Zero-vision Shortcuts & a-Shell mini bridge settings

enum ShortcutsChoice {
    static let enabledKey = "flight.shortcutsBridgeEnabled"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}

enum BridgeCommand: Sendable, Equatable {
    case runShortcut(name: String, input: String?)
    case runAShell(command: String)
    case piloesFeedback(confirmed: Bool, missionId: String?, note: String?)
}

enum AShellRisk: String, Sendable, Equatable {
    case destructive
    case networkMutation
    case privilegeOrSystem
    case remoteCodeOrGitPush
}

/// Pure-Foundation URL builder, FR/ES/EN voice parser, and safety gate for
/// iOS Shortcuts (`shortcuts://`) and `a-Shell mini` (`ashell://`).
enum ShortcutsBridge {
    static let feedbackYesShortcut = "PILOES Feedback Oui"
    static let feedbackNoShortcut = "PILOES Feedback Non"

    /// Strict query-value character set: encodes `&`, `=`, `+`, `#`, `?`, spaces and Unicode
    /// so no URL parameter injection can happen.
    private static let queryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? ""
    }

    // MARK: URL Builders

    static func shortcutURL(name: String, input: String? = nil) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var raw = "shortcuts://run-shortcut?name=" + encodeQueryValue(trimmed)
        if let input, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            raw += "&input=text&text=" + encodeQueryValue(input)
        }
        return URL(string: raw)
    }

    static func aShellURL(command: String, viaShortcutName: String? = nil) -> URL? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let viaShortcutName, !viaShortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return shortcutURL(name: viaShortcutName, input: trimmed)
        }
        return URL(string: "ashell://run?command=" + encodeQueryValue(trimmed))
    }

    static func feedbackShortcutURL(confirmed: Bool, missionId: String? = nil, note: String? = nil) -> URL? {
        let name = confirmed ? feedbackYesShortcut : feedbackNoShortcut
        var parts = [String]()
        if let missionId, !missionId.isEmpty { parts.append("mission=\(missionId)") }
        parts.append("vote=\(confirmed ? "oui" : "non")")
        if let note, !note.isEmpty { parts.append("note=\(note)") }
        return shortcutURL(name: name, input: parts.joined(separator: ";"))
    }

    static func url(for command: BridgeCommand) -> URL? {
        switch command {
        case .runShortcut(let name, let input):
            return shortcutURL(name: name, input: input)
        case .runAShell(let cmd):
            return aShellURL(command: cmd)
        case .piloesFeedback(let confirmed, let missionId, let note):
            return feedbackShortcutURL(confirmed: confirmed, missionId: missionId, note: note)
        }
    }

    // MARK: FR / ES / EN Voice & Text Parser (0 tokens, 0 vision)

    static func parse(_ words: String) -> BridgeCommand? {
        let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folded = VoiceText.fold(trimmed)

        // 1. 1-tap PILOES feedback voice shortcuts
        let feedbackYesPrefixes = ["piloes feedback oui", "piloes feedback yes", "piloes feedback si", "feedback oui"]
        for prefix in feedbackYesPrefixes where folded == prefix || folded.hasPrefix(prefix + " ") {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .piloesFeedback(confirmed: true, missionId: nil, note: rest.isEmpty ? nil : rest)
        }
        let feedbackNoPrefixes = ["piloes feedback non", "piloes feedback no", "feedback non"]
        for prefix in feedbackNoPrefixes where folded == prefix || folded.hasPrefix(prefix + " ") {
            let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .piloesFeedback(confirmed: false, missionId: nil, note: rest.isEmpty ? nil : rest)
        }

        // 2. a-Shell mini commands (FR / ES / EN)
        let aShellPrefixes = [
            "execute dans a-shell mini ", "execute dans a-shell ", "execute dans ashell ",
            "lance dans a-shell mini ", "lance dans a-shell ", "lance dans ashell ",
            "run in a-shell mini ", "run in a-shell ", "run in ashell ",
            "execute in a-shell mini ", "execute in a-shell ",
            "ejecuta en a-shell mini ", "ejecuta en a-shell ", "ejecuta en ashell ",
            "a-shell mini ", "a-shell ", "ashell ", "terminal "
        ]
        for prefix in aShellPrefixes {
            if folded.hasPrefix(prefix) {
                let cmd = dropPrefixPreservingCase(trimmed, foldedPrefix: prefix)
                if !cmd.isEmpty { return .runAShell(command: cmd) }
            }
        }

        // 3. iOS Shortcuts commands (FR / ES / EN)
        let shortcutPrefixes: [(prefix: String, inputSeparator: String)] = [
            ("lance le raccourci ", " avec "),
            ("lancer le raccourci ", " avec "),
            ("execute le raccourci ", " avec "),
            ("executer le raccourci ", " avec "),
            ("raccourci ", " avec "),
            ("run shortcut ", " with "),
            ("run the shortcut ", " with "),
            ("launch shortcut ", " with "),
            ("execute shortcut ", " with "),
            ("shortcut ", " with "),
            ("ejecuta el atajo ", " con "),
            ("lanza el atajo ", " con "),
            ("atajo ", " con ")
        ]
        for item in shortcutPrefixes {
            if folded.hasPrefix(item.prefix) {
                let rest = dropPrefixPreservingCase(trimmed, foldedPrefix: item.prefix)
                guard !rest.isEmpty else { return nil }
                let (name, input) = splitInput(rest, separator: item.inputSeparator)
                if !name.isEmpty {
                    return .runShortcut(name: name, input: input)
                }
            }
        }

        return nil
    }

    // MARK: SafetyGate classification for a-Shell & Shortcuts

    /// Classifies destructive or sensitive shell commands that MUST pass through SafetyGate.
    static func classifyAShellRisk(_ command: String) -> AShellRisk? {
        let lower = command.lowercased()
        let condensed = lower.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let tokens = condensed.split(whereSeparator: { $0 == " " || $0 == ";" || $0 == "&" || $0 == "|" }).map(String.init)
        guard !tokens.isEmpty else { return nil }

        // Destructive filesystem / disk commands
        let destructiveBinaries: Set<String> = ["rm", "rmdir", "dd", "mkfs", "mkfs.ext4", "mkfs.apfs", "shred", "truncate", "wipefs", "fdisk", "diskutil"]
        if tokens.contains(where: { destructiveBinaries.contains($0) }) {
            return .destructive
        }
        if condensed.contains("> /dev/") || condensed.contains("chmod 777") || condensed.contains(":(){") {
            return .destructive
        }

        // Privilege escalation / process control
        let privilegeBinaries: Set<String> = ["sudo", "su", "doas", "kill", "killall", "pkill", "launchctl", "reboot", "shutdown", "halt"]
        if tokens.contains(where: { privilegeBinaries.contains($0) }) {
            return .privilegeOrSystem
        }

        // Remote code execution, shell piping, or destructive git operations
        if condensed.contains("| sh") || condensed.contains("| bash") || condensed.contains("| zsh") ||
           condensed.contains("|sh") || condensed.contains("|bash") || condensed.contains("|zsh") ||
           condensed.contains("git push") || condensed.contains("git reset --hard") ||
           condensed.contains("git clean -f") || condensed.contains("pip install") ||
           condensed.contains("npm install") || tokens.contains("eval") {
            return .remoteCodeOrGitPush
        }

        // Network mutations (POST/PUT/DELETE/PATCH, uploads, transfers)
        let mutatingCurl = condensed.contains("curl") && (
            condensed.contains("-x post") || condensed.contains("-x put") ||
            condensed.contains("-x delete") || condensed.contains("-x patch") ||
            condensed.contains("--request post") || condensed.contains("--request put") ||
            condensed.contains("--request delete") || condensed.contains("--request patch") ||
            condensed.contains(" -d ") || condensed.contains("--data") ||
            condensed.contains(" -f ") || condensed.contains("--form") ||
            condensed.contains("--upload-file") || condensed.contains(" -t ")
        )
        let mutatingWget = condensed.contains("wget") && (condensed.contains("--post-data") || condensed.contains("--post-file"))
        if mutatingCurl || mutatingWget || tokens.contains("scp") || tokens.contains("rsync") || tokens.contains("nc") {
            return .networkMutation
        }

        return nil
    }

    static func requiresSafetyGate(_ command: BridgeCommand, enabled: Bool = true) -> (needsConfirm: Bool, reason: String?) {
        guard enabled else { return (false, nil) }
        switch command {
        case .runAShell(let cmd):
            if let risk = classifyAShellRisk(cmd) {
                return (true, "a-shell-risk:\(risk.rawValue)")
            }
            if let sensitive = SafetyGate.classify(cmd) {
                return (true, "sensitive:\(sensitive.rawValue)")
            }
            return (false, nil)
        case .runShortcut(let name, let input):
            if let sensitive = SafetyGate.classify(name) {
                return (true, "shortcut-sensitive:\(sensitive.rawValue)")
            }
            if let input, let sensitive = SafetyGate.classify(input) {
                return (true, "shortcut-input-sensitive:\(sensitive.rawValue)")
            }
            return (false, nil)
        case .piloesFeedback:
            return (false, nil)
        }
    }

    static func confirmationQuestion(for command: BridgeCommand, reason: String, language: String) -> String {
        let label: String
        switch command {
        case .runAShell(let cmd): label = "a-Shell : \(String(cmd.prefix(100)))"
        case .runShortcut(let name, _): label = "Raccourci « \(String(name.prefix(80))) »"
        case .piloesFeedback: label = "Feedback PILOES"
        }
        switch language {
        case "fr":
            return "Action sensible (\(reason)) — \(label). Confirmez-vous ?"
        case "es":
            return "Acción sensible (\(reason)) — \(label). ¿Confirmas?"
        default:
            return "Sensitive action (\(reason)) — \(label). Confirm?"
        }
    }

    #if canImport(UIKit)
    @MainActor
    static func open(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }
    #endif

    // MARK: Private string helpers

    private static func dropPrefixPreservingCase(_ original: String, foldedPrefix: String) -> String {
        let foldedOrig = VoiceText.fold(original)
        guard foldedOrig.hasPrefix(foldedPrefix) else { return "" }
        // Advance through original string until folded length matches foldedPrefix.
        var idx = original.startIndex
        var consumed = ""
        while idx < original.endIndex && VoiceText.fold(consumed).count < foldedPrefix.count {
            consumed.append(original[idx])
            idx = original.index(after: idx)
        }
        return String(original[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitInput(_ text: String, separator: String) -> (String, String?) {
        let folded = VoiceText.fold(text)
        guard let range = folded.range(of: separator) else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let prefixLen = folded.distance(from: folded.startIndex, to: range.lowerBound)
        let sepLen = separator.count
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex && count < prefixLen {
            idx = text.index(after: idx)
            count += 1
        }
        let name = String(text[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        var afterIdx = idx
        var skipped = 0
        while afterIdx < text.endIndex && skipped < sepLen {
            afterIdx = text.index(after: afterIdx)
            skipped += 1
        }
        let input = String(text[afterIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, input.isEmpty ? nil : input)
    }
}
