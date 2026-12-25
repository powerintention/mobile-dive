import Foundation

// M4 logic test runner (Linux Swift 6 + portable iOS sources).
nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0
func check(_ condition: Bool, _ label: String, file: StaticString = #file, line: UInt = #line) {
    if condition { passed += 1 } else { failed += 1; print("FAIL [\(label)] at line \(line)") }
}

func isOK(_ r: Result<Void, ChainAbort>) -> Bool { if case .success = r { return true }; return false }

func outline(_ fill: (Int, Int) -> Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 48 * 96)
    for y in 0..<96 { for x in 0..<48 { out[y * 48 + x] = UInt8(max(0, min(255, fill(x, y)))) } }
    return out
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("m4-" + UUID().uuidString, isDirectory: true)
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

// MARK: 1. dHash, Hamming distance, unchanged-frame delta
let gradient = outline { x, _ in x * 5 }
let gradient2 = outline { x, _ in x * 5 }
let inverse = outline { x, _ in 255 - x * 5 }
let fpG = FrameDelta.fingerprint(outline: gradient)
let fpG2 = FrameDelta.fingerprint(outline: gradient2)
let fpI = FrameDelta.fingerprint(outline: inverse)
check(fpG.hash.count == 16, "dHash is 16 hex chars")
check(fpG == fpG2, "same outline -> same fingerprint")
check(FrameDelta.hammingDistance(fpG.hash, fpG2.hash) == 0, "Hamming identical = 0")
let d = FrameDelta.hammingDistance(fpG.hash, fpI.hash) ?? -1
check(d > 32, "Hamming inverted gradient is large (\(d))")
check(FrameDelta.hammingDistance("zz", fpG.hash) == nil, "malformed hash -> nil")
check(FrameDelta.hammingDistance("0000000000000000", "0000000000000001") == 1, "one bit distance")
check(FrameDelta.hammingDistance("0000000000000000", "ffffffffffffffff") == 64, "64 bit distance")
let same = FrameDelta.compare(fpG, fpG2)
check(!same.changed && same.score == 0, "unchanged frame detected")
check(same.modelHint == "[Delta: no visual change after previous action]", "unchanged hint for the model")
let diff = FrameDelta.compare(fpG, fpI)
check(diff.changed && diff.score > 0 && diff.modelHint == nil, "changed frame detected")
var blink = gradient
blink[10] = 250; blink[11] = 250
check(!FrameDelta.compare(fpG, FrameDelta.fingerprint(outline: blink)).changed, "2 noisy cells stay under the 3-cell floor")
var three = blink
three[12] = 250
check(FrameDelta.compare(fpG, FrameDelta.fingerprint(outline: three)).changed, "3 changed cells count as a change")
var noise = gradient
for i in 0..<noise.count { noise[i] = UInt8(min(255, Int(noise[i]) + 8)) }
check(!FrameDelta.compare(fpG, FrameDelta.fingerprint(outline: noise)).changed, "compression noise under floor ignored")
check(FrameDelta.fingerprint(outline: [1, 2, 3]).isEmpty, "bad outline -> empty fingerprint")
check(!FrameDeltaCore.surfaceChanged(fpG.hash, fpG2.hash), "same screen is same surface")
check(FrameDeltaCore.surfaceChanged(fpG.hash, fpI.hash), "very different screen is a surface change")
check(FrameDelta.hash(Data("abc".utf8)) == FrameDelta.hash(Data("abc".utf8)), "FNV stable")
print("dHash/delta: Hamming(gradient, inverse) = \(d)")

// MARK: 2. Replay policy: 2 successes / 0.8 ratio, 24h TTL
check(!ReplayPolicy.verified(successes: 1, failures: 0), "1 success not enough")
check(ReplayPolicy.verified(successes: 2, failures: 0), "2 successes verified")
check(ReplayPolicy.verified(successes: 4, failures: 1), "4/5 = 0.8 verified")
check(!ReplayPolicy.verified(successes: 3, failures: 1), "3/4 = 0.75 refused")
check(!ReplayPolicy.verified(successes: 0, failures: 0), "nothing verified")
let now = Date()
check(ReplayPolicy.fresh(now.addingTimeInterval(-3600), now: now), "1 h old fresh")
check(ReplayPolicy.fresh(now.addingTimeInterval(-86_300), now: now), "just under 24 h fresh")
check(!ReplayPolicy.fresh(now.addingTimeInterval(-86_500), now: now), "older than 24 h stale")
check(ReplayPolicy.fresh(now.addingTimeInterval(-90_000), now: now, ttl: 100_000), "configurable TTL")
check(!ReplayPolicy.fresh(now.addingTimeInterval(3600), now: now), "future timestamp refused")

// MARK: 3. JSONL persistence, .bak reversible clear, storage error suspension
let journal = tmp.appendingPathComponent("trajectories.jsonl")
let store = TrajectoryStore(fileURL: journal)
check(store.storageOK, "fresh store healthy")
let tapAction = TrajectoryAction(name: "open_app", arguments: "{\"name\":\"Plans\"}", pixels: false, width: 1000, height: 1000, screenIndependent: true)
let changed = DeltaResult(changed: true, score: 0.4, beforeHash: "a", afterHash: "b")
store.record(utterance: "Ouvre Plans", language: "fr-FR", screenHashBefore: "", action: tapAction, delta: changed)
check(store.match(utterance: "ouvre plans", screenHash: nil) == nil, "1 success not replayable")
store.record(utterance: "ouvre plans", language: "fr-FR", screenHashBefore: "", action: tapAction, delta: changed)
check(store.match(utterance: "Ouvre Plans !", screenHash: nil) != nil, "2 successes replayable")
check(store.stats().totalCount == 1, "same utterance merged into one entry")
let reloaded = TrajectoryStore(fileURL: journal)
check(reloaded.match(utterance: "ouvre plans", screenHash: nil) != nil, "JSONL persists across reload")
let rawJournal = (try? String(contentsOf: journal, encoding: .utf8)) ?? ""
check(rawJournal.split(separator: "\n").count == 1, "one JSON object per line")
check(store.clearWithBackup(), "clear writes .bak")
check(store.stats().totalCount == 0 && store.stats().hasBackup, "cleared, backup present")
check(FileManager.default.fileExists(atPath: store.backupURL.path), ".bak file exists")
check(store.restoreBackup(), "restore from .bak")
check(store.match(utterance: "ouvre plans", screenHash: nil) != nil, "restored trajectory replayable again")
check(TrajectoryStore(fileURL: journal).stats().totalCount == 1, "restore persisted")

// Storage error: parent path is a regular file, so writes fail.
let blocker = tmp.appendingPathComponent("blocker")
try! Data("x".utf8).write(to: blocker)
let broken = TrajectoryStore(fileURL: blocker.appendingPathComponent("sub/trajectories.jsonl"))
broken.record(utterance: "ouvre plans", language: "fr", screenHashBefore: "", action: tapAction, delta: changed)
check(!broken.storageOK, "write failure marks storage error")
check(broken.match(utterance: "ouvre plans", screenHash: nil) == nil, "storage error suspends replay")
_ = broken.saveMacro(name: "nuit", language: "fr", steps: [ChainGesture(kind: .home)], screenHashBefore: "")
check(broken.lookupMacro(name: "nuit", screenHash: nil) == .storageError, "storage error suspends macro replay")

// Unreadable journal (a directory at the file path) is a read error.
let dirAsFile = tmp.appendingPathComponent("isdir.jsonl", isDirectory: true)
try! FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)
check(!TrajectoryStore(fileURL: dirAsFile).storageOK, "unreadable journal marks storage error")

// MARK: 4. ReplayChain bounds, intermediate verification, aborts
let tap1 = ChainGesture(kind: .tap, x: 0.5, y: 0.25)
let tap2 = ChainGesture(kind: .tap, x: 0.2, y: 0.8)
check(ReplayChain([]) == nil, "0 steps refused")
check(ReplayChain(Array(repeating: tap1, count: 6)) == nil, "6 steps refused")
check(ReplayChain([ChainGesture(kind: .tap, x: 1.2, y: 0.2)]) == nil, "invalid fraction refused")
for n in 1...5 { check(ReplayChain(Array(repeating: tap1, count: n)) != nil, "\(n) steps accepted") }

let screenA = fpG.hash
func obs(surface: String = "1", hash: String = screenA, w: Double = 1000, h: Double = 2000, tick: Double = 10,
         permitted: Bool = true, ambiguous: Bool = false, storage: Bool = true, interrupted: Bool = false) -> ChainObservation {
    ChainObservation(surface: surface, screenHash: hash, size: SurfaceSize(width: w, height: h), tick: tick,
                     permitted: permitted, ambiguous: ambiguous, storageOK: storage, interrupted: interrupted)
}

// Happy path: 2 steps, coordinates recalculated on the current surface at the last instant.
var chain = ReplayChain([tap1, tap2], savedAt: now)!
switch chain.next(obs(w: 800, h: 1200), now: now) {
case .success(let p):
    check(p.point?.x == 400 && p.point?.y == 300, "last-instant recalculation 0.5*800, 0.25*1200")
case .failure(let e): check(false, "first proposal \(e)")
}
check(chain.next(obs(), now: now) == .failure(.duplicateDispatch), "no second dispatch while one is outstanding")
// duplicate dispatch stops the chain
check(chain.stopped, "duplicate dispatch stops the chain")

chain = ReplayChain([tap1, tap2], savedAt: now)!
_ = chain.next(obs(), now: now)
check(isOK(chain.check(obs(tick: 11), visualChanged: true)), "step 1 verified by visual delta")
check(chain.finishedSteps == 1 && !chain.completed, "advanced one step")
switch chain.next(obs(w: 500, h: 1000, tick: 11), now: now) {
case .success(let p): check(p.point?.x == 100 && p.point?.y == 800 && p.index == 1, "step 2 recalculated on resized surface with same aspect")
case .failure(let e): check(false, "second proposal \(e)")
}
check(isOK(chain.check(obs(w: 500, h: 1000, tick: 12), visualChanged: true)), "step 2 verified")
check(chain.completed && chain.finishedSteps == 2, "chain completed")

// 5-step chain completes
var five = ReplayChain(Array(repeating: tap1, count: 5), savedAt: now)!
for i in 0..<5 {
    if case .failure(let e) = five.next(obs(tick: Double(10 + i)), now: now) { check(false, "five next \(e)") }
    if case .failure(let e) = five.check(obs(tick: Double(10 + i) + 0.5), visualChanged: true) { check(false, "five check \(e)") }
}
check(five.completed && five.finishedSteps == 5, "5-step chain completes")

func abortCase(_ label: String, _ body: (inout ReplayChain) -> ChainAbort?) {
    var c = ReplayChain([tap1, tap2], savedAt: now)!
    let why = body(&c)
    check(c.stopped && !c.completed && why != nil, "abort: \(label) -> \(why?.rawValue ?? "none")")
}

abortCase("ambiguity before step") { c in
    if case .failure(let e) = c.next(obs(ambiguous: true), now: now) { return e }; return nil
}
abortCase("permission withdrawn before step") { c in
    if case .failure(let e) = c.next(obs(permitted: false), now: now) { return e }; return nil
}
abortCase("storage error before step") { c in
    if case .failure(let e) = c.next(obs(storage: false), now: now) { return e }; return nil
}
abortCase("interruption before step") { c in
    if case .failure(let e) = c.next(obs(interrupted: true), now: now) { return e }; return nil
}
abortCase("no visual change after step") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(tick: 11), visualChanged: false) { return e }; return nil
}
abortCase("touch/voice interruption after send") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(tick: 11), visualChanged: true, interrupted: true) { return e }; return nil
}
abortCase("permission withdrawn after send") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(tick: 11, permitted: false), visualChanged: true) { return e }; return nil
}
abortCase("storage error after send") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(tick: 11, storage: false), visualChanged: true) { return e }; return nil
}
abortCase("surface change during step (view)") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(surface: "2", tick: 11), visualChanged: true) { return e }; return nil
}
abortCase("surface change during step (screen)") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(hash: fpI.hash, tick: 11), visualChanged: true) { return e }; return nil
}
abortCase("rotation / aspect change") { c in
    _ = c.next(obs(), now: now)
    if case .failure(let e) = c.check(obs(w: 2000, h: 1000, tick: 11), visualChanged: true) { return e }; return nil
}
abortCase("surface changed between steps") { c in
    _ = c.next(obs(), now: now)
    _ = c.check(obs(tick: 11), visualChanged: true)
    if case .failure(let e) = c.next(obs(surface: "7", tick: 11), now: now) { return e }; return nil
}
abortCase("expired (older than 24 h)") { c in
    if case .failure(let e) = c.next(obs(), now: now.addingTimeInterval(90_000)) { return e }; return nil
}
abortCase("stop() on interruption") { c in
    c.stop(.interrupted); return c.abortReason
}
abortCase("clock going backwards") { c in
    _ = c.next(obs(tick: 10), now: now)
    if case .failure(let e) = c.check(obs(tick: 9), visualChanged: true) { return e }; return nil
}

// A navigation step may change the surface.
var nav = ReplayChain([ChainGesture(kind: .open, text: "Plans"), tap1], savedAt: now)!
_ = nav.next(obs(), now: now)
check(isOK(nav.check(obs(surface: "2", hash: fpI.hash, tick: 11), visualChanged: true)), "open_app may change surface")
check(nav.next(obs(surface: "2", hash: fpI.hash, tick: 11), now: now) != .failure(.surfaceChanged), "continues on the new surface")

// Configurable TTL
var shortTTL = ReplayChain([tap1], savedAt: now, ttl: 60)!
check(shortTTL.next(obs(), now: now.addingTimeInterval(120)) == .failure(.expired), "custom TTL 60 s expires")

// Drag recalculation
var drag = ReplayChain([ChainGesture(kind: .drag, x: 0.5, y: 0.7, toX: 0.5, toY: 0.3)], savedAt: now)!
if case .success(let p) = drag.next(obs(w: 600, h: 1000), now: now) {
    check(p.point?.y == 700 && p.endPoint?.y == 300, "drag endpoints recalculated")
} else { check(false, "drag proposal") }

// MARK: 5. Named macros
let macroJournal = tmp.appendingPathComponent("macros.jsonl")
let ms = TrajectoryStore(fileURL: macroJournal)
let steps = [ChainGesture(kind: .tap, x: 0.5, y: 0.5), ChainGesture(kind: .home)]
check(ms.lookupMacro(name: "mode nuit", screenHash: "abc") == .none, "unknown macro")
ms.rememberDemonstration(steps, screenHashBefore: "abc", language: "fr-FR", at: now)
let taught = ms.beginTeaching("Mode Nuit", language: "fr-FR", now: now)
check(taught != nil && taught?.steps == steps, "Regarde-moi faire saves recent demonstration")
if case .found(let m) = ms.lookupMacro(name: "mode nuit", screenHash: "abc", now: now) {
    check(m.steps == steps, "macro triggerable by name")
} else { check(false, "macro lookup by name") }
check(ms.lookupMacro(name: "mode nuit", screenHash: "zzz", now: now) == .none, "screen-dependent macro needs same start screen")
check(ms.lookupMacro(name: "mode nuit", screenHash: "abc", now: now.addingTimeInterval(90_000)) == .expired, "macro older than 24 h expires")
let msReload = TrajectoryStore(fileURL: macroJournal)
check(msReload.macroCount == 1, "macro persisted in JSONL")
if case .found = msReload.lookupMacro(name: "MODE NUIT", screenHash: "abc", now: now) { check(true, "") } else { check(false, "macro reloaded and found") }
check(msReload.match(utterance: "mode nuit", screenHash: "abc") == nil, "macro lines are not read as single trajectories")

// Armed teaching
let armed = TrajectoryStore(fileURL: tmp.appendingPathComponent("armed.jsonl"))
check(armed.beginTeaching("lecture", language: "fr", now: now) == nil && armed.armedMacroName == "lecture", "no recent demo -> recording armed")
armed.appendDemonstrated([ChainGesture(kind: .tap, x: 0.1, y: 0.1)], screenHashBefore: "s1")
armed.appendDemonstrated([ChainGesture(kind: .tap, x: 0.2, y: 0.2)], screenHashBefore: "s2")
check(armed.armedStepCount == 2, "demonstrated steps collected")
let finished = armed.finishTeaching(language: "fr", now: now)
check(finished?.steps.count == 2 && armed.armedMacroName == nil, "c'est bon saves armed macro")
if case .found = armed.lookupMacro(name: "lecture", screenHash: "s1", now: now) { check(true, "") } else { check(false, "armed macro found") }
check(armed.saveMacro(name: "trop", language: "fr", steps: Array(repeating: tap1, count: 6), screenHashBefore: "s") == nil, "macro > 5 steps refused")
check(armed.forgetMacro(name: "lecture") && armed.lookupMacro(name: "lecture", screenHash: "s1") == .none, "forget macro")

// Ambiguity: same name, same screen, different steps
let ambURL = tmp.appendingPathComponent("amb.jsonl")
let stamp = ISO8601DateFormatter().string(from: now)
func macroLine(_ id: String, _ x: Double) -> String {
    "{\"kind\":\"macro\",\"id\":\"\(id)\",\"timestamp\":\"\(stamp)\",\"nameNormalized\":\"soir\",\"displayName\":\"soir\",\"language\":\"fr\",\"screenHashBefore\":\"\",\"steps\":[{\"kind\":\"tap\",\"x\":\(x),\"y\":0.5}],\"verifiedSuccessCount\":2,\"failCount\":0}"
}
try! (macroLine("00000000-0000-0000-0000-000000000001", 0.5) + "\n" + macroLine("00000000-0000-0000-0000-000000000002", 0.2) + "\n").write(to: ambURL, atomically: true, encoding: .utf8)
let amb = TrajectoryStore(fileURL: ambURL)
check(amb.macroCount == 2, "two macro lines loaded")
check(amb.lookupMacro(name: "soir", screenHash: nil, now: now) == .ambiguous, "identical name with different steps is ambiguous")

// Macro outcomes follow the 2-success / 0.8 rule
if case .found(let m) = ms.lookupMacro(name: "mode nuit", screenHash: "abc", now: now) {
    ms.recordMacroOutcome(id: m.id, success: false, now: now)
    check(ms.lookupMacro(name: "mode nuit", screenHash: "abc", now: now) == .none, "1 failure on 2 successes (0.67) disables macro")
} else { check(false, "macro outcome setup") }

// Macro voice grammar FR/ES/EN
check(MacroVoice.parse("Regarde-moi faire mode nuit") == .teach("mode nuit"), "FR teach")
check(MacroVoice.parse("Regarde moi faire") == .teach(""), "FR teach unnamed")
check(MacroVoice.parse("Enregistre la macro lecture") == .teach("lecture"), "FR record macro")
check(MacroVoice.parse("Quand je dis mode nuit, fais") == .teach("mode nuit"), "FR quand je dis")
check(MacroVoice.parse("Watch me do evening") == .teach("evening"), "EN watch me")
check(MacroVoice.parse("Save macro night") == .teach("night"), "EN save macro")
check(MacroVoice.parse("Mírame hacerlo noche") == .teach("noche"), "ES mirame")
check(MacroVoice.parse("Guarda la macro noche") == .teach("noche"), "ES guarda macro")
check(MacroVoice.parse("C'est bon") == .finishTeaching, "FR finish")
check(MacroVoice.parse("Ya está") == .finishTeaching, "ES finish")
check(MacroVoice.parse("Annule la macro") == .cancelTeaching, "FR cancel")
check(MacroVoice.parse("Lance la macro nuit") == .run("nuit"), "FR run")
check(MacroVoice.parse("Play macro night") == .run("night"), "EN run")
check(MacroVoice.parse("Ejecuta la macro noche") == .run("noche"), "ES run")
check(MacroVoice.parse("Supprime la macro nuit") == .forget("nuit"), "FR forget")
check(MacroVoice.parse("Ouvre Plans") == nil, "ordinary command is not a macro command")
check(MacroVoice.parse("Retour") == nil, "shortcut is not a macro command")

// MARK: 6. FR/ES/EN 0-token shortcuts
let shortcutCases: [(String, ShortcutCommand)] = [
    ("Go home", .home), ("Retour à l’accueil", .home), ("s'il te plaît, écran d'accueil", .home), ("Volver al inicio", .home),
    ("Go back", .back), ("Revenir en arrière", .back), ("Volver atrás por favor", .back),
    ("Scroll down", .scrollDown), ("Descends", .scrollDown), ("Baja", .scrollDown),
    ("Scroll up", .scrollUp), ("Remonte", .scrollUp), ("Sube", .scrollUp),
    ("Swipe left", .scrollLeft), ("À gauche", .scrollLeft), ("A la izquierda", .scrollLeft),
    ("Swipe right", .scrollRight), ("À droite", .scrollRight), ("A la derecha", .scrollRight),
    ("Recent apps", .switcher), ("Multitâche", .switcher), ("Multitarea", .switcher),
    ("Spotlight", .spotlight), ("Ouvre Spotlight", .spotlight),
]
for (phrase, expected) in shortcutCases {
    check(ShortcutCore.classify(phrase) == expected, "shortcut \(phrase) -> \(expected)")
}
check(ShortcutCore.classify("Ouvre Plans") == nil, "open app is not a fixed shortcut")
check(ShortcutCore.classify("Envoie le message") == nil, "sensitive sentence is not a shortcut")
check(VoiceText.normalize("Écran d’accueil !") == "ecran d accueil", "normalization folds diacritics and apostrophes")

// MARK: 7. Sensitive-action confirmation gate FR/ES/EN
let sensitive: [(String, SensitiveKind)] = [
    ("Send the message", .send), ("Envoie le message à Marie", .send), ("Envía el mensaje", .send),
    ("Post this on my feed", .post), ("Publie la photo", .post), ("Publica la foto", .post),
    ("Buy this book", .buy), ("Pay now", .buy), ("Achète ce livre", .buy), ("Paie la commande", .buy), ("Compra esto", .buy), ("Paga ahora", .buy),
    ("Install the app", .install), ("Installe l'application", .install), ("Instala la aplicación", .install),
    ("Delete this photo", .delete), ("Supprime la conversation", .delete), ("Elimina la foto", .delete), ("Borra todo", .delete),
]
for (phrase, kind) in sensitive {
    check(SafetyGate.classify(phrase) == kind, "sensitive \(phrase) -> \(kind)")
    check(SafetyGate.confirmationNeeded(enabled: true, utterance: phrase) == kind, "confirmation required for \(phrase)")
    check(SafetyGate.confirmationNeeded(enabled: false, utterance: phrase) == nil, "toggle OFF skips confirmation for \(phrase)")
}
for phrase in ["Ouvre Plans", "Scroll down", "Descends", "Go home", "Cherche la météo", "Delete the last letter", "Appuie sur supprimer"] {
    check(SafetyGate.classify(phrase) == nil, "not sensitive: \(phrase)")
}
check(SafetyGate.actionIsSensitive(name: "type_text", arguments: "{\"text\":\"salut\",\"submit\":true}") == .send, "submitted text counts as send")
check(SafetyGate.actionIsSensitive(name: "type_text", arguments: "{\"text\":\"salut\"}") == nil, "plain typing not sensitive")
check(SafetyGate.confirmationNeeded(enabled: true, utterance: "écris salut", actionName: "type_text", arguments: "{\"text\":\"salut\",\"submit\":true}") == .send, "model submit gated")
let defaults = UserDefaults.standard
defaults.removeObject(forKey: SafetyChoice.enabledKey)
check(SafetyChoice.enabled, "sensitive confirmation default ON")
SafetyChoice.enabled = false
check(!SafetyChoice.enabled, "toggle can be turned off")
defaults.removeObject(forKey: SafetyChoice.enabledKey)
check(SafetyGate.question(.send, utterance: "envoie", language: "fr").contains("Confirmez"), "FR question")
check(SafetyGate.question(.buy, utterance: "compra", language: "es").contains("Confirmas"), "ES question")
check(SafetyGate.question(.delete, utterance: "delete", language: "en").contains("confirm"), "EN question")

print("M4 logic tests: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }
print("M4 PASS")
