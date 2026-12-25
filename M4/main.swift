import Foundation
let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at:path) }
var j = try Journal(path)
let tap = Button(control:.pause,x:120,y:200)
let a = Frame(host:.safari,player:1,window:1,width:1000,height:500,playing:true,fullscreen:false,obstructed:false,buttons:[tap],tick:10)
var b = a
b.tick = 11
b.playing = false
precondition(b.delta(from:a) == ["playing"])
precondition(j.replay(.pause,frame:a,tick:10,permitted:true) == nil)
let ok = try j.record(.pause,before:a,tapped:tap,after:b,interrupted:false)
precondition(ok)
j = try Journal(path)
var shifted = a
shifted.buttons = [Button(control:.pause,x:800,y:300)]
let position = j.replay(.pause,frame:shifted,tick:10.1,permitted:true)
precondition(position?.0 == 0.8 && position?.1 == 0.6)
precondition(j.replay(.pause,frame:a,tick:11,permitted:true) == nil)
precondition(j.replay(.pause,frame:a,tick:10,permitted:false) == nil)
precondition(j.replay(.pause,frame:a,tick:10,permitted:true,now:Date().addingTimeInterval(90000)) == nil)
for i in 0..<6 {
    var f = a
    switch i {
    case 0: f.host = .youtube
    case 1: f.buttons.append(tap)
    case 2: f.obstructed = true
    case 3: f.buttons = []
    case 4: f.playing = false
    default: f.width = 100
    }
    precondition(j.replay(.pause,frame:f,tick:10,permitted:true) == nil)
}
for i in 0..<8 {
    var f = b
    switch i {
    case 0: f.host = .youtube
    case 1: f.player = 2
    case 2: f.window = 2
    case 3: f.tick = 14
    case 4: f.playing = true; f.fullscreen = true
    case 5: f.obstructed = true
    case 6: f.tick = 10
    default: break
    }
    let recorded = try j.record(.pause,before:a,tapped:tap,after:f,interrupted:i == 7)
    precondition(!recorded)
    precondition(j.replay(.pause,frame:a,tick:10,permitted:true) == nil)
}
for c in [Control.play,.expand] {
    var start = a
    start.playing = false
    let button = Button(control:c,x:25,y:50)
    start.buttons = [button]
    var end = start
    end.tick += 1
    end.playing = c == .play
    end.fullscreen = c == .expand
    for _ in 1...30 {
        let success = try j.record(c,before:start,tapped:button,after:end,interrupted:false)
        precondition(success)
    }
    precondition(j.replay(c,frame:start,tick:10,permitted:true) != nil)
}
precondition(j.rows.count == 50)
let bytes = try Data(contentsOf:path).count
print("M4 PASS | 3 controls | 6 replay refusals + permissions and freshness | 8 rejected effects | 50 receipts bytes",bytes)
try j.erase()
let empty = try Journal(path)
precondition(empty.rows.isEmpty)
print("M4 erase PASS")

var middle = b
middle.buttons = [Button(control:.expand,x:40,y:20)]
var finish = middle
finish.tick = 12
finish.fullscreen = true
let allowed: Set<Control> = [.pause,.expand]
for i in 0..<5 {
    try j.record(.pause,before:a,tapped:tap,after:middle,interrupted:false)
    try j.record(.expand,before:middle,tapped:middle.buttons[0],after:finish,interrupted:false)
    var chain = ReplayChain([.pause,.expand])!
    let first = chain.next(a,tick:10,allowed:allowed,journal:j)
    precondition(first != nil)
    let early = chain.next(middle,tick:11,allowed:allowed,journal:j)
    precondition(early == nil)
    try chain.check(i == 1 ? a : middle,interrupted:i == 2,journal:&j)
    var upcoming = middle
    if i == 3 { upcoming.window = 2 }
    let second = chain.next(upcoming,tick:11,allowed:i == 4 ? [.pause] : allowed,journal:j)
    if i == 0 {
        precondition(second != nil)
        try chain.check(finish,interrupted:false,journal:&j)
        precondition(chain.completed)
    } else {
        precondition(second == nil && chain.stopped && !chain.completed)
    }
}
print("M4 PASS | pause + expand | prevented duplicate dispatch, failed step, interruption, window swap, permission withdrawal")
