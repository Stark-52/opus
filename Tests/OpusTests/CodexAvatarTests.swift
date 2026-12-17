import AppKit
import XCTest
@testable import Opus

final class CodexAvatarTests: XCTestCase {
    func testOnlyWorkingAndWaitingMoveAndRespectReduceMotion() {
        for state in [PaneActivity.idle, .working, .needsInput, .done] {
            let start = CodexAvatar.pose(state, time: 0)
            XCTAssertEqual(start, CodexAvatar.pose(state, time: 0.2, reduceMotion: true))
            XCTAssertEqual(start != CodexAvatar.pose(state, time: 0.2), state == .working || state == .needsInput)
        }
    }

    func testActivityWinnerTracksTheCharacterEvenAtEqualPriority() {
        let winner = MenuBarAvatar.winner([(.working, false), (.needsInput, true), (.done, false)])
        XCTAssertEqual(winner.activity, .needsInput)
        XCTAssertTrue(winner.codex)
        XCTAssertFalse(MenuBarAvatar.winner([(.working, true), (.working, false)]).codex)
        XCTAssertFalse(MenuBarAvatar.winner([(.working, false), (.working, true)]).codex)
        XCTAssertTrue(MenuBarAvatar.winner([(.done, true), (.idle, false)]).codex)
        XCTAssertTrue(MenuBarAvatar.winner([(.idle, true)]).codex)
        XCTAssertFalse(MenuBarAvatar.winner([]).codex)
    }

    func testCodexHasItsOwnAccessibleLabelsAndNoClaudeUsage() {
        let strip = ChromeTabStrip(frame: .zero)
        strip.titles = ["Task", "Task"]
        strip.codexTabs = [true, false]
        strip.states = [.needsInput, .working]
        XCTAssertEqual(strip.accessibilityLabel(forTab: 0), "Task, Codex t'attend depuis moins d'une minute")
        XCTAssertTrue(strip.accessibilityLabel(forTab: 1)?.contains("Claude") == true)
        XCTAssertEqual(MenuBarAvatar.toolTip(.working, weekPercent: 99, codex: true), "Codex travaille")
        XCTAssertEqual(MenuBarAvatar.toolTip(.needsInput, waiting: 2, codex: true), "2 sessions t'attendent")
    }
}
