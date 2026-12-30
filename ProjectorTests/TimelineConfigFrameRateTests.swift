//
//  TimelineConfigFrameRateTests.swift
//  ProjectorTests
//
//  Tests for re-expressing a timeline at another frame rate.
//
//  A 25 fps reel imported into a fresh project landed 2:23:15 early. The
//  timeline adopted the reel's rate by carrying its bounds across as frame
//  counts, so the default start - 86160 frames, 00:59:50:00 at 24 fps - became
//  00:57:26:10 when those same frames were counted at 25. Every timecode the
//  timeline reported was then wrong by that difference, for the whole reel.
//

import XCTest
import SwiftTimecodeCore
@testable import Projector

final class TimelineConfigFrameRateTests: XCTestCase {

    // MARK: - Bounds survive the rate change

    /// The regression: the start of the timeline keeps its clock, not its count.
    func testDefaultStartKeepsItsTimecodeAt25() {
        var config = TimelineConfig.default
        XCTAssertEqual(config.startTimecode.stringValue(), "00:59:50:00")

        config.setFrameRate(.fps25)

        XCTAssertEqual(config.frameRate, .fps25)
        XCTAssertEqual(config.startTimecode.stringValue(), "00:59:50:00")
        XCTAssertEqual(config.endTimecode.stringValue(), "02:59:50:00")
    }

    /// Frame counts are expected to change - that is the point.
    func testFrameCountIsRecountedAtTheNewRate() {
        var config = TimelineConfig.default
        XCTAssertEqual(config.startTimecode.frameCount.wholeFrames, 3590 * 24)

        config.setFrameRate(.fps25)

        XCTAssertEqual(config.startTimecode.frameCount.wholeFrames, 3590 * 25)
    }

    /// Every rate the timeline offers, in both directions, keeps the clock.
    func testBoundsSurviveEveryRate() {
        let rates: [TimecodeFrameRate] = [.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps48, .fps50, .fps60]

        for rate in rates {
            var config = TimelineConfig.default
            config.setFrameRate(rate)
            XCTAssertEqual(
                config.startTimecode.stringValue(),
                "00:59:50:00",
                "start moved when changing to \(rate.stringValueVerbose)"
            )

            config.setFrameRate(.fps24)
            XCTAssertEqual(
                config.startTimecode.stringValue(),
                "00:59:50:00",
                "start moved coming back from \(rate.stringValueVerbose)"
            )
        }
    }

    /// A frames field with nowhere to go at the slower rate rolls into the next
    /// second - under a frame of real time, and only for a bound sitting on the
    /// last frame of a second.
    func testFramesFieldRollsOverGoingToASlowerRate() {
        var config = TimelineConfig(
            startTimecode: Timecode(.components(h: 0, m: 59, s: 50, f: 24), at: .fps25, by: .clamping),
            endTimecode: Timecode(.components(h: 2, m: 59, s: 50, f: 0), at: .fps25, by: .clamping),
            frameRate: .fps25
        )

        config.setFrameRate(.fps24)

        XCTAssertEqual(config.startTimecode.stringValue(), "00:59:51:00")
    }

    /// Changing to the rate already in force does nothing.
    func testSameRateIsANoOp() {
        var config = TimelineConfig.default
        let before = config
        config.setFrameRate(.fps24)
        XCTAssertEqual(config, before)
    }

    // MARK: - What the reel is then addressed against

    /// A reel at 00:59:52:00 lands 50 frames into a 25 fps timeline starting
    /// at 00:59:50:00 - the two seconds between them, counted at 25.
    ///
    /// The frame-count conversion put it at 48 frames past a start that had
    /// itself slipped to 00:57:26:10, reading 00:57:28:08.
    func testReelPlacementAgainstTheRetimedStart() {
        var config = TimelineConfig.default
        config.setFrameRate(.fps25)

        let reelStart = Timecode(.components(h: 0, m: 59, s: 52, f: 0), at: .fps25, by: .clamping)
        let placement = config.frame(for: reelStart)

        XCTAssertEqual(placement, 50)
        XCTAssertEqual(config.timecode(at: placement).stringValue(), "00:59:52:00")
    }

    // MARK: - Timecode at another rate

    private func timecode(_ string: String, at rate: TimecodeFrameRate) throws -> Timecode {
        try Timecode(.string(string), at: rate)
    }

    /// The same clock address at another rate is the same place on the timeline.
    /// 01:00:00:00 at 25 fps in the default 24 fps project was frame 3840.
    func testTimecodeAt25IsPlacedByClockAddressInA24Project() throws {
        let config = TimelineConfig.default
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:00", at: .fps25)), 240)
    }

    /// Frames are scaled by the ratio of the nominal counts, rounded down.
    func testFramesAreScaledByTheRatioOfNominalCounts() throws {
        let config = TimelineConfig.default
        XCTAssertEqual(config.frame(for: try timecode("00:59:50:25", at: .fps30)), 20)  // 25 * 24 / 30
        XCTAssertEqual(config.frame(for: try timecode("00:59:50:24", at: .fps25)), 23)  // 24 * 24 / 25, down
    }

    func testDoublingProjectsKeepTheClockAddress() throws {
        var config = TimelineConfig.default
        config.setFrameRate(.fps48)
        // One hour in is 3600 * 48 frames from 00:00:00:00; the start is at 59:50.
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:00", at: .fps24)), 10 * 48)
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:12", at: .fps24)), 10 * 48 + 24)

        config.setFrameRate(.fps60)
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:00", at: .fps30)), 10 * 60)
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:15", at: .fps30)), 10 * 60 + 30)
    }

    /// 23.976 and 24, 29.97 and 30, count the same frames to a second.
    func testRatesWithTheSameNominalCountKeepTheFrameNumber() throws {
        var config = TimelineConfig.default
        config.setFrameRate(.fps23_976)
        XCTAssertEqual(config.frame(for: try timecode("01:00:00:07", at: .fps24)), 240 + 7)

        config.setFrameRate(.fps30)
        XCTAssertEqual(config.frame(for: try timecode("01:00:00;07", at: .fps29_97d)), 300 + 7)
    }

    /// A drop-frame project has no frames 00 and 01 at the top of most minutes.
    func testResultIsClampedToAValidFrameOnADropFrameTimeline() throws {
        var config = TimelineConfig.default
        config.setFrameRate(.fps29_97d)
        // 01:01:00:00 at 24 fps, the first second of minute 1, names no valid frame at 29.97d.
        let frame = config.frame(for: try timecode("01:01:00:00", at: .fps24))
        XCTAssertEqual(config.timecode(at: frame).stringValue(), "01:01:00;02")
    }

    func testSameRateIsUnchanged() throws {
        let config = TimelineConfig.default
        let tc = try timecode("01:00:00:12", at: .fps24)
        XCTAssertEqual(config.frame(for: tc), tc.frameCount.wholeFrames - config.startTimecode.frameCount.wholeFrames)
    }

    /// Outside the timeline is still outside, in the right direction.
    func testOutOfRangeTimecodeStaysNegativeOrPastTheEnd() throws {
        let config = TimelineConfig.default
        XCTAssertLessThan(config.frame(for: try timecode("00:10:00:00", at: .fps25)), 0)
        XCTAssertGreaterThanOrEqual(config.frame(for: try timecode("05:00:00:00", at: .fps25)), config.durationFrames)
    }
}
