//
//  HiddenAppTests.swift
//  ProjectorTests
//
//  Drives the whole real app, invisibly and silently. Run with scripts/qa.sh.
//
//  Stubbed: CoreMIDI (events go straight to MIDISyncActor.handleMIDIEvents),
//  audible output, window visibility, alert answers, and the very last step of
//  quitting. Never stub the step whose outcome a test claims.
//

#if PROJECTOR_QA
import XCTest
import AppKit
import SwiftUI
import AVFoundation
import MIDIKitCore
import MIDIKitSync
import SwiftTimecodeCore
@testable import Projector

let qaDir = ProcessInfo.processInfo.environment["PROJECTOR_QA_DIR"] ?? NSTemporaryDirectory()
func qaLog(_ s: String) {
    let h = FileHandle(forWritingAtPath: qaDir + "/qa.log")!; h.seekToEndOfFile(); h.write((s + "\n").data(using: .utf8)!); try? h.close()
}
/// Limits for the timecode suites, in frames, seconds or milliseconds. Each is the
/// reading taken on 2026-12-30 with room for a busy Mac, not a target.
enum QALimit {
    static let settledPictureFrames = 2.0
    static let mainThreadStallMilliseconds = 250.0
    static let floodedPictureFrames = 3.0
    /// A locate during playback may pause picture while it finds its place.
    static let locatePauseSeconds = 1.0
    static let locateWrongSeconds = 1.5
}
@MainActor
class QABase: XCTestCase {
    var v: ContentView { QA.view! }
    var e: PlaybackEngine { v.playbackEngine }
    var main: NSWindow { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }! }
    func nap(_ s: Double) async throws { try await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    override func setUp() async throws {
        for _ in 0..<100 where QA.view == nil { try await nap(0.05) }
        try await nap(0.8)
        v.alerts.dismiss(); try await nap(1); XCTAssertNil(main.attachedSheet, "left over from an earlier test")
        QA.key = main
        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: main)
        main.setContentSize(NSSize(width: 1500, height: 950))
        e.qaSilence()
        XCTAssertEqual(main.alphaValue, 0); XCTAssertFalse(NSApp.isActive)
        QA.alerts = []; QA.alertAnswers = []; QA.terminations = 0; QA.quits = 0; QA.blocked = 0
    }
    func movie(_ r: TimecodeFrameRate) -> URL {
        let n = r == .fps23_976 ? "2398" : r == .fps25 ? "25" : (r == .fps29_97 || r == .fps29_97d) ? "2997" : "24"
        return URL(fileURLWithPath: qaDir + "/media/m\(n).mov")
    }
    /// Quiet noise from the first sample: -60 dB, and the mixer is at zero.
    func tone(_ seconds: Double) throws -> URL {
        let url = URL(fileURLWithPath: qaDir + "/media/t-\(UUID().uuidString).wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(seconds * 48000))!
        b.frameLength = b.frameCapacity
        for c in 0..<2 { for i in 0..<Int(b.frameLength) { b.floatChannelData![c][i] = (i / 24) % 2 == 0 ? 0.001 : -0.001 } }
        try f.write(from: b); return url
    }
    func project(_ rate: TimecodeFrameRate, reelAt: Int = 480, reelSeconds: Double = 50, clips: [(Int, Int)] = []) async throws -> Timeline {
        var cfg = TimelineConfig(startTimecode: Timecode(.components(h: 1), at: rate, by: .clamping),
                                 endTimecode: Timecode(.components(h: 1, m: 5), at: rate, by: .clamping), frameRate: rate)
        cfg.frameRate = rate
        let reel = VideoReel(sourceURL: movie(rate), timelineStartFrame: reelAt, durationFrames: Int(reelSeconds * rate.fps), sourceFrameRate: rate, name: "Reel")
        var made: [AudioClip] = []
        for c in clips { made.append(AudioClip(sourceURL: try tone(Double(c.1) / rate.fps), timelineStartFrame: c.0, durationFrames: c.1)) }
        let t = Timeline(config: cfg, videoReels: [reel], audioLanes: [AudioLane(name: "Dx 1", clips: made)])
        v.timelineManager.timeline = t
        v.syncTimelineToPlaybackEngine()
        e.seekToFrame(0); try await nap(0.8); e.qaSilence()
        return t
    }
    func shot(_ name: String, _ w: NSWindow? = nil) {
        let w = w ?? main
        guard let view = w.contentView?.superview ?? w.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: qaDir + "/\(name).png"))
    }
}
/// A DAW: quarter-frames at real time, delivered to the app's actor in order.
final class QADAW {
    let gen: MTCGenerator
    private let feed: AsyncStream<[MIDIEvent]>.Continuation
    let actor: MIDISyncActor
    init(_ actor: MIDISyncActor) {
        self.actor = actor
        let (s, c) = AsyncStream<[MIDIEvent]>.makeStream(); feed = c
        gen = MTCGenerator(name: "daw") { c.yield($0) }
        gen.locateBehavior = .ifDifferent
        Task { for await ev in s { await actor.handleMIDIEvents(ev) } }
    }
    func mmcStop() { feed.yield([try! MIDIEvent.sysEx7(rawBytes: [0xF0, 0x7F, 0x7F, 0x06, 0x01, 0xF7])]) }
}
@MainActor
final class QA1Chase: QABase {
    struct S { let t: Double, want: Double, head: Int, pic: Double, rate: Float, gap: Bool }
    /// Rolls the DAW; returns what the app did.
    func roll(_ daw: QADAW, from tc: Timecode, seconds: Double, watch: UUID? = nil) async throws -> (s: [S], onset: Double?) {
        let cfg = e.timeline.config
        let base = Double(cfg.frame(for: tc))
        let speed = cfg.frameRate.frameDuration.doubleValue
        daw.gen.locate(to: tc); try await nap(0.6)
        let t0 = DispatchTime.now().rawValue
        daw.gen.start(now: tc)
        var out: [S] = []; var tapped = false
        final class Box { var onset: UInt64? }; let box = Box()
        func secs(_ h: UInt64) -> Double { AVAudioTime.seconds(forHostTime: h) - AVAudioTime.seconds(forHostTime: t0) }
        while true {
            let now = secs(mach_absolute_time()); if now > seconds { break }
            if let id = watch, !tapped, let p = e.qaPlayer(id) {
                tapped = true
                p.installTap(onBus: 0, bufferSize: 512, format: nil) { b, w in
                    guard box.onset == nil, w.isHostTimeValid, let d = b.floatChannelData?[0] else { return }
                    for i in 0..<Int(b.frameLength) where abs(d[i]) > 0.0002 {
                        box.onset = w.hostTime + AVAudioTime.hostTime(forSeconds: Double(i) / b.format.sampleRate); return
                    }
                }
            }
            let reel = e.activeReel
            let pic = (e.currentPlayer?.currentTime().seconds ?? 0) / speed + Double(reel?.timelineStartFrame ?? 0)
            let real = tc.frameRate == cfg.frameRate ? now / speed : now * Double(cfg.frameRate.fps.rounded()) * (tc.frameRate.fps / tc.frameRate.fps.rounded())
            out.append(S(t: now, want: base + real, head: e.currentFrame, pic: pic, rate: e.currentPlayer?.rate ?? 0, gap: e.isInGap))
            try await nap(0.02)
        }
        return (out, box.onset.map(secs))
    }
    func report(_ name: String, _ s: [S], settle: Double) -> (maxErr: Double, back: Int, picErr: Double) {
        let l = s.filter { $0.t > settle }
        let head = l.map { abs(Double($0.head) - $0.want) }.max() ?? .infinity
        let p = l.filter { !$0.gap && $0.rate != 0 }.map { $0.pic - $0.want }
        let steps = zip(s, s.dropFirst()).filter { $1.head < $0.head }.map { ($0.t, $0.head - $1.head) }; let back = steps.filter { $0.1 > 3 }.count; if !steps.isEmpty { qaLog("   steps back (s, frames): \(steps.map { String(format: "%.2f", $0.0) + "s/" + String($0.1) })") }
        let pic = p.map(abs).max() ?? .infinity  // Picture that never ran is a failure, not a perfect score.
        qaLog("\(name): playhead max error \(String(format: "%.1f", head)) f; picture error \(p.isEmpty ? "n/a" : String(format: "%.2f…%.2f", p.min()!, p.max()!)) f; playhead went backwards \(back)x; samples \(l.count)")
        return (head, back, pic)
    }
    func tc(_ s: String, _ r: TimecodeFrameRate) throws -> Timecode { try Timecode(.string(s), at: r) }

    func testA_matchingRates() async throws {
        for r in [TimecodeFrameRate.fps24, .fps23_976, .fps25, .fps29_97, .fps29_97d] {
            let n = Int(r.fps.rounded()); let start = 2 * n
            _ = try await project(r, reelAt: start)
            let daw = QADAW(v.midiSyncActor)
            let x = try await roll(daw, from: Timecode(.components(h: 1, m: 0, s: 5), at: r, by: .clamping), seconds: 8)
            let q = report("match \(r.stringValueVerbose)", x.s, settle: 1.5)
            XCTAssertLessThan(q.maxErr, 8); XCTAssertEqual(q.back, 0); XCTAssertLessThan(q.picErr, 2)
            daw.gen.stop(); try await nap(1.2)
            let a = e.currentFrame; try await nap(1); XCTAssertEqual(e.currentFrame, a)
            qaLog("   stop: rests at \(a), last timecode \(Int(x.s.last!.want)), rate \(e.currentPlayer?.rate ?? -1)")
            XCTAssertLessThan(abs(Double(a) - x.s.last!.want), 6); XCTAssertEqual(e.currentPlayer?.rate ?? 0, 0)
        }
    }
    func testB_mismatchedRates() async throws {
        for r in [TimecodeFrameRate.fps25, .fps30, .fps29_97d] {
            _ = try await project(.fps24, reelAt: 48)
            e.seekToFrame(300); try await nap(0.8)
            let daw = QADAW(v.midiSyncActor)
            let x = try await roll(daw, from: Timecode(.components(h: 1, m: 0, s: 10), at: r, by: .clamping), seconds: 8)
            let q = report("\(r.stringValueVerbose) into 24", x.s, settle: 1.5)
            let heads = Set(x.s.filter { $0.t > 1.5 }.map(\.head))
            qaLog("   distinct playhead positions after 1.5 s: \(heads.count), \(heads.min()!)…\(heads.max()!)")
            let label: String = "mismatch-" + String(Int(r.fps * 100)); shot(label, nil)
            XCTAssertEqual(q.back, 0)
            if r == .fps29_97d { XCTAssertEqual(heads.count, 1) } else { XCTAssertLessThan(q.maxErr, 5) }
            daw.gen.stop(); try await nap(1.5)
        }
    }
    func testC_rollInAndClips() async throws {
        // Reel at 20 s. A clip starting inside it, and a clip that outlasts it.
        let t = try await project(.fps24, reelAt: 480, reelSeconds: 8, clips: [(540, 288)])
        let id = t.audioLanes[0].clips[0].id
        let daw = QADAW(v.midiSyncActor)
        let x = try await roll(daw, from: tc("01:00:05:00", .fps24), seconds: 27, watch: id)
        _ = report("roll in 15 s ahead", x.s, settle: 1.5)
        var last = -99
        for q in x.s where q.head / 12 != last { last = q.head / 12; qaLog("     t \(String(format: "%.2f", q.t)) want \(Int(q.want)) head \(q.head) pic \(Int(q.pic)) rate \(q.rate) gap \(q.gap)") }
        qaLog("     reels \(e.timeline.videoReels.count) lanes \(e.timeline.audioLanes.map { $0.clips.count }) clipAt \(e.timeline.audioLanes.first?.clips.first?.timelineStartFrame ?? -1) reelAt \(e.timeline.videoReels.first?.timelineStartFrame ?? -1)")
        let entered = x.s.first { !$0.gap && $0.rate == 1 && $0.want >= 479 }
        let en: Double = entered?.want ?? -1
        qaLog("   picture rolling at timecode frame \(en) (reel starts 480)")
        let on: Double = 120 + (x.onset ?? -999) * 24
        qaLog("   clip placed at 540 first heard at frame \(on)")
        XCTAssertNotNil(entered); XCTAssertLessThan(entered?.want ?? 999, 492)
        XCTAssertEqual(120 + (x.onset ?? 0) * 24, 540, accuracy: 1.5)
        // Picture ends at 672, clip at 828; now at ~768.
        XCTAssertTrue(e.isInGap); XCTAssertTrue(e.audioClipIsPlaying(id), "audio past the end of picture")
        qaLog("   at frame \(e.currentFrame), past picture end 672: audio playing = \(e.audioClipIsPlaying(id))")
        daw.gen.stop(); try await nap(1.2)
        XCTAssertFalse(e.audioClipIsPlaying(id), "stops with the DAW")
    }
    func testD_locatesWhileRollingAndStopped() async throws {
        _ = try await project(.fps24, reelAt: 48)
        let daw = QADAW(v.midiSyncActor)
        let jumps = ["01:00:10:00", "01:00:40:00", "01:00:05:00", "01:00:30:12"]
        for i in 0..<4 { let s = jumps[i]
            let x = try await roll(daw, from: tc(s, .fps24), seconds: 3)
            let q = report("jump \(i + 1) to \(s)", x.s, settle: 1)
            XCTAssertLessThan(q.maxErr, 4); XCTAssertLessThan(q.picErr, 2)
            if i % 2 == 0 { daw.gen.stop(); try await nap(0.8) }
        }
        daw.gen.stop(); try await nap(1)
        // Transport stopped, user clicks around in the DAW.
        for s in ["01:00:20:00", "01:00:08:05", "01:00:03:00"] {
            let t = try tc(s, .fps24); daw.gen.locate(to: t); try await nap(0.8)
            let want = e.timeline.config.frame(for: t)
            let pic = (e.currentPlayer?.currentTime().seconds ?? -1) * 24 + 48
            qaLog("stopped locate \(s): want \(want), playhead \(e.currentFrame), picture \(String(format: "%.2f", pic))")
            XCTAssertEqual(e.currentFrame, want); XCTAssertEqual(pic, Double(want), accuracy: 1)
        }
    }
}

extension QA1Chase {
    /// Locate, wait like a person does, then play - from a gap close to a reel, a gap far
    /// from it, and in a reel that is not the loaded one.
    func testE_locateWaitPlay() async throws {
        for (name, from, reel1, reel2) in [("gap, 4 s before the loaded reel", 384, 480, 5000), ("gap, 15 s before it", 120, 480, 5000),
                                           ("inside the other reel", 1300, 480, 1200), ("gap before the other reel", 1150, 480, 1200)] {
            _ = try await project(.fps24, reelAt: reel1, reelSeconds: 20)
            var t = v.timelineManager.timeline
            t.videoReels.append(VideoReel(sourceURL: movie(.fps24), timelineStartFrame: reel2, durationFrames: 480, name: "Reel 2"))
            v.timelineManager.timeline = t; v.syncTimelineToPlaybackEngine()
            e.seekToFrame(600); try await nap(1)      // reel 1 loaded
            let daw = QADAW(v.midiSyncActor)
            let start = e.timeline.config.timecode(at: from)
            daw.gen.locate(to: start); try await nap(1.5)
            let x = try await roll(daw, from: start, seconds: from == 120 ? 18 : 8)
            let l = x.s.last!
            qaLog("\(name): after \(Int(l.t)) s timecode \(Int(l.want)), playhead \(l.head), picture \(Int(l.pic)), rate \(l.rate)")
            XCTAssertEqual(l.rate, 1, name); XCTAssertEqual(l.pic, l.want, accuracy: 2, name)
            daw.gen.stop(); try await nap(1.2)
        }
    }
}

extension QABase {
    func at(_ x: Double, _ yTop: Double) -> NSPoint { NSPoint(x: x, y: main.contentView!.bounds.height - yTop) }
    func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = [], in w: NSWindow? = nil) async throws {
        let w = w ?? QA.key!
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            NSApp.postEvent(NSEvent.keyEvent(with: t, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!, atStart: false)
        }
        try await nap(0.12)
    }
    func type(_ s: String) async throws {
        let codes: [Character: UInt16] = ["a":0,"s":1,"d":2,"m":46,"y":16,"l":37,"n":45,"e":14," ":49,"q":12,"0":29,"1":18,"2":19,"3":20,"5":23]
        for c in s { try await key(String(c), codes[Character(c.lowercased())] ?? 0, c.isUppercase ? .shift : []) }
    }
    func click(_ p: NSPoint, count: Int = 1, in w: NSWindow? = nil) async throws {
        let w = w ?? main
        for c in 1...count { for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: c, pressure: t == .leftMouseDown ? 1 : 0)!, atStart: false)
        } }
        try await nap(0.6)
    }
    var field: String? { (QA.key?.firstResponder as? NSTextView)?.string }
    var clips: Int { v.timelineManager.timeline.audioLanes.reduce(0) { $0 + $1.clips.count } }
    var laneName: String { v.timelineManager.timeline.audioLanes.first?.name ?? "-" }
}
@MainActor
final class QA2Editing: QABase {
    func testKeys() async throws {
        _ = try await project(.fps24, reelAt: 480, clips: [(480, 720)])
        try await nap(1); shot("edit-0")
        let clip = at(307, 560)

        // Something undoable on the timeline first: delete the clip and bring it back.
        try await click(clip); try await key("\u{7f}", 51)
        qaLog("clip selected, Delete: clips \(clips)"); XCTAssertEqual(clips, 0)
        try await key("z", 6, .command); qaLog("Cmd-Z: clips \(clips)"); XCTAssertEqual(clips, 1)

        NotificationCenter.default.post(name: QA.renameLane, object: nil); try await nap(0.6)
        qaLog("double-click lane name: editing=\(TextEditingFocus.isEditing) text=\(field ?? "nil")")
        XCTAssertEqual(field, "Dx 1")
        try await type("My Lane")
        qaLog("typed 'My Lane': field=\(field ?? "nil") playing=\(e.isPlaying) playhead=\(e.currentFrame)")
        XCTAssertEqual(field, "My Lane"); XCTAssertFalse(e.isPlaying)
        shot("edit-1")
        try await key("\u{7f}", 51); qaLog("Delete: field=\(field ?? "nil") clips=\(clips)")
        XCTAssertEqual(field, "My Lan"); XCTAssertEqual(clips, 1)
        try await key("z", 6, .command); qaLog("Cmd-Z: field=\(field ?? "nil") clips=\(clips) lane=\(laneName)")
        XCTAssertNotEqual(field, "My Lan"); XCTAssertEqual(clips, 1)
        try await key("a", 0, .command); try await type("Mds")
        try await key("\u{f702}", 123, .function); try await type("e")   // caret left, then insert
        qaLog("Cmd-A, 'Mds', left arrow, 'e': field=\(field ?? "nil")"); XCTAssertEqual(field, "Mdes")
        try await key("\r", 36); qaLog("Return: lane=\(laneName) editing=\(TextEditingFocus.isEditing)"); XCTAssertEqual(laneName, "Mdes")
        NotificationCenter.default.post(name: QA.renameLane, object: nil); try await nap(0.6); try await type("Mm"); try await key("\u{1b}", 53)
        qaLog("rename then Escape: lane=\(laneName)"); XCTAssertEqual(laneName, "Mdes")
        XCTAssertFalse(e.isPlaying)

        // Timecode field.
        try await click(at(649, 394), count: 1); qaLog("Position field: editing=\(TextEditingFocus.isEditing) text=\(field ?? "nil")")
        try await key("a", 0, .command); try await type("01002500"); qaLog("   typed: \(field ?? "nil") playing=\(e.isPlaying)")
        try await key("\r", 36); try await nap(0.6); qaLog("   Return: playhead=\(e.currentFrame) (25 s = 600)")
        XCTAssertEqual(e.currentFrame, 600)

        func boxes() -> [String] { func all(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(all) }
            return all(main.contentView!).filter(\.isEditable).map(\.stringValue) }
        qaLog("boxes [position, start]: \(boxes())")
        try await click(at(800, 394)); try await key("a", 0, .command); try await type("00590000"); try await key("\r", 36); try await nap(0.8)
        qaLog("Start TC to 00:59:00:00: \(boxes()), start=\(v.timelineManager.timeline.config.startTimecode.stringValue()) playhead=\(e.currentFrame)")
        shot("start-tc"); XCTAssertEqual(boxes().first, e.currentTimecode.stringValue()); XCTAssertNil(main.attachedSheet)

        // Player window in front.
        try await click(at(590, 560))
        PlayerWindowController.shared.show(); try await nap(0.5)
        if let pw = NSApp.windows.first(where: { $0 is PlayerVideoWindow }) {
            XCTAssertEqual(pw.alphaValue, 0)
            QA.key = pw
            let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pw.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
            let took = NSApp.mainMenu!.performKeyEquivalent(with: ev); pw.sendEvent(ev); try await nap(0.3)
            qaLog("menu takes the Delete key: \(took)"); qaLog("player window in front, Delete: clips=\(clips)"); XCTAssertEqual(clips, 1)
            pw.orderOut(nil); QA.key = main
            try await click(at(590, 560)); try await key("\u{7f}", 51); try await nap(0.3)
            qaLog("main window back in front, Delete: clips=\(clips)"); XCTAssertEqual(clips, 0)
            try await key("z", 6, .command); XCTAssertEqual(clips, 1)
        } else { XCTFail("no player window") }

        // Space with nothing being edited.
        try await click(at(1100, 800)); try await key(" ", 49); try await nap(1)
        qaLog("Space: playing=\(e.isPlaying)"); XCTAssertTrue(e.isPlaying)
        try await key(" ", 49); qaLog("Space again: playing=\(e.isPlaying)"); XCTAssertFalse(e.isPlaying)
        shot("edit-2")
    }
}
@MainActor
final class QA3SaveQuit: QABase {
    func sheet() async throws -> NSWindow? { for _ in 0..<40 { if let s = main.attachedSheet { try await nap(0.4); return s }; try await nap(0.05) }; return nil }
    func testSaveQuit() async throws {
        let out = URL(fileURLWithPath: qaDir + "/saved"); try? FileManager.default.removeItem(at: out)
        try? FileManager.default.removeItem(at: out); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: movie(.fps24), to: out.appendingPathComponent("reel.mov"))
        _ = try await project(.fps24, reelAt: 480, clips: [(480, 240)])
        var t = v.timelineManager.timeline
        t.videoReels = [VideoReel(sourceURL: out.appendingPathComponent("reel.mov"), timelineStartFrame: 480, durationFrames: 1200, name: "Reel")]
        v.timelineManager.timeline = t; try await nap(0.6)
        XCTAssertTrue(AppDelegate.hasUnsavedChanges); let d = QA.delegate!

        // Quit > Cancel in the alert.
        QA.alertAnswers = [.alertThirdButtonReturn]
        XCTAssertEqual(d.applicationShouldTerminate(NSApp), .terminateCancel)
        // Quit > Save > Escape out of the sheet.
        QA.alertAnswers = [.alertFirstButtonReturn]
        XCTAssertEqual(d.applicationShouldTerminate(NSApp), .terminateCancel)
        let s1 = try await sheet(); XCTAssertNotNil(s1); shot("save-sheet", s1)
        QA.key = s1; try await key("s", 1, .command); try await key("s", 1, .command)      // impatient Cmd-S
        try await key("\u{1b}", 53); try await nap(1.2); QA.key = main
        qaLog("quit, Save, cancel sheet: quits=\(QA.terminations) sheet up=\(main.attachedSheet != nil) unsaved=\(AppDelegate.hasUnsavedChanges) reels=\(v.timelineManager.timeline.videoReels.count) saved=\((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? [])")
        XCTAssertEqual(QA.terminations, 0); XCTAssertNil(main.attachedSheet, "no second sheet"); XCTAssertTrue(AppDelegate.hasUnsavedChanges)

        // Quit > Save > name it > Save.
        QA.alertAnswers = [.alertFirstButtonReturn]
        XCTAssertEqual(d.applicationShouldTerminate(NSApp), .terminateCancel)
        let s2 = try await sheet(); XCTAssertNotNil(s2); QA.key = s2
        if !TextEditingFocus.isEditing, let f = s2.flatMap({ Self.textField($0.contentView!) }) { s2!.makeFirstResponder(f) }
        try await type("My Lane"); qaLog("sheet field: \(field ?? "nil")")
        XCTAssertEqual(QA.terminations, 0)
        try await key("\r", 36); try await nap(1.5); QA.key = main
        let file = out.appendingPathComponent("My Lane/My Lane.projector")
        qaLog("quit, Save, named: quits=\(QA.terminations) file=\(FileManager.default.fileExists(atPath: file.path)) unsaved=\(AppDelegate.hasUnsavedChanges) alerts=\(QA.alerts.count)")
        XCTAssertEqual(QA.blocked, 0); XCTAssertEqual(QA.quits, 1); XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(d.applicationShouldTerminate(NSApp), .terminateNow)
        try await nap(2)

        // The saved file really has the work in it.
        let saved = try String(contentsOf: file.appendingPathComponent("project.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("Dx 1"))
        // Edit, Cmd-S saves in place, then close: no question asked.
        v.timelineManager.renameForQA("Second"); try await nap(0.5); XCTAssertTrue(AppDelegate.hasUnsavedChanges)
        try await key("s", 1, .command); try await nap(0.6)
        qaLog("edit, Cmd-S: unsaved=\(AppDelegate.hasUnsavedChanges) on disk=\(try String(contentsOf: file.appendingPathComponent("project.json"), encoding: .utf8).contains("Second")) sheet=\(main.attachedSheet != nil)")
        XCTAssertFalse(AppDelegate.hasUnsavedChanges); XCTAssertTrue(try String(contentsOf: file.appendingPathComponent("project.json"), encoding: .utf8).contains("Second"))

        // Reopen: what was saved comes back.
        NotificationCenter.default.post(name: .newProject, object: nil); try await nap(1)
        qaLog("File > New: reels=\(v.timelineManager.timeline.videoReels.count) unsaved=\(AppDelegate.hasUnsavedChanges)")
        XCTAssertEqual(v.timelineManager.timeline.videoReels.count, 0)
        NotificationCenter.default.post(name: .openProjectFile, object: file); try await nap(2)
        qaLog("reopen: reels=\(v.timelineManager.timeline.videoReels.count) clips=\(clips) lane=\(laneName) unsaved=\(AppDelegate.hasUnsavedChanges)")
        XCTAssertEqual(clips, 1); XCTAssertEqual(laneName, "Second"); XCTAssertFalse(AppDelegate.hasUnsavedChanges)
        shot("reopened")

        // Failed write on quit: stays open.
        v.timelineManager.renameForQA("Third"); try await nap(0.5)
        let dir = file.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: file.path)
        QA.terminations = 0; QA.alertAnswers = [.alertFirstButtonReturn]
        let r = d.applicationShouldTerminate(NSApp); try await nap(1)
        qaLog("quit, Save, disk refuses: quits=\(QA.terminations) unsaved=\(AppDelegate.hasUnsavedChanges)")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertEqual(r, .terminateCancel); XCTAssertEqual(QA.terminations, 0); XCTAssertTrue(AppDelegate.hasUnsavedChanges)
    }
    static func textField(_ v: NSView) -> NSTextField? {
        if let f = v as? NSTextField, f.isEditable { return f }
        for s in v.subviews { if let f = textField(s) { return f } }
        return nil
    }
}
extension TimelineManager { func renameForQA(_ n: String) { timeline.audioLanes[0].name = n } }

@MainActor
final class QA4AfterFields: QABase {
    func state(_ n: String) { qaLog("\(n): editing=\(TextEditingFocus.isEditing) responder=\(main.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "nil") playing=\(e.isPlaying) playhead=\(e.currentFrame) clips=\(clips)") }
    func testAfterEachField() async throws {
        for (n, x, txt) in [("Position", 649.0, "01000500"), ("Start TC", 800.0, "00595500")] {
            _ = try await project(.fps24, reelAt: 480, clips: [(480, 720)]); main.makeFirstResponder(nil)
            try await click(at(x, 394)); state("\(n) clicked")
            try await key("a", 0, .command); try await type(txt); try await key("\r", 36); try await nap(0.5); state("\(n) Return"); qaLog("   start=\(v.timelineManager.timeline.config.startTimecode.stringValue())")
            try await key(" ", 49); try await nap(0.4); state("   Space"); XCTAssertTrue(e.isPlaying, n); if e.isPlaying { e.pause() }
            // Same, but clicking an empty bit of the timeline first.
            try await click(at(x, 394)); try await key("a", 0, .command); try await type(txt); try await key("\r", 36); try await nap(0.3)
            try await click(at(1100, 800)); state("   click empty timeline"); try await key(" ", 49); try await nap(0.4); state("   Space"); if e.isPlaying { e.pause() }
            // Same, with Escape.
            main.makeFirstResponder(nil)
            try await click(at(x, 394)); try await key("\u{1b}", 53); try await nap(0.3); state("   Escape"); try await key(" ", 49); try await nap(0.4); state("   Space"); if e.isPlaying { e.pause() }
        }
    }
    func testPlayerWindowDelete() async throws {
        _ = try await project(.fps24, reelAt: 480, clips: [(480, 720)]); main.makeFirstResponder(nil)
        try await click(at(307, 560)); state("clip clicked")
        PlayerWindowController.shared.show(); try await nap(0.5)
        let pw = NSApp.windows.first { $0 is PlayerVideoWindow }!; QA.key = pw
        let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pw.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
        pw.sendEvent(ev); QA.delegate!.editDelete(nil); try await nap(0.3); state("player window in front, Delete key and menu item"); XCTAssertEqual(clips, 1)
        pw.orderOut(nil); QA.key = main
        QA.delegate!.editDelete(nil); try await nap(0.3); state("main window in front, Edit > Delete"); XCTAssertEqual(clips, 0)
    }
}

@MainActor
final class QA5Output: QABase {
    func testA_deviceThatIsGone() async throws {
        let say = try await playSilence()
        e.setAudioOutputDevice("no-such-device"); e.qaSilence(); try await nap(2.5); say("device that is gone"); XCTAssertTrue(e.isPlaying)
        e.pause()
    }
    func testB_switchOutputWhilePlaying() async throws {
        let names = v.audioManager.availableDevices.map { $0.name }; qaLog("devices \(names.count)")
        guard let bh = v.audioManager.availableDevices.first(where: { $0.name.contains("BlackHole") }) else { throw XCTSkip("BlackHole is not installed") }
        let say = try await playSilence()
        e.setAudioOutputDevice(bh.uid); e.qaSilence(); try await nap(2.5); say("switched to virtual output")
        e.setAudioOutputDevice(nil); e.qaSilence(); try await nap(2.5); say("back to default")
        e.pause()
    }
    /// Plays a silent clip against picture. The result logs the state and checks the clip is still playing.
    func playSilence() async throws -> (String) -> Void {
        _ = try await project(.fps24, reelAt: 48)
        let url = URL(fileURLWithPath: qaDir + "/media/silence.wav"); let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        do { let f = try AVAudioFile(forWriting: url, settings: fmt.settings); let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000 * 40)!; b.frameLength = b.frameCapacity; try f.write(from: b) }
        var t = v.timelineManager.timeline; let c = AudioClip(sourceURL: url, timelineStartFrame: 48, durationFrames: 900); t.audioLanes[0].clips = [c]
        v.timelineManager.timeline = t; e.seekToFrame(60); try await nap(1); e.play(); try await nap(1.5)
        let say: (String) -> Void = { [self] n in let a = e.audioClipSourceSeconds(c.id) ?? -1; let p = (e.currentPlayer?.currentTime().seconds ?? -1); qaLog("\(n): playing=\(e.isPlaying) audio=\(e.audioClipIsPlaying(c.id)) audio-picture offset \(String(format: "%.0f", (a - p) * 1000)) ms"); XCTAssertTrue(e.audioClipIsPlaying(c.id), n) }
        say("default output")
        return say
    }
}

/// Quitting is really asked of macOS here, so a sheet in the way counts as a failure.
@MainActor
final class QA6Quit: QABase {
    func line(_ n: String) { qaLog("\(n): asked=\(QA.terminations) refused=\(QA.blocked) quit=\(QA.quits) relaunch=\(QA.relaunchAtQuit) flag=\(AppDelegate.shouldRelaunchAfterTermination) sheet=\(main.attachedSheet != nil) unsaved=\(AppDelegate.hasUnsavedChanges)") }
    func reset() { QA.terminations = 0; QA.quits = 0; QA.blocked = 0; QA.relaunchAtQuit = false; QA.key = main }
    func codecSheet() async throws -> NSWindow {
        v.alerts.show(.proVideoFormatsInstall(codecName: "Test Codec")); try await nap(1)
        return try XCTUnwrap(main.attachedSheet)
    }
    func testA_relaunchButton() async throws {
        AppDelegate.hasUnsavedChanges = false
        QA.key = try await codecSheet(); shot("codec-sheet", QA.key)
        try await key("\r", 36); try await nap(4)
        line("Relaunch, nothing unsaved")
        XCTAssertEqual(QA.blocked, 0); XCTAssertEqual(QA.quits, 1); XCTAssertTrue(QA.relaunchAtQuit); XCTAssertNil(main.attachedSheet)
    }
    func testB_relaunchThenCancel() async throws {
        _ = try await project(.fps24); try await nap(0.5); reset()
        XCTAssertTrue(AppDelegate.hasUnsavedChanges)
        QA.key = try await codecSheet(); QA.alertAnswers = [.alertThirdButtonReturn]
        try await key("\r", 36); try await nap(4)
        line("Relaunch, unsaved, Cancel")
        XCTAssertEqual(QA.quits, 0); XCTAssertEqual(QA.alerts.count, 1); XCTAssertFalse(AppDelegate.shouldRelaunchAfterTermination, "a later Quit must not relaunch")
    }
    func testC_quitSaveNewProject() async throws {
        for relaunch in [false, true] {
            let out = URL(fileURLWithPath: qaDir + "/saved6-\(relaunch)"); try? FileManager.default.removeItem(at: out); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            NotificationCenter.default.post(name: .newProject, object: nil); try await nap(1)
            _ = try await project(.fps24)
            var t = v.timelineManager.timeline
            try? FileManager.default.copyItem(at: movie(.fps24), to: out.appendingPathComponent("reel.mov"))
            t.videoReels = [VideoReel(sourceURL: out.appendingPathComponent("reel.mov"), timelineStartFrame: 480, durationFrames: 1200, name: "Reel")]
            v.timelineManager.timeline = t; try await nap(0.6); reset()
            QA.alertAnswers = [.alertFirstButtonReturn]
            if relaunch { QA.key = try await codecSheet(); try await key("\r", 36); try await nap(4) } else { NSApp.terminate(nil); try await nap(1.2) }
            let s = try XCTUnwrap(main.attachedSheet); QA.key = s
            if !TextEditingFocus.isEditing, let f = QA3SaveQuit.textField(s.contentView!) { s.makeFirstResponder(f) }
            try await type("My Lane"); try await key("\r", 36); try await nap(4)
            line("New project, \(relaunch ? "Relaunch" : "Quit"), Save, named")
            XCTAssertEqual(QA.blocked, 0); XCTAssertEqual(QA.quits, 1); XCTAssertEqual(QA.relaunchAtQuit, relaunch); XCTAssertNil(main.attachedSheet)
            XCTAssertTrue(FileManager.default.fileExists(atPath: out.path + "/My Lane/My Lane.projector")); reset()
        }
    }
    func testF_closeWindowSave() async throws {
        let out = URL(fileURLWithPath: qaDir + "/saved7"); try? FileManager.default.removeItem(at: out); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        NotificationCenter.default.post(name: .newProject, object: nil); try await nap(1)
        _ = try await project(.fps24)
        var t = v.timelineManager.timeline
        try? FileManager.default.copyItem(at: movie(.fps24), to: out.appendingPathComponent("reel.mov"))
        t.videoReels = [VideoReel(sourceURL: out.appendingPathComponent("reel.mov"), timelineStartFrame: 480, durationFrames: 1200, name: "Reel")]
        v.timelineManager.timeline = t; try await nap(0.6); reset()
        let w = main; QA.alertAnswers = [.alertFirstButtonReturn]
        qaLog("window delegate: \(String(describing: Swift.type(of: w.delegate!))) unsaved=\(AppDelegate.hasUnsavedChanges)")
        w.performClose(nil); try await nap(1.2)
        qaLog("Close window: alerts=\(QA.alerts) visible=\(w.isVisible) sheet=\(w.attachedSheet != nil) asked=\(QA.terminations) refused=\(QA.blocked) quit=\(QA.quits) unsaved=\(AppDelegate.hasUnsavedChanges)")
        let s = try XCTUnwrap(w.attachedSheet); QA.key = s
        if !TextEditingFocus.isEditing, let f = QA3SaveQuit.textField(s.contentView!) { s.makeFirstResponder(f) }
        try await type("My Lane"); try await key("\r", 36); try await nap(4)
        qaLog("Close window, Save, named: visible=\(w.isVisible) asked=\(QA.terminations) refused=\(QA.blocked) quit=\(QA.quits) alerts=\(QA.alerts)")
        XCTAssertFalse(w.isVisible); XCTAssertEqual(QA.blocked, 0)
    }
}

extension QA6Quit {
    func testE_closeCancelAndDiscard() async throws {
        _ = try await project(.fps24); try await nap(0.5); reset(); let w = main
        QA.alertAnswers = [.alertThirdButtonReturn]; w.performClose(nil); try await nap(1)
        qaLog("Close, Cancel: visible=\(w.isVisible) alerts=\(QA.alerts.count) asked=\(QA.terminations) reels=\(v.timelineManager.timeline.videoReels.count)")
        XCTAssertTrue(w.isVisible); XCTAssertEqual(QA.terminations, 0); XCTAssertEqual(QA.alerts.count, 1)
        reset(); QA.alerts = []; QA.alertAnswers = [.alertSecondButtonReturn]; w.performClose(nil); try await nap(2)
        qaLog("Close, Don't Save: visible=\(w.isVisible) alerts=\(QA.alerts.count) quit=\(QA.quits)")
        XCTAssertFalse(w.isVisible); XCTAssertEqual(QA.alerts.count, 1, "asked once"); XCTAssertEqual(QA.quits, 1)
    }
    func testD0_updateWithSheetsOpen() async throws {
        AppDelegate.hasUnsavedChanges = false; reset()
        _ = try await codecSheet(); v.alerts.show(.error("queued behind"))
        NotificationCenter.default.post(name: .projectorDismissModalsRequested, object: UpdateRelaunchHandoff { NSApp.terminate(nil) }); try await nap(3)
        line("Update with a sheet open and an alert queued"); XCTAssertEqual(QA.blocked, 0); XCTAssertEqual(QA.quits, 1); XCTAssertNil(main.attachedSheet)
    }
    func testCa_quitSaveInPlace() async throws {
        let file = URL(fileURLWithPath: qaDir + "/saved6-false/My Lane/My Lane.projector")
        AppDelegate.hasUnsavedChanges = false; QA.alertAnswers = [.alertSecondButtonReturn]
        NotificationCenter.default.post(name: .openProjectFile, object: file); try await nap(2)
        QA.alerts = []; QA.alertAnswers = [.alertFirstButtonReturn]
        v.timelineManager.renameForQA("Renamed"); try await nap(0.6); reset(); XCTAssertTrue(AppDelegate.hasUnsavedChanges)
        NSApp.terminate(nil); try await nap(2)
        line("Saved project, Quit, Save"); XCTAssertEqual(QA.quits, 1); XCTAssertEqual(QA.alerts.count, 1)
        XCTAssertTrue(try String(contentsOf: file.appendingPathComponent("project.json"), encoding: .utf8).contains("Renamed"))
    }
}

/// Timecode that races from zero to where the DAW is, then rolls normally.
@MainActor
final class QA7Race: QABase {
    nonisolated static func qfs(_ frame: Int, fps: Int, rate: Int) -> [MIDIEvent] {
        let f = frame % fps, s = frame / fps % 60, m = frame / fps / 60 % 60, h = frame / fps / 3600
        let n = [f & 15, f >> 4, s & 15, s >> 4, m & 15, m >> 4, h & 15, (h >> 4) | rate << 1]
        return n.enumerated().map { .timecodeQuarterFrame(dataByte: UInt7($0.offset << 4 | $0.element)) }
    }
    /// ordered: one after another. Otherwise a Task per packet, as the app's MIDI port does it.
    func race(_ name: String, ordered: Bool, raceSeconds: Double) async throws {
        _ = try await project(.fps24, reelAt: 0)
        let actor = v.midiSyncActor, target = 86400 + 480, from = 4
        let vm = v.midiSyncViewModel
        final class Done { var v = false }; let done = Done()
        let sender = Task.detached {
            let t0 = DispatchTime.now().uptimeNanoseconds
            func at(_ s: Double) async { let n = DispatchTime.now().uptimeNanoseconds; let w = t0 + UInt64(s * 1e9); if w > n { try? await Task.sleep(nanoseconds: w - n) } }
            var sent = from
            func send(_ ev: [MIDIEvent]) async { if ordered { await actor.handleMIDIEvents(ev) } else { for e in ev { Task { await actor.handleMIDIEvents([e]) } } } }
            while sent < target, raceSeconds > 0 {
                let t = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                let goal = min(target, from + Int(t / raceSeconds * Double(target - from)))
                while sent + 2 <= goal || (goal == target && sent < target) { await send(QA7Race.qfs(sent, fps: 24, rate: 0)); sent += 2 }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            sent = target; let t1 = raceSeconds > 0 ? Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 : 0
            var q = 0
            while q < 6 * 96 { await at(t1 + Double(q) / 96); await send([QA7Race.qfs(sent + q / 8 * 2, fps: 24, rate: 0)[q % 8]]); q += 1 }
            await MainActor.run { done.v = true }
        }
        let t0 = Date(); var heads: [Int] = [], rates = Set<String>(), last = "", lastErr = 0.0, back = 0
        var gaps = 0.0, prev = Date()
        while !done.v {
            let now = Date(); gaps = max(gaps, now.timeIntervalSince(prev)); prev = now
            if heads.last != e.currentFrame { if let h = heads.last, e.currentFrame < h { back += 1 }; heads.append(e.currentFrame) }
            rates.insert(vm.incomingFrameRate.map { String(describing: $0) } ?? "-")
            let tc: String = vm.mtcTimecode.map { $0.stringValue() } ?? "-"
            let pic = (e.currentPlayer?.currentTime().seconds ?? 0) * 24
            let line = "\(e.currentFrame) pic \(Int(pic)) rate \(e.currentPlayer?.rate ?? -1) \(tc) \(vm.mtcState)"
            if Int(now.timeIntervalSince(t0) * 4) != Int(last) ?? -1 { last = String(Int(now.timeIntervalSince(t0) * 4)); qaLog("   \(String(format: "%.2f", now.timeIntervalSince(t0))) playhead \(line)") }
            lastErr = pic - Double(vm.mtcTimecode.map { e.timeline.config.frame(for: $0) } ?? 0)
            try await nap(0.02)
        }
        _ = await sender.value
        qaLog("\(name): took \(String(format: "%.1f", Date().timeIntervalSince(t0))) s, rates shown \(rates.sorted()), playhead positions \(heads.count), backward steps \(back), longest main-thread stall \(Int(gaps * 1000)) ms, final picture minus timecode \(String(format: "%.1f", lastErr)) frames")
        XCTAssertLessThan(abs(lastErr), QALimit.settledPictureFrames, name)
        XCTAssertLessThan(gaps * 1000, QALimit.mainThreadStallMilliseconds, name)
        XCTAssertTrue(rates.isSubset(of: ["-", "24"]), "\(name): showed \(rates)")
        XCTAssertGreaterThan(heads.last ?? 0, 480, name)
        try await nap(1.5)
    }
    func testA_normalOrdered() async throws { try await race("normal, in order", ordered: true, raceSeconds: 0) }
    func testB_normalAsApp() async throws { try await race("normal, delivered as the app does", ordered: false, raceSeconds: 0) }
    func testC_raceOrdered() async throws { try await race("race, in order", ordered: true, raceSeconds: 6) }
    func testD_raceAsApp() async throws { try await race("race, delivered as the app does", ordered: false, raceSeconds: 6) }
}

/// Ordinary timecode with a flood of unrelated MIDI on the same port.
@MainActor
final class QA8Flood: QABase {
    func run(_ name: String, perSecond: Int) async throws {
        _ = try await project(.fps24, reelAt: 0)
        let actor = v.midiSyncActor, vm = v.midiSyncViewModel
        final class Box: @unchecked Sendable { var done = false; var qfDelay: [Double] = [] }; let box = Box()
        let sender = Task.detached {
            let t0 = DispatchTime.now().uptimeNanoseconds; var q = 0, n = 0
            while q < 8 * 96 {
                let t = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                while n < Int(t * Double(perSecond)) { let e = MIDIEvent.cc(UInt7(n % 100), value: .midi1(UInt7(n % 128)), channel: 0); Task { await actor.handleMIDIEvents([e]) }; n += 1 }
                while Double(q) / 96 <= t, q < 8 * 96 {
                    let e = QA7Race.qfs(86400 + 480 + q / 8 * 2, fps: 24, rate: 0)[q % 8]; let s = DispatchTime.now().uptimeNanoseconds
                    Task { await actor.handleMIDIEvents([e]); let d = Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6; await MainActor.run { box.qfDelay.append(d) } }; q += 1
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            await MainActor.run { box.done = true }
        }
        let t0 = Date(); var worst = 0.0, jumps = 0, last = 0, states: [String] = [], rates = Set<String>()
        while !box.done {
            let t = Date().timeIntervalSince(t0), want = 480 + t * 24, h = e.currentFrame
            let pic = (e.currentPlayer?.currentTime().seconds ?? 0) * 24
            if t > 1.5 { worst = max(worst, abs(pic - want)); if h < last || h - last > 6 { jumps += 1 } }
            last = h; let st = "\(vm.mtcState)"; if states.last != st { states.append(st) }
            rates.insert(vm.incomingFrameRate.map { String(describing: $0) } ?? "-")
            try await nap(0.02)
        }
        _ = await sender.value; let d = box.qfDelay.sorted()
        qaLog("\(name): picture off by at most \(String(format: "%.1f", worst)) frames, playhead jumps \(jumps), states \(states), rates \(rates.sorted()), timecode handled \(d.count)/768, delay median \(Int(d.isEmpty ? -1 : d[d.count / 2])) ms, worst \(Int(d.last ?? -1)) ms")
        XCTAssertLessThan(worst, QALimit.floodedPictureFrames, name); XCTAssertEqual(jumps, 0, name)
        XCTAssertTrue(rates.isSubset(of: ["-", "24"]), "\(name): showed \(rates)")
        try await nap(3)
    }
    func testA_none() async throws { try await run("no flood", perSecond: 0) }
    func testB_2k() async throws { try await run("2,000 a second", perSecond: 2000) }
    func testC_14k() async throws { try await run("14,000 a second", perSecond: 14000) }
}

/// Timecode at 24, with one locate somewhere in it, sent as a DAW would.
///
/// Never from the main thread: MIDI does not arrive there, and any pause of the main
/// thread (macOS saving a snapshot of the window takes 130 ms) would stop the timecode
/// itself, which the app is right to treat as a dropout.
final class QARoll: @unchecked Sendable {
    @MainActor private(set) var done = false
    let start = Date()
    init(_ actor: MIDISyncActor, from frame: Int, quarterFrames: Int, locate: (at: Int, bytes: [UInt8])? = nil) {
        Task.detached { [self] in
            for q in 0..<quarterFrames {
                let wait = Double(q) / 96 - Date().timeIntervalSince(start)
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                await actor.handleMIDIEvents([QA7Race.qfs(frame + q / 8 * 2, fps: 24, rate: 0)[q % 8]])
                if let locate, q == locate.at { await actor.handleMIDIEvents([try! MIDIEvent.sysEx7(rawBytes: locate.bytes)]) }
            }
            await MainActor.run { done = true }
        }
    }
}

/// A locate marked 25 fps in the middle of a 24 fps session.
@MainActor
final class QA9Stray25: QABase {
    func testStray() async throws {
        _ = try await project(.fps24, reelAt: 0); let vm = v.midiSyncViewModel, a = v.midiSyncActor
        for (when, mid) in [("stopped", false), ("while rolling", true)] {
            func locate() async { await a.handleMIDIEvents([try! MIDIEvent.sysEx7(rawBytes: [0xF0, 0x7F, 0x7F, 0x01, 0x01, 0x21, 0, 20, 12, 0xF7])]) }
            if !mid { await locate(); try await nap(0.5)
                qaLog("25-marked locate, stopped: playhead \(e.currentFrame) (wanted about 491), readout \(vm.incomingFrameRate.map { String(describing: $0) } ?? "-")") }
            var rates: [String] = [], worst = 0.0, final = 99.0
            let roll = QARoll(a, from: 86400 + 492, quarterFrames: 576, locate: mid ? (288, [0xF0, 0x7F, 0x7F, 0x01, 0x01, 0x21, 0, 23, 12, 0xF7]) : nil)
            while !roll.done {
                try await nap(0.01); if roll.done { break }
                let r = vm.incomingFrameRate.map { String(describing: $0) } ?? "-"; if rates.last != r { rates.append(r) }
                let t = Date().timeIntervalSince(roll.start); if t > 1.5 { final = abs((e.currentPlayer?.currentTime().seconds ?? 0) * 24 - 492 - t * 24); worst = max(worst, final) }
            }
            qaLog("rolling at 24 after a 25-marked locate \(when): readout \(rates), picture off by at most \(String(format: "%.1f", worst)) frames")
            XCTAssertLessThan(final, QALimit.settledPictureFrames, "after a locate \(when)"); XCTAssertEqual(rates.last, "24", when)
            try await nap(2.5)
        }
    }
}

/// A locate to where the transport already is, while it rolls.
@MainActor
final class QA10MidRoll: QABase {
    func testMid() async throws {
        _ = try await project(.fps24, reelAt: 0); let a = v.midiSyncActor
        for (name, hr, off) in [("24-marked, same place", UInt8(0x01), 0), ("25-marked, same place", 0x21, 0), ("24-marked, 1 s back", 0x01, -1)] {
            var final = 99.0, bad = 0.0, worst = 0.0, seen = 0.0, stopped = 0.0
            let roll = QARoll(a, from: 86400 + 492, quarterFrames: 768, locate: (288, [0xF0, 0x7F, 0x7F, 0x01, 0x01, hr, 0, UInt8(23 + off), 12, 0xF7]))
            while !roll.done {
                try await nap(0.01); if roll.done { break }
                let t = Date().timeIntervalSince(roll.start); if t > 1.5 {
                    let err = abs((e.currentPlayer?.currentTime().seconds ?? 0) * 24 - 492 - t * 24); worst = max(worst, err); final = err
                    if err > 1 { bad += t - seen }; if e.currentPlayer?.rate == 0 { stopped += t - seen } }
                seen = t
            }
            qaLog("locate mid-roll, \(name): off by up to \(String(format: "%.1f", worst)) frames, wrong for \(String(format: "%.2f", bad)) s, picture stopped \(String(format: "%.2f", stopped)) s, at the end \(String(format: "%.1f", final)) frames")
            XCTAssertLessThan(final, QALimit.settledPictureFrames, name)
            XCTAssertLessThan(stopped, QALimit.locatePauseSeconds, name); XCTAssertLessThan(bad, QALimit.locateWrongSeconds, name)
            try await nap(2.5)
        }
    }
}
#endif
