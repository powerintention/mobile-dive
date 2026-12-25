import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(llama)
import llama
#endif

// MARK: - Test & Inference Types

struct EmbeddedGGUFTestResult: Equatable, Sendable {
    let ok: Bool
    let tokensPerSecond: Double
    let visionMode: EmbeddedGGUFVisionMode
    let budget: GGUFRAMBudget?
    let sampleOutput: String
    let errorMessage: String?
}

struct EmbeddedGGUFInferenceOutput: Equatable, Sendable {
    let action: ParsedGGUFAction
    let rawText: String
    let tokensGenerated: Int
    let tokensPerSecond: Double
    let visionMode: EmbeddedGGUFVisionMode
}

enum EmbeddedGGUFError: Error, Sendable, LocalizedError {
    case modelNotSelected
    case modelFileMissing(String)
    case budgetExceeded(String)
    case runtimeUnavailable
    case loadFailed(String)
    case inferenceFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .modelNotSelected:
            return "Aucun modèle .gguf sélectionné dans Your AI."
        case .modelFileMissing(let name):
            return "Fichier modèle introuvable : \(name). Ré-importe-le depuis Fichiers."
        case .budgetExceeded(let warning):
            return warning
        case .runtimeUnavailable:
            return "Moteur llama.xcframework indisponible dans ce build."
        case .loadFailed(let msg):
            return "Échec du chargement GGUF : \(msg)"
        case .inferenceFailed(let msg):
            return "Échec d’inférence GGUF : \(msg)"
        case .cancelled:
            return "Inférence locale annulée."
        }
    }
}

/// Thread-safe cancellation flag shared between RouterCall and the background decode loop.
final class EmbeddedGGUFCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - On-Device Vision OCR Fallback (for text-only .gguf models)

enum EmbeddedScreenOCR {
    /// Extracts compact [x,y] "label" lines in 0...1000 thousandths from a JPEG screenshot.
    static func extractText(fromJPEG data: Data) -> String {
        #if canImport(Vision) && canImport(UIKit)
        guard let uiImage = UIImage(data: data), let cgImage = uiImage.cgImage else {
            return "(écran illisible)"
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["fr-FR", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return "(OCR indisponible)"
        }
        guard let observations = request.results, !observations.isEmpty else {
            return "(aucun texte détecté à l’écran)"
        }
        var lines = [String]()
        lines.reserveCapacity(min(observations.count, 48))
        for obs in observations.prefix(48) {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Vision uses bottom-left origin; convert to top-left thousandths (0...1000).
            let box = obs.boundingBox
            let cx = Int(min(999, max(0, (box.midX * 1000.0).rounded())))
            let cy = Int(min(999, max(0, ((1.0 - box.midY) * 1000.0).rounded())))
            lines.append("[\(cx),\(cy)] \"\(text.prefix(64))\"")
        }
        return lines.isEmpty ? "(aucun texte détecté à l’écran)" : lines.joined(separator: "\n")
        #else
        _ = data
        return "(OCR Vision disponible sur iOS/iPadOS)"
        #endif
    }
}

// MARK: - Embedded llama.cpp + mtmd Inference Engine

/// In-process on-device GGUF engine running on Metal with zero network calls and zero background server.
actor EmbeddedGGUFEngine {
    static let shared = EmbeddedGGUFEngine()

    private let store: EmbeddedGGUFStore
    private var loadedModelPath: String?
    private var loadedMMProjPath: String?
    private var loadedCtxSize: Int = 0
    private var activeVisionMode: EmbeddedGGUFVisionMode = .ocrTextOnly

    #if canImport(llama)
    private var backendInitialized = false
    private var modelPtr: OpaquePointer?
    private var contextPtr: OpaquePointer?
    private var mtmdPtr: OpaquePointer?
    #endif

    init(store: EmbeddedGGUFStore = .shared) {
        self.store = store
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.unload() }
        }
        #endif
    }

    /// Preloads the configured model into Metal memory if within RAM budget.
    func warm(config: EmbeddedGGUFConfig) async {
        _ = try? ensureLoaded(config: config)
    }

    /// Releases llama.cpp + mtmd memory cleanly (e.g. on memory warning or model switch).
    func unload() {
        #if canImport(llama)
        if let mtmd = mtmdPtr {
            mtmd_free(mtmd)
            mtmdPtr = nil
        }
        if let ctx = contextPtr {
            llama_free(ctx)
            contextPtr = nil
        }
        if let mdl = modelPtr {
            llama_model_free(mdl)
            modelPtr = nil
        }
        #endif
        loadedModelPath = nil
        loadedMMProjPath = nil
        loadedCtxSize = 0
        activeVisionMode = .ocrTextOnly
    }

    /// Runs a real short sanity generation for the "Tester le modèle" button in Your AI.
    func runSanityTest(config: EmbeddedGGUFConfig) async -> EmbeddedGGUFTestResult {
        let budget = store.budget(for: config)
        do {
            let loadedBudget = try ensureLoaded(config: config)
            let token = EmbeddedGGUFCancellationToken()
            let prompt = "Réponds uniquement par ce JSON exact : {\"tool\":\"reply\",\"arguments\":{\"text\":\"OK\"}}"
            let (raw, count, tps) = try generateRaw(
                systemPrompt: "Respond with compact JSON only.",
                userPrompt: prompt,
                imageJPEG: nil,
                maxTokens: 28,
                temperature: 0.0,
                batchSize: loadedBudget.recommendedBatch,
                cancellation: token
            )
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return EmbeddedGGUFTestResult(
                ok: count > 0,
                tokensPerSecond: tps,
                visionMode: activeVisionMode,
                budget: loadedBudget,
                sampleOutput: String(trimmed.prefix(120)),
                errorMessage: count > 0 ? nil : "Aucun jeton généré."
            )
        } catch {
            return EmbeddedGGUFTestResult(
                ok: false,
                tokensPerSecond: 0,
                visionMode: config.visionMode,
                budget: budget,
                sampleOutput: "",
                errorMessage: error.localizedDescription
            )
        }
    }

    /// Runs one on-device screen-control turn from RouterCall messages.
    func inferAction(
        messages: [[String: Any]],
        config: EmbeddedGGUFConfig,
        languageInstruction: String,
        ownerNote: String?,
        temperature: Double,
        cancellation: EmbeddedGGUFCancellationToken
    ) async throws -> EmbeddedGGUFInferenceOutput {
        if cancellation.isCancelled { throw EmbeddedGGUFError.cancelled }
        let budget = try ensureLoaded(config: config)
        if cancellation.isCancelled { throw EmbeddedGGUFError.cancelled }

        let extracted = extractLatestTurn(from: messages)
        let mode = activeVisionMode

        var userText = extracted.userText
        var jpegForMTMD: Data? = nil

        if let jpeg = extracted.imageJPEG {
            if mode == .visionMMProj {
                jpegForMTMD = jpeg
            } else {
                let ocr = EmbeddedScreenOCR.extractText(fromJPEG: jpeg)
                userText += "\n\nÉléments visibles à l’écran (OCR local [x,y] en millièmes) :\n" + ocr
            }
        }

        let sysPrompt = EmbeddedGGUFActionParser.systemPrompt(
            visionMode: mode,
            languageInstruction: languageInstruction,
            ownerNote: ownerNote
        )

        let (raw, count, tps) = try generateRaw(
            systemPrompt: sysPrompt,
            userPrompt: userText,
            imageJPEG: jpegForMTMD,
            maxTokens: max(64, min(1024, config.maxOutputTokens)),
            temperature: Float(temperature),
            batchSize: budget.recommendedBatch,
            cancellation: cancellation
        )

        guard let action = EmbeddedGGUFActionParser.parse(raw) else {
            throw EmbeddedGGUFError.inferenceFailed("Sortie vide du modèle local.")
        }
        return EmbeddedGGUFInferenceOutput(
            action: action,
            rawText: raw,
            tokensGenerated: count,
            tokensPerSecond: tps,
            visionMode: mode
        )
    }

    // MARK: - Loading & Real llama.cpp C-API Bridge

    private func ensureLoaded(config: EmbeddedGGUFConfig) throws -> GGUFRAMBudget {
        guard config.isValid, let modelName = config.modelFileName else {
            throw EmbeddedGGUFError.modelNotSelected
        }
        guard let modelURL = store.resolveModelURL(for: config) else {
            throw EmbeddedGGUFError.modelFileMissing(modelName)
        }
        let mmprojURL = store.resolveMMProjURL(for: config)

        let modelBytes = store.fileSize(at: modelURL)
        let mmprojBytes = store.fileSize(at: mmprojURL)
        let budget = GGUFRAMBudget.estimate(
            modelBytes: modelBytes,
            mmprojBytes: mmprojBytes,
            overrideCtx: config.contextLength,
            overrideGPULayers: config.gpuLayers
        )
        if case .exceedsBudget(let warning) = budget.status {
            throw EmbeddedGGUFError.budgetExceeded(warning)
        }

        #if canImport(llama)
        let targetModelPath = modelURL.path
        let targetMMProjPath = mmprojURL?.path
        if loadedModelPath == targetModelPath,
           loadedMMProjPath == targetMMProjPath,
           loadedCtxSize == budget.recommendedCtx,
           modelPtr != nil,
           contextPtr != nil {
            return budget
        }

        unload()

        if !backendInitialized {
            llama_backend_init()
            backendInitialized = true
        }

        var mparams = llama_model_default_params()
        mparams.n_gpu_layers = Int32(budget.recommendedGPULayers)
        mparams.load_mode = budget.useMmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE

        guard let loadedModel = llama_model_load_from_file(targetModelPath, mparams) else {
            throw EmbeddedGGUFError.loadFailed("llama_model_load_from_file a refusé \(modelName).")
        }

        var cparams = llama_context_default_params()
        cparams.n_ctx = UInt32(budget.recommendedCtx)
        cparams.n_batch = UInt32(budget.recommendedBatch)
        let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
        cparams.n_threads = threads
        cparams.n_threads_batch = threads
        if budget.useQ8KVCache {
            cparams.type_k = GGML_TYPE_Q8_0
            cparams.type_v = GGML_TYPE_Q8_0
        }

        guard let loadedCtx = llama_init_from_model(loadedModel, cparams) else {
            llama_model_free(loadedModel)
            throw EmbeddedGGUFError.loadFailed("llama_init_from_model a échoué (n_ctx=\(budget.recommendedCtx)).")
        }

        var loadedMTMD: OpaquePointer? = nil
        var mode: EmbeddedGGUFVisionMode = .ocrTextOnly
        if let mmPath = targetMMProjPath {
            var mtmdParams = mtmd_context_params_default()
            mtmdParams.use_gpu = true
            mtmdParams.n_threads = threads
            mtmdParams.warmup = false
            if let mtmd = mtmd_init_from_file(mmPath, loadedModel, mtmdParams) {
                if mtmd_support_vision(mtmd) {
                    loadedMTMD = mtmd
                    mode = .visionMMProj
                } else {
                    mtmd_free(mtmd)
                }
            }
        }

        self.modelPtr = loadedModel
        self.contextPtr = loadedCtx
        self.mtmdPtr = loadedMTMD
        self.loadedModelPath = targetModelPath
        self.loadedMMProjPath = targetMMProjPath
        self.loadedCtxSize = budget.recommendedCtx
        self.activeVisionMode = mode
        return budget
        #else
        throw EmbeddedGGUFError.runtimeUnavailable
        #endif
    }

    private func generateRaw(
        systemPrompt: String,
        userPrompt: String,
        imageJPEG: Data?,
        maxTokens: Int,
        temperature: Float,
        batchSize: Int,
        cancellation: EmbeddedGGUFCancellationToken
    ) throws -> (text: String, tokens: Int, tokensPerSecond: Double) {
        #if canImport(llama)
        guard let model = modelPtr, let ctx = contextPtr else {
            throw EmbeddedGGUFError.loadFailed("Modèle non chargé.")
        }
        guard let vocab = llama_model_get_vocab(model) else {
            throw EmbeddedGGUFError.inferenceFailed("Vocabulaire modèle introuvable.")
        }

        if let mem = llama_get_memory(ctx) {
            llama_memory_clear(mem, true)
        }

        let marker = (mtmdPtr != nil && imageJPEG != nil) ? String(cString: mtmd_default_marker()) : nil
        let userContent = marker.map { "\($0)\n\(userPrompt)" } ?? userPrompt
        let formattedPrompt = formatChatPrompt(model: model, systemPrompt: systemPrompt, userPrompt: userContent)

        var nPast: llama_pos = 0
        let nBatch = Int32(max(64, batchSize))

        // 1. Evaluate prompt (multimodal via mtmd or text-only via llama_batch_ext).
        if let mtmd = mtmdPtr, let jpeg = imageJPEG {
            let wrapper: mtmd_helper_bitmap_wrapper = jpeg.withUnsafeBytes { rawBuf in
                let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                return mtmd_helper_bitmap_init_from_buf(mtmd, ptr, jpeg.count, false, mtmd_helper_init_opt_default())
            }
            guard let bitmap = wrapper.bitmap else {
                throw EmbeddedGGUFError.inferenceFailed("Décodage image JPEG impossible pour mtmd.")
            }
            defer { mtmd_bitmap_free(bitmap) }

            guard let chunks = mtmd_input_chunks_init() else {
                throw EmbeddedGGUFError.inferenceFailed("Allocation mtmd_input_chunks impossible.")
            }
            defer { mtmd_input_chunks_free(chunks) }

            let tokenizeStatus: Int32 = formattedPrompt.withCString { cPrompt in
                var inputText = mtmd_input_text(
                    text: cPrompt,
                    text_len: strlen(cPrompt),
                    add_special: true,
                    parse_special: true
                )
                var bitmapPtr: UnsafePointer<mtmd_bitmap>? = UnsafePointer(bitmap)
                return mtmd_tokenize(mtmd, chunks, &inputText, &bitmapPtr, 1)
            }
            guard tokenizeStatus == 0 else {
                throw EmbeddedGGUFError.inferenceFailed("mtmd_tokenize a échoué (code \(tokenizeStatus)).")
            }

            let evalStatus = mtmd_helper_eval_chunks(mtmd, ctx, chunks, 0, 0, nBatch, true, &nPast)
            guard evalStatus == 0 else {
                throw EmbeddedGGUFError.inferenceFailed("mtmd_helper_eval_chunks a échoué (code \(evalStatus)).")
            }
        } else {
            let promptTokens = tokenizeText(vocab: vocab, text: formattedPrompt, addSpecial: true)
            guard !promptTokens.isEmpty else {
                throw EmbeddedGGUFError.inferenceFailed("Tokenisation du prompt vide.")
            }
            guard let batch = llama_batch_ext_init(ctx) else {
                throw EmbeddedGGUFError.inferenceFailed("Allocation llama_batch_ext impossible.")
            }
            defer { llama_batch_ext_free(batch) }

            var offset = 0
            while offset < promptTokens.count {
                if cancellation.isCancelled { throw EmbeddedGGUFError.cancelled }
                let end = min(promptTokens.count, offset + Int(nBatch))
                llama_batch_ext_clear(batch)
                for i in offset..<end {
                    let idx = llama_batch_ext_add_token(batch, 0, promptTokens[i])
                    guard idx >= 0 else {
                        throw EmbeddedGGUFError.inferenceFailed("Batch plein lors du prompt.")
                    }
                    var pos = llama_pos(i)
                    llama_batch_ext_set_pos(batch, idx, &pos)
                    llama_batch_ext_set_output_logits(batch, idx, i == promptTokens.count - 1)
                }
                let rc = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch)
                guard rc == 0 else {
                    throw EmbeddedGGUFError.inferenceFailed("llama_process prompt a échoué (code \(rc)).")
                }
                offset = end
            }
            nPast = llama_pos(promptTokens.count)
        }

        // 2. Build sampler chain.
        let sparams = llama_sampler_chain_default_params()
        guard let sampler = llama_sampler_chain_init(sparams) else {
            throw EmbeddedGGUFError.inferenceFailed("Initialisation sampler impossible.")
        }
        defer { llama_sampler_free(sampler) }

        if temperature <= 0.01 {
            llama_sampler_chain_add(sampler, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(sampler, llama_sampler_init_temp(temperature))
            llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 1...UInt32.max)))
        }

        guard let stepBatch = llama_batch_ext_init(ctx) else {
            throw EmbeddedGGUFError.inferenceFailed("Allocation batch de décodage impossible.")
        }
        defer { llama_batch_ext_free(stepBatch) }

        // 3. Token-by-token generation loop with cancellation check on every token.
        let start = ContinuousClock.now
        var output = ""
        var generated = 0
        var braceDepth = 0
        var sawOpeningBrace = false

        for _ in 0..<maxTokens {
            if cancellation.isCancelled { throw EmbeddedGGUFError.cancelled }
            let nextToken = llama_sampler_sample(sampler, ctx, -1)
            if llama_vocab_is_eog(vocab, nextToken) { break }

            let piece = tokenToString(vocab: vocab, token: nextToken)
            output += piece
            generated += 1

            // Early stop once a complete top-level JSON object has been emitted.
            for ch in piece {
                if ch == "{" { sawOpeningBrace = true; braceDepth += 1 }
                else if ch == "}" && sawOpeningBrace { braceDepth -= 1 }
            }
            if sawOpeningBrace && braceDepth <= 0 { break }

            llama_batch_ext_clear(stepBatch)
            let idx = llama_batch_ext_add_token(stepBatch, 0, nextToken)
            guard idx >= 0 else { break }
            var pos = nPast
            llama_batch_ext_set_pos(stepBatch, idx, &pos)
            llama_batch_ext_set_output_logits(stepBatch, idx, true)
            let rc = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, stepBatch)
            if rc != 0 { break }
            nPast += 1
        }

        let elapsed = max(0.001, (ContinuousClock.now - start) / .seconds(1))
        return (output, generated, Double(generated) / elapsed)
        #else
        _ = (systemPrompt, userPrompt, imageJPEG, maxTokens, temperature, batchSize, cancellation)
        throw EmbeddedGGUFError.runtimeUnavailable
        #endif
    }

    #if canImport(llama)
    private func formatChatPrompt(model: OpaquePointer, systemPrompt: String, userPrompt: String) -> String {
        let tmplPtr = llama_model_chat_template(model, nil)
        return systemPrompt.withCString { cSys in
            userPrompt.withCString { cUser in
                "system".withCString { cSysRole in
                    "user".withCString { cUserRole in
                        var msgs = [
                            llama_chat_message(role: cSysRole, content: cSys),
                            llama_chat_message(role: cUserRole, content: cUser)
                        ]
                        var cap = max(2048, (systemPrompt.utf8.count + userPrompt.utf8.count) * 2 + 256)
                        var buf = [CChar](repeating: 0, count: cap)
                        var written = llama_chat_apply_template(tmplPtr, &msgs, msgs.count, true, &buf, Int32(cap))
                        if written > Int32(cap) {
                            cap = Int(written) + 32
                            buf = [CChar](repeating: 0, count: cap)
                            written = llama_chat_apply_template(tmplPtr, &msgs, msgs.count, true, &buf, Int32(cap))
                        }
                        if written > 0 {
                            return String(cString: buf)
                        }
                        // Safe ChatML fallback if model has no embedded template metadata.
                        return "<|im_start|>system\n\(systemPrompt)<|im_end|>\n<|im_start|>user\n\(userPrompt)<|im_end|>\n<|im_start|>assistant\n"
                    }
                }
            }
        }
    }

    private func tokenizeText(vocab: OpaquePointer, text: String, addSpecial: Bool) -> [llama_token] {
        let utf8Count = Int32(text.utf8.count)
        let maxTokens = max(64, Int(utf8Count) + 32)
        var tokens = [llama_token](repeating: 0, count: maxTokens)
        let n = text.withCString { cStr in
            llama_tokenize(vocab, cStr, utf8Count, &tokens, Int32(maxTokens), addSpecial, true)
        }
        if n < 0 {
            let needed = Int(-n) + 8
            var bigger = [llama_token](repeating: 0, count: needed)
            let n2 = text.withCString { cStr in
                llama_tokenize(vocab, cStr, utf8Count, &bigger, Int32(needed), addSpecial, true)
            }
            return n2 > 0 ? Array(bigger.prefix(Int(n2))) : []
        }
        return Array(tokens.prefix(Int(n)))
    }

    private func tokenToString(vocab: OpaquePointer, token: llama_token) -> String {
        var buf = [CChar](repeating: 0, count: 128)
        let n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
        if n < 0 {
            let needed = Int(-n) + 4
            var big = [CChar](repeating: 0, count: needed)
            let n2 = llama_token_to_piece(vocab, token, &big, Int32(needed), 0, false)
            guard n2 > 0 else { return "" }
            return String(decoding: big.prefix(Int(n2)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        guard n > 0 else { return "" }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #endif

    // MARK: - Message Extraction

    private func extractLatestTurn(from messages: [[String: Any]]) -> (userText: String, imageJPEG: Data?) {
        var textParts = [String]()
        var latestImage: Data? = nil

        // Keep recent conversational context compact for small on-device context windows.
        for msg in messages.suffix(6) {
            let role = msg["role"] as? String ?? "user"
            if let str = msg["content"] as? String {
                let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { textParts.append("[\(role)] \(clean)") }
            } else if let parts = msg["content"] as? [[String: Any]] {
                for part in parts {
                    let kind = part["type"] as? String ?? ""
                    if kind == "text", let t = part["text"] as? String {
                        let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty { textParts.append("[\(role)] \(clean)") }
                    } else if kind == "image_url",
                              let imgObj = part["image_url"] as? [String: Any],
                              let urlStr = imgObj["url"] as? String,
                              let comma = urlStr.firstIndex(of: ",") {
                        let b64 = String(urlStr[urlStr.index(after: comma)...])
                        if let decoded = Data(base64Encoded: b64) {
                            latestImage = decoded
                        }
                    }
                }
            }
        }
        let combined = textParts.isEmpty ? "Analyse l’écran et choisis la prochaine action." : textParts.joined(separator: "\n")
        return (combined, latestImage)
    }
}
