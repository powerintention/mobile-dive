import Foundation

// MARK: - GGUF Binary Header Validation

/// Parsed header of a GGUF v2/v3 model or multimodal projector (.mmproj) file.
struct GGUFHeaderInfo: Codable, Equatable, Sendable {
    /// Little-endian ASCII "GGUF" = 0x46554747 (bytes: 0x47, 0x47, 0x55, 0x46).
    static let expectedMagic: UInt32 = 0x4655_4747
    static let minimumHeaderBytes = 24
    static let supportedVersions: ClosedRange<UInt32> = 2...3

    let magic: UInt32
    let version: UInt32
    let tensorCount: UInt64
    let metadataKVCount: UInt64

    /// Validates raw leading bytes (at least 24 bytes) of a GGUF file.
    static func parse(headerBytes data: Data) throws -> GGUFHeaderInfo {
        guard data.count >= minimumHeaderBytes else {
            throw GGUFValidationError.tooSmall(actualBytes: data.count)
        }
        let magic = readUInt32LE(data, offset: 0)
        guard magic == expectedMagic else {
            throw GGUFValidationError.invalidMagic(found: magic)
        }
        let version = readUInt32LE(data, offset: 4)
        guard supportedVersions.contains(version) else {
            throw GGUFValidationError.unsupportedVersion(version)
        }
        let tensorCount = readUInt64LE(data, offset: 8)
        let kvCount = readUInt64LE(data, offset: 16)
        return GGUFHeaderInfo(
            magic: magic,
            version: version,
            tensorCount: tensorCount,
            metadataKVCount: kvCount
        )
    }

    /// Reads only the first 24 bytes of a file on disk to validate GGUF format without loading gigabytes into RAM.
    static func validateFile(at url: URL) throws -> (header: GGUFHeaderInfo, byteSize: UInt64) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw GGUFValidationError.fileNotFound(url.lastPathComponent)
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size >= UInt64(minimumHeaderBytes) else {
            throw GGUFValidationError.tooSmall(actualBytes: Int(size))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: minimumHeaderBytes) ?? Data()
        let header = try parse(headerBytes: prefix)
        return (header, size)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1]) << 8
        let b2 = UInt32(data[data.startIndex + offset + 2]) << 16
        let b3 = UInt32(data[data.startIndex + offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt64LE(_ data: Data, offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, offset: offset))
        let hi = UInt64(readUInt32LE(data, offset: offset + 4)) << 32
        return lo | hi
    }
}

enum GGUFValidationError: Error, Equatable, Sendable, LocalizedError {
    case fileNotFound(String)
    case tooSmall(actualBytes: Int)
    case invalidMagic(found: UInt32)
    case unsupportedVersion(UInt32)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let name):
            return "Fichier introuvable : \(name)"
        case .tooSmall(let actual):
            return "Fichier GGUF trop petit ou tronqué (\(actual) octets)."
        case .invalidMagic(let found):
            return String(format: "En-tête GGUF invalide (0x%08X attendu 0x46554747).", found)
        case .unsupportedVersion(let v):
            return "Version GGUF non prise en charge : v\(v) (attendu v2 ou v3)."
        case .copyFailed(let msg):
            return "Impossible d’importer le fichier : \(msg)"
        }
    }
}

// MARK: - Device Memory Profile & RAM Budget Guard

enum DeviceMemoryProfile: String, Codable, Equatable, Sendable {
    /// e.g. iPhone 11 Pro (~4 GB RAM) — strict ~2.0 GiB safe jetsam ceiling.
    case compact4GB
    /// e.g. iPad mini A17 Pro (~8 GB RAM) — ~4.8 GiB safe jetsam ceiling.
    case standard8GB
    /// e.g. iPad Pro 16 GB+ — ~8.5 GiB safe jetsam ceiling.
    case highMemory

    static let gib: UInt64 = 1024 * 1024 * 1024
    static let mib: UInt64 = 1024 * 1024

    static func classify(physicalMemoryBytes: UInt64) -> DeviceMemoryProfile {
        let gibValue = Double(physicalMemoryBytes) / Double(gib)
        if gibValue <= 4.5 { return .compact4GB }
        if gibValue <= 9.5 { return .standard8GB }
        return .highMemory
    }

    var safeCeilingBytes: UInt64 {
        switch self {
        case .compact4GB: return 2 * Self.gib // 2.0 GiB
        case .standard8GB: return UInt64(4.8 * Double(Self.gib)) // ~4.8 GiB on 8 GB iPad mini A17 Pro
        case .highMemory: return UInt64(8.5 * Double(Self.gib)) // ~8.5 GiB
        }
    }

    var frenchLabel: String {
        switch self {
        case .compact4GB: return "Profil 4 Go (iPhone compact)"
        case .standard8GB: return "Profil 8 Go (iPad mini A17 Pro)"
        case .highMemory: return "Profil 16 Go+ (iPad Pro)"
        }
    }
}

enum GGUFRAMStatus: Equatable, Sendable {
    case comfortable
    case tight(warning: String)
    case exceedsBudget(warning: String)

    var isBlocked: Bool {
        if case .exceedsBudget = self { return true }
        return false
    }

    var warningMessage: String? {
        switch self {
        case .comfortable: return nil
        case .tight(let w), .exceedsBudget(let w): return w
        }
    }
}

struct GGUFRAMBudget: Equatable, Sendable {
    let profile: DeviceMemoryProfile
    let physicalMemoryBytes: UInt64
    let safeCeilingBytes: UInt64
    let modelBytes: UInt64
    let mmprojBytes: UInt64
    let estimatedPeakBytes: UInt64
    let recommendedCtx: Int
    let recommendedBatch: Int
    let recommendedGPULayers: Int
    let useMmap: Bool
    let useQ8KVCache: Bool
    let status: GGUFRAMStatus

    /// Computes safe Metal/context defaults and jetsam headroom before loading a model.
    static func estimate(
        modelBytes: UInt64,
        mmprojBytes: UInt64 = 0,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        overrideCtx: Int? = nil,
        overrideGPULayers: Int? = nil
    ) -> GGUFRAMBudget {
        let profile = DeviceMemoryProfile.classify(physicalMemoryBytes: physicalMemoryBytes)
        let ceiling = profile.safeCeilingBytes
        let weightsBytes = modelBytes &+ mmprojBytes

        // Choose context window conservatively for available RAM.
        let defaultCtx: Int
        let defaultBatch: Int
        switch profile {
        case .compact4GB:
            defaultCtx = 2048
            defaultBatch = 256
        case .standard8GB:
            if weightsBytes <= UInt64(2.5 * Double(DeviceMemoryProfile.gib)) {
                defaultCtx = 4096
            } else if weightsBytes <= UInt64(3.5 * Double(DeviceMemoryProfile.gib)) {
                defaultCtx = 3072
            } else {
                defaultCtx = 2048
            }
            defaultBatch = 512
        case .highMemory:
            defaultCtx = 4096
            defaultBatch = 512
        }

        let ctx = max(512, min(8192, overrideCtx ?? defaultCtx))
        let gpuLayers = overrideGPULayers ?? 99
        let useQ8KV = true
        let useMmap = true

        // KV cache Q8_0 estimate (~64 KiB/token for 4B-class models) + Metal scratch/runtime (~380 MiB, +160 MiB if mmproj).
        let kvBytes = UInt64(ctx) * (useQ8KV ? 65_536 : 131_072)
        let runtimeOverhead = (380 + (mmprojBytes > 0 ? 160 : 0)) * DeviceMemoryProfile.mib
        let estimatedPeak = weightsBytes &+ kvBytes &+ runtimeOverhead

        let ratio = ceiling > 0 ? Double(estimatedPeak) / Double(ceiling) : 2.0
        let peakGiB = formatGiB(estimatedPeak)
        let ceilingGiB = formatGiB(ceiling)

        let status: GGUFRAMStatus
        if ratio > 1.0 {
            status = .exceedsBudget(
                warning: "Modèle trop lourd pour la RAM disponible (~\(peakGiB) estimés > budget sûr \(ceilingGiB)). Utilise une quantification plus légère (Q4_K_M / 2B–4B) pour éviter un arrêt iPadOS."
            )
        } else if ratio > 0.80 {
            status = .tight(
                warning: "Mémoire serrée (~\(peakGiB) / \(ceilingGiB)) : contexte limité à \(ctx) jetons et KV Q8_0 activé."
            )
        } else {
            status = .comfortable
        }

        return GGUFRAMBudget(
            profile: profile,
            physicalMemoryBytes: physicalMemoryBytes,
            safeCeilingBytes: ceiling,
            modelBytes: modelBytes,
            mmprojBytes: mmprojBytes,
            estimatedPeakBytes: estimatedPeak,
            recommendedCtx: ctx,
            recommendedBatch: defaultBatch,
            recommendedGPULayers: gpuLayers,
            useMmap: useMmap,
            useQ8KVCache: useQ8KV,
            status: status
        )
    }

    static func formatGiB(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / Double(DeviceMemoryProfile.gib)
        if gib >= 1.0 {
            return String(format: "%.2f Go", gib)
        }
        let mib = Double(bytes) / Double(DeviceMemoryProfile.mib)
        return String(format: "%.0f Mo", mib)
    }
}

// MARK: - Vision Mode & Embedded Config

enum EmbeddedGGUFVisionMode: String, Codable, Equatable, Sendable {
    /// Multimodal screenshot encoding via llama.cpp mtmd (.mmproj paired).
    case visionMMProj
    /// Text-only GGUF fallback using on-device Vision OCR + UI coordinates.
    case ocrTextOnly

    var frenchBadge: String {
        switch self {
        case .visionMMProj: return "Vision mmproj"
        case .ocrTextOnly: return "OCR texte local"
        }
    }
}

struct EmbeddedGGUFConfig: Codable, Equatable, Sendable {
    var modelFileName: String?
    var mmprojFileName: String?
    var contextLength: Int?
    var gpuLayers: Int?
    var maxOutputTokens: Int = 384

    var isValid: Bool {
        guard let name = modelFileName?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !name.isEmpty
    }

    var visionMode: EmbeddedGGUFVisionMode {
        if let mm = mmprojFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !mm.isEmpty {
            return .visionMMProj
        }
        return .ocrTextOnly
    }

    var displayModelName: String {
        guard let name = modelFileName, !name.isEmpty else { return "Aucun modèle .gguf" }
        return name
    }

    var displayMMProjName: String? {
        guard let mm = mmprojFileName, !mm.isEmpty else { return nil }
        return mm
    }
}

struct ImportedGGUFFile: Equatable, Sendable {
    let fileName: String
    let url: URL
    let byteSize: UInt64
    let header: GGUFHeaderInfo
}

// MARK: - Sandbox Model Store

/// Manages validated .gguf and .mmproj files inside Application Support/GGUFModels/.
final class EmbeddedGGUFStore: @unchecked Sendable {
    static let shared = EmbeddedGGUFStore()

    private let lock = NSLock()
    let modelsDirectory: URL

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.modelsDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.modelsDirectory = appSupport.appendingPathComponent("GGUFModels", isDirectory: true)
        }
    }

    func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    func importModel(from sourceURL: URL) throws -> ImportedGGUFFile {
        try importGGUFFile(from: sourceURL, kindPrefix: nil)
    }

    func importMMProj(from sourceURL: URL) throws -> ImportedGGUFFile {
        try importGGUFFile(from: sourceURL, kindPrefix: "mmproj")
    }

    private func importGGUFFile(from sourceURL: URL, kindPrefix: String?) throws -> ImportedGGUFFile {
        lock.lock()
        defer { lock.unlock() }

        #if os(iOS)
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        #endif

        // 1. Validate GGUF magic + version before copying gigabytes.
        let validated = try GGUFHeaderInfo.validateFile(at: sourceURL)

        // 2. Prepare destination in sandbox.
        try ensureDirectory()
        let sanitized = sanitizeFileName(sourceURL.lastPathComponent, fallbackPrefix: kindPrefix ?? "model")
        let destination = modelsDirectory.appendingPathComponent(sanitized, isDirectory: false)

        let fm = FileManager.default
        if sourceURL.standardizedFileURL != destination.standardizedFileURL {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            do {
                try fm.copyItem(at: sourceURL, to: destination)
            } catch {
                try? fm.removeItem(at: destination)
                throw GGUFValidationError.copyFailed(error.localizedDescription)
            }
        }

        // 3. Re-verify destination header & size.
        let finalCheck = try GGUFHeaderInfo.validateFile(at: destination)
        return ImportedGGUFFile(
            fileName: sanitized,
            url: destination,
            byteSize: finalCheck.byteSize,
            header: validated.header
        )
    }

    func resolveModelURL(for config: EmbeddedGGUFConfig) -> URL? {
        guard let name = config.modelFileName, !name.isEmpty else { return nil }
        let url = modelsDirectory.appendingPathComponent(name, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func resolveMMProjURL(for config: EmbeddedGGUFConfig) -> URL? {
        guard let name = config.mmprojFileName, !name.isEmpty else { return nil }
        let url = modelsDirectory.appendingPathComponent(name, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func fileSize(at url: URL?) -> UInt64 {
        guard let url,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else { return 0 }
        return num.uint64Value
    }

    func removeFile(named fileName: String?) {
        guard let fileName, !fileName.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let url = modelsDirectory.appendingPathComponent(fileName, isDirectory: false)
        try? FileManager.default.removeItem(at: url)
    }

    func budget(for config: EmbeddedGGUFConfig, physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> GGUFRAMBudget? {
        guard let modelURL = resolveModelURL(for: config) else { return nil }
        let modelBytes = fileSize(at: modelURL)
        let mmprojBytes = fileSize(at: resolveMMProjURL(for: config))
        return GGUFRAMBudget.estimate(
            modelBytes: modelBytes,
            mmprojBytes: mmprojBytes,
            physicalMemoryBytes: physicalMemoryBytes,
            overrideCtx: config.contextLength,
            overrideGPULayers: config.gpuLayers
        )
    }

    private func sanitizeFileName(_ raw: String, fallbackPrefix: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "\(fallbackPrefix).gguf"
        }
        return cleaned
    }
}

// MARK: - Structured JSON Action Parser & Prompt Builder

/// Normalized tool call extracted from an embedded GGUF model's raw text output.
struct ParsedGGUFAction: Equatable, Sendable {
    let toolName: String
    let argumentsJSON: String
    let spokenText: String?

    static let allowedTools: Set<String> = [
        "tap", "press_and_hold", "scroll", "drag", "type_text",
        "open_app", "press", "wait", "reply", "confirm", "hang_up", "ignore"
    ]
}

enum EmbeddedGGUFActionParser {
    /// Parses a GGUF model's output into a structured Mobile Dive tool call.
    /// Accepts:
    ///   - {"tool":"tap","arguments":{"x":500,"y":300}}
    ///   - {"name":"scroll","arguments":{"direction":"down","amount":"page"}}
    ///   - {"action":"open_app","name":"Safari"}
    ///   - Fenced JSON blocks or <tool_call>...</tool_call> wrappers
    ///   - Plain text fallback -> converted safely to reply tool call.
    static func parse(_ rawOutput: String) -> ParsedGGUFAction? {
        let trimmed = stripThinkingBlocks(rawOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let jsonCandidate = extractFirstJSONObject(from: trimmed),
           let data = jsonCandidate.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let parsed = parseJSONObject(obj) {
            return parsed
        }

        // Fallback: treat plain text as a spoken reply so the user hears the model's answer.
        let cleanReply = String(trimmed.prefix(1024))
        let args = encodeJSON(["text": cleanReply])
        return ParsedGGUFAction(toolName: "reply", argumentsJSON: args, spokenText: cleanReply)
    }

    /// Builds a compact, high-precision system prompt for on-device 2B-4B GGUF models.
    static func systemPrompt(visionMode: EmbeddedGGUFVisionMode, languageInstruction: String, ownerNote: String?) -> String {
        let screenHint: String
        switch visionMode {
        case .visionMMProj:
            screenHint = "You see the screen image directly. Coordinates x and y are in thousandths (0 to 1000, top-left is 0,0)."
        case .ocrTextOnly:
            screenHint = "You receive on-device OCR text elements from the screen as [x,y] \"label\" where x and y are in thousandths (0 to 1000, top-left is 0,0)."
        }
        var prompt = """
        You control an iPad/iPhone for its owner offline. \(screenHint)
        Respond with ONLY ONE compact JSON object and nothing else:
        {"tool":"<tool_name>","arguments":{...}}
        Allowed tools:
        - tap: {"x":500,"y":300}
        - press_and_hold: {"x":500,"y":300,"seconds":0.8}
        - scroll: {"direction":"down|up|left|right","amount":"little|normal|page"}
        - drag: {"from_x":500,"from_y":700,"to_x":500,"to_y":200}
        - type_text: {"text":"hello","submit":false}
        - open_app: {"name":"Safari"}
        - press: {"button":"home|back|search|app_switcher|return|delete","times":1}
        - wait: {"seconds":1}
        - reply: {"text":"short spoken reply"}
        - confirm: {"question":"short confirmation question"}
        - hang_up: {"owner_said":"stop"}
        - ignore: {}
        Never invent coordinates outside 0..1000. If unsure, use reply or confirm.
        """
        if !languageInstruction.isEmpty {
            prompt += "\n" + languageInstruction
        }
        if let note = ownerNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            prompt += "\nOwner note: " + note
        }
        return prompt
    }

    private static func parseJSONObject(_ obj: [String: Any]) -> ParsedGGUFAction? {
        let rawName = (obj["tool"] as? String)
            ?? (obj["action"] as? String)
            ?? (obj["name"] as? String)
        guard let rawName else { return nil }
        let tool = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ParsedGGUFAction.allowedTools.contains(tool) else { return nil }

        let argsDict: [String: Any]
        if let nested = obj["arguments"] as? [String: Any] {
            argsDict = nested
        } else if let nestedStr = obj["arguments"] as? String,
                  let nestedData = nestedStr.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: nestedData) as? [String: Any] {
            argsDict = parsed
        } else if let params = obj["parameters"] as? [String: Any] {
            argsDict = params
        } else {
            // Flat format: {"tool":"tap","x":500,"y":300}
            var flat = obj
            flat.removeValue(forKey: "tool")
            flat.removeValue(forKey: "action")
            if tool != "open_app" {
                flat.removeValue(forKey: "name")
            }
            argsDict = flat
        }

        let spoken = (tool == "reply") ? (argsDict["text"] as? String) : nil
        return ParsedGGUFAction(
            toolName: tool,
            argumentsJSON: encodeJSON(argsDict),
            spokenText: spoken
        )
    }

    private static func stripThinkingBlocks(_ text: String) -> String {
        var result = text
        while let start = result.range(of: "<think>"), let end = result.range(of: "</think>", range: start.upperBound..<result.endIndex) {
            result.removeSubrange(start.lowerBound..<end.upperBound)
        }
        if let start = result.range(of: "<tool_call>"), let end = result.range(of: "</tool_call>", range: start.upperBound..<result.endIndex) {
            result = String(result[start.upperBound..<end.lowerBound])
        }
        return result
    }

    private static func extractFirstJSONObject(from text: String) -> String? {
        guard let firstBrace = text.firstIndex(of: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var idx = firstBrace
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(text[firstBrace...idx])
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func encodeJSON(_ dict: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
