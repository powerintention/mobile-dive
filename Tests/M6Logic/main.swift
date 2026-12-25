import Foundation

// MARK: - Minimal Test Harness (Swift 6, Linux + macOS)

nonisolated(unsafe) var passedCount = 0
nonisolated(unsafe) var failedCount = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition() {
        passedCount += 1
    } else {
        failedCount += 1
        print("FAIL [\(file):\(line)]: \(message)")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String, file: String = #fileID, line: Int = #line) {
    if a == b {
        passedCount += 1
    } else {
        failedCount += 1
        print("FAIL [\(file):\(line)]: \(message) — got \(a), expected \(b)")
    }
}

func makeGGUFBytes(magic: UInt32 = GGUFHeaderInfo.expectedMagic, version: UInt32 = 3, tensors: UInt64 = 128, kvs: UInt64 = 24, extraPadding: Int = 64) -> Data {
    var d = Data()
    func appendLE32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    func appendLE64(_ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    appendLE32(magic)
    appendLE32(version)
    appendLE64(tensors)
    appendLE64(kvs)
    if extraPadding > 0 {
        d.append(Data(repeating: 0x00, count: extraPadding))
    }
    return d
}

// MARK: - 1. GGUF Header Validation Tests

do {
    let v3 = try GGUFHeaderInfo.parse(headerBytes: makeGGUFBytes(version: 3, tensors: 312, kvs: 42))
    expectEqual(v3.magic, 0x4655_4747, "GGUF v3 magic")
    expectEqual(v3.version, 3, "GGUF v3 version")
    expectEqual(v3.tensorCount, 312, "GGUF v3 tensor count")
    expectEqual(v3.metadataKVCount, 42, "GGUF v3 kv count")

    let v2 = try GGUFHeaderInfo.parse(headerBytes: makeGGUFBytes(version: 2, tensors: 64, kvs: 10))
    expectEqual(v2.version, 2, "GGUF v2 supported")
    expectEqual(v2.tensorCount, 64, "GGUF v2 tensor count")

    // Exact ASCII bytes "GGUF"
    var ascii = Data([0x47, 0x47, 0x55, 0x46])
    ascii.append(Data([0x03, 0x00, 0x00, 0x00]))
    ascii.append(Data(repeating: 0, count: 16))
    let parsedAscii = try GGUFHeaderInfo.parse(headerBytes: ascii)
    expectEqual(parsedAscii.version, 3, "Raw ASCII GGUF bytes accepted")
} catch {
    expect(false, "Valid GGUF headers should not throw: \(error)")
}

// Reject truncated / empty / bad magic / unsupported version
for badSize in [0, 4, 16, 23] {
    do {
        _ = try GGUFHeaderInfo.parse(headerBytes: Data(repeating: 0x47, count: badSize))
        expect(false, "Size \(badSize) should fail with tooSmall")
    } catch GGUFValidationError.tooSmall(let actual) {
        expectEqual(actual, badSize, "tooSmall reports exact byte count \(badSize)")
    } catch {
        expect(false, "Unexpected error for size \(badSize): \(error)")
    }
}

do {
    _ = try GGUFHeaderInfo.parse(headerBytes: makeGGUFBytes(magic: 0x0403_4B50, version: 3)) // ZIP magic
    expect(false, "ZIP magic should fail")
} catch GGUFValidationError.invalidMagic(let found) {
    expectEqual(found, 0x0403_4B50, "invalidMagic reports found magic")
} catch {
    expect(false, "Unexpected error for bad magic: \(error)")
}

for badVersion: UInt32 in [0, 1, 4, 99] {
    do {
        _ = try GGUFHeaderInfo.parse(headerBytes: makeGGUFBytes(version: badVersion))
        expect(false, "Version \(badVersion) should fail")
    } catch GGUFValidationError.unsupportedVersion(let v) {
        expectEqual(v, badVersion, "unsupportedVersion reports \(badVersion)")
    } catch {
        expect(false, "Unexpected error for bad version \(badVersion): \(error)")
    }
}

// MARK: - 2. Sandbox Model Store & .mmproj Pairing Tests

let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("m6-gguf-test-\(UUID().uuidString)", isDirectory: true)
let srcDir = tmpRoot.appendingPathComponent("incoming", isDirectory: true)
let storeDir = tmpRoot.appendingPathComponent("GGUFModels", isDirectory: true)
try! FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpRoot) }

let store = EmbeddedGGUFStore(baseDirectory: storeDir)
let validModelSrc = srcDir.appendingPathComponent("Qwen3.5-4B-Q4_K_M.gguf")
let validMMProjSrc = srcDir.appendingPathComponent("mmproj-Qwen3.5-4B-f16.gguf")
let invalidFileSrc = srcDir.appendingPathComponent("not-a-model.gguf")

try! makeGGUFBytes(version: 3, tensors: 290, kvs: 30, extraPadding: 4096).write(to: validModelSrc)
try! makeGGUFBytes(version: 3, tensors: 84, kvs: 18, extraPadding: 1024).write(to: validMMProjSrc)
try! Data("hello world this is not a gguf file at all".utf8).write(to: invalidFileSrc)

// Missing file fails cleanly
do {
    _ = try store.importModel(from: srcDir.appendingPathComponent("missing.gguf"))
    expect(false, "Missing file import should fail")
} catch GGUFValidationError.fileNotFound {
    expect(true, "Missing file throws fileNotFound")
} catch {
    expect(false, "Unexpected error for missing file: \(error)")
}

// Invalid file rejected before copying into store
do {
    _ = try store.importModel(from: invalidFileSrc)
    expect(false, "Invalid magic import should fail")
} catch GGUFValidationError.invalidMagic {
    expect(!FileManager.default.fileExists(atPath: storeDir.appendingPathComponent("not-a-model.gguf").path),
           "Invalid file must not be copied into sandbox")
} catch {
    expect(false, "Unexpected error for invalid file: \(error)")
}

// Valid model + mmproj import & pairing
var cfg = EmbeddedGGUFConfig()
expect(!cfg.isValid, "Empty config is invalid")
expectEqual(cfg.visionMode, .ocrTextOnly, "Empty config defaults to OCR text-only mode")
expectEqual(cfg.visionMode.frenchBadge, "OCR texte local", "French OCR badge")

do {
    let importedModel = try store.importModel(from: validModelSrc)
    expectEqual(importedModel.fileName, "Qwen3.5-4B-Q4_K_M.gguf", "Model filename preserved")
    expectEqual(importedModel.header.version, 3, "Imported model header v3")
    expect(importedModel.byteSize == 24 + 4096, "Imported model byte size exact")

    cfg.modelFileName = importedModel.fileName
    expect(cfg.isValid, "Config valid after model import")
    expectEqual(cfg.visionMode, .ocrTextOnly, "Model-only config uses OCR text fallback")
    expect(store.resolveModelURL(for: cfg) != nil, "Model URL resolves in sandbox")
    expect(store.resolveMMProjURL(for: cfg) == nil, "MMProj URL nil before pairing")

    let importedMMProj = try store.importMMProj(from: validMMProjSrc)
    expectEqual(importedMMProj.fileName, "mmproj-Qwen3.5-4B-f16.gguf", "MMProj filename preserved")
    cfg.mmprojFileName = importedMMProj.fileName
    expectEqual(cfg.visionMode, .visionMMProj, "Paired .mmproj switches to visionMMProj mode")
    expectEqual(cfg.visionMode.frenchBadge, "Vision mmproj", "French vision badge")
    expect(store.resolveMMProjURL(for: cfg) != nil, "MMProj URL resolves in sandbox")

    // Codable round-trip
    let encoded = try JSONEncoder().encode(cfg)
    let decoded = try JSONDecoder().decode(EmbeddedGGUFConfig.self, from: encoded)
    expectEqual(decoded, cfg, "EmbeddedGGUFConfig Codable round-trip")

    // Remove mmproj restores OCR mode cleanly
    store.removeFile(named: cfg.mmprojFileName)
    cfg.mmprojFileName = nil
    expectEqual(cfg.visionMode, .ocrTextOnly, "Removing mmproj restores OCR fallback")
    expect(store.resolveMMProjURL(for: cfg) == nil, "Removed mmproj no longer exists")
} catch {
    expect(false, "Valid import/pairing should succeed: \(error)")
}

// MARK: - 3. RAM Budget Guard Tests (iPad mini A17 Pro 8 GB & iPhone 11 Pro 4 GB)

let GiB = DeviceMemoryProfile.gib

// iPad mini A17 Pro (~8 GB)
let ipad8GB = 8 * GiB
let qwen4BOnly = GGUFRAMBudget.estimate(modelBytes: UInt64(2.4 * Double(GiB)), mmprojBytes: 0, physicalMemoryBytes: ipad8GB)
expectEqual(qwen4BOnly.profile, .standard8GB, "8 GB classifies as standard8GB")
expectEqual(qwen4BOnly.recommendedCtx, 4096, "2.4 GB model on 8 GB gets n_ctx=4096")
expectEqual(qwen4BOnly.recommendedGPULayers, 99, "Metal full offload n_gpu_layers=99")
expect(qwen4BOnly.useMmap, "mmap enabled by default")
expect(qwen4BOnly.useQ8KVCache, "Q8_0 KV cache enabled by default")
expectEqual(qwen4BOnly.status, .comfortable, "2.4 GB model on 8 GB is comfortable")
expect(!qwen4BOnly.status.isBlocked, "2.4 GB model on 8 GB not blocked")

let qwen4BWithVision = GGUFRAMBudget.estimate(
    modelBytes: UInt64(2.6 * Double(GiB)),
    mmprojBytes: UInt64(0.6 * Double(GiB)),
    physicalMemoryBytes: ipad8GB
)
expectEqual(qwen4BWithVision.recommendedCtx, 3072, "3.2 GB combined on 8 GB auto-tunes n_ctx=3072")
expect(!qwen4BWithVision.status.isBlocked, "Qwen 4B + mmproj fits safely on 8 GB iPad mini A17 Pro")

let hugeModelOn8GB = GGUFRAMBudget.estimate(modelBytes: UInt64(4.7 * Double(GiB)), mmprojBytes: 0, physicalMemoryBytes: ipad8GB)
expect(hugeModelOn8GB.status.isBlocked, "4.7 GB model on 8 GB exceeds safe jetsam budget")
expect(hugeModelOn8GB.status.warningMessage?.contains("Modèle trop lourd") == true, "French RAM warning shown")

// iPhone 11 Pro (~4 GB)
let iphone4GB = 4 * GiB
let small1_7B = GGUFRAMBudget.estimate(modelBytes: UInt64(1.1 * Double(GiB)), mmprojBytes: 0, physicalMemoryBytes: iphone4GB)
expectEqual(small1_7B.profile, .compact4GB, "4 GB classifies as compact4GB")
expectEqual(small1_7B.recommendedCtx, 2048, "4 GB iPhone caps n_ctx at 2048")
expectEqual(small1_7B.recommendedBatch, 256, "4 GB iPhone caps n_batch at 256")
expect(!small1_7B.status.isBlocked, "1.1 GB model fits on 4 GB iPhone")

let model4BOn4GB = GGUFRAMBudget.estimate(modelBytes: UInt64(2.5 * Double(GiB)), mmprojBytes: 0, physicalMemoryBytes: iphone4GB)
expect(model4BOn4GB.status.isBlocked, "2.5 GB model blocked on 4 GB iPhone to prevent OOM")

// iPad Pro (16 GB)
let ipad16GB = 16 * GiB
let model5GBOn16GB = GGUFRAMBudget.estimate(modelBytes: 5 * GiB, mmprojBytes: 0, physicalMemoryBytes: ipad16GB)
expectEqual(model5GBOn16GB.profile, .highMemory, "16 GB classifies as highMemory")
expectEqual(model5GBOn16GB.recommendedCtx, 4096, "16 GB gets n_ctx=4096")
expectEqual(model5GBOn16GB.status, .comfortable, "5 GB model comfortable on 16 GB")

// MARK: - 4. Structured JSON Action Parser & System Prompt Tests

let sysVision = EmbeddedGGUFActionParser.systemPrompt(visionMode: .visionMMProj, languageInstruction: "Speak French.", ownerNote: "Sois bref")
expect(sysVision.contains("see the screen image directly"), "Vision system prompt mentions direct screen vision")
expect(sysVision.contains("Speak French."), "System prompt keeps language instruction")
expect(sysVision.contains("Sois bref"), "System prompt keeps owner note")

let sysOCR = EmbeddedGGUFActionParser.systemPrompt(visionMode: .ocrTextOnly, languageInstruction: "", ownerNote: nil)
expect(sysOCR.contains("on-device OCR text elements"), "OCR system prompt mentions local OCR elements")

if let a1 = EmbeddedGGUFActionParser.parse("{\"tool\":\"tap\",\"arguments\":{\"x\":512,\"y\":340}}") {
    expectEqual(a1.toolName, "tap", "Standard JSON tap parsed")
    expect(a1.argumentsJSON.contains("\"x\":512") && a1.argumentsJSON.contains("\"y\":340"), "Tap coords preserved")
} else { expect(false, "a1 should parse") }

if let a2 = EmbeddedGGUFActionParser.parse("{\"name\":\"scroll\",\"arguments\":{\"direction\":\"down\",\"amount\":\"page\"}}") {
    expectEqual(a2.toolName, "scroll", "OpenAI-style name/arguments parsed")
    expect(a2.argumentsJSON.contains("\"direction\":\"down\""), "Scroll direction preserved")
} else { expect(false, "a2 should parse") }

if let a3 = EmbeddedGGUFActionParser.parse("{\"action\":\"open_app\",\"name\":\"Safari\"}") {
    expectEqual(a3.toolName, "open_app", "Flat action/open_app parsed")
    expect(a3.argumentsJSON.contains("\"name\":\"Safari\""), "open_app name preserved")
} else { expect(false, "a3 should parse") }

if let a4 = EmbeddedGGUFActionParser.parse("<think>Je dois revenir à l'accueil</think>{\"tool\":\"press\",\"arguments\":{\"button\":\"home\",\"times\":1}}") {
    expectEqual(a4.toolName, "press", "Thinking block stripped cleanly")
    expect(a4.argumentsJSON.contains("\"button\":\"home\""), "Press button preserved")
} else { expect(false, "a4 should parse") }

if let a5 = EmbeddedGGUFActionParser.parse("<tool_call>{\"name\":\"type_text\",\"arguments\":{\"text\":\"bonjour\",\"submit\":true}}</tool_call>") {
    expectEqual(a5.toolName, "type_text", "Qwen tool_call wrapper parsed")
    expect(a5.argumentsJSON.contains("\"text\":\"bonjour\""), "type_text payload preserved")
} else { expect(false, "a5 should parse") }

if let a6 = EmbeddedGGUFActionParser.parse("Je ne vois pas le bouton Réglages sur cet écran.") {
    expectEqual(a6.toolName, "reply", "Plain text safely falls back to reply tool")
    expectEqual(a6.spokenText, "Je ne vois pas le bouton Réglages sur cet écran.", "Spoken text preserved")
} else { expect(false, "a6 should parse") }

if let a7 = EmbeddedGGUFActionParser.parse("{\"tool\":\"rm_rf_everything\",\"arguments\":{}}") {
    expectEqual(a7.toolName, "reply", "Disallowed tool name cannot execute and falls back safely to reply")
} else { expect(false, "a7 should fall back to reply") }

expect(EmbeddedGGUFActionParser.parse("   \n\t  ") == nil, "Empty output returns nil")

// MARK: - 5. Cancellation & Engine Safety Tests

let cancelToken = EmbeddedGGUFCancellationToken()
expect(!cancelToken.isCancelled, "Cancellation token starts false")
cancelToken.cancel()
expect(cancelToken.isCancelled, "Cancellation token flips true")

// Run async engine checks via semaphore-free Task in top-level Swift 6
let engine = EmbeddedGGUFEngine(store: store)
let missingTest = await engine.runSanityTest(config: EmbeddedGGUFConfig())
expect(!missingTest.ok, "Sanity test fails cleanly when no model is selected")
expect(missingTest.errorMessage?.contains("Aucun modèle") == true, "French missing-model error returned")

do {
    _ = try await engine.inferAction(
        messages: [["role": "user", "content": "descends"]],
        config: cfg,
        languageInstruction: "",
        ownerNote: nil,
        temperature: 0.0,
        cancellation: cancelToken
    )
    expect(false, "Cancelled inference should throw")
} catch EmbeddedGGUFError.cancelled {
    expect(true, "Pre-cancelled inference throws EmbeddedGGUFError.cancelled")
} catch {
    expect(false, "Unexpected error on cancelled inference: \(error)")
}

// Non-cancelled on Linux without llama.xcframework returns clean runtimeUnavailable
let linuxTest = await engine.runSanityTest(config: cfg)
expect(!linuxTest.ok, "Linux build without llama.xcframework reports runtimeUnavailable cleanly")
expect(linuxTest.errorMessage?.contains("llama.xcframework") == true, "Clear runtimeUnavailable message")

print("M6 logic tests finished: \(passedCount) passed, \(failedCount) failed")
if failedCount > 0 {
    exit(1)
}
