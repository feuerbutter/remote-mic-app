import XCTest
@testable import ControlCore

final class ForegroundAppDictationTests: XCTestCase {
    func testClaudeStartLabelsExcludeConversationAndBusyControls() {
        for title in ["Dictate", "Start dictation", "Press and hold to record"] {
            XCTAssertTrue(ForegroundAppDictation.claudeStart.contains(title.lowercased()))
        }
        for title in ["Talk to Claude", "Stop dictation", "Finishing dictation…", "Send"] {
            XCTAssertFalse(ForegroundAppDictation.claudeStart.contains(title.lowercased()))
        }
    }

    func testClaudeProjectPanesFollowFocusEvenWhenOnlyOtherPaneIsIdle() {
        let left = CGRect(x: 100, y: 600, width: 600, height: 28)
        let right = CGRect(x: 800, y: 600, width: 500, height: 28)
        let buttons = [CGRect(x: 1200, y: 597, width: 35, height: 35),
                       CGRect(x: 600, y: 597, width: 35, height: 35)]
        let select = ForegroundAppDictation.claudeButtonIndex
        XCTAssertEqual(select(buttons, left), 1)
        XCTAssertEqual(select(buttons, right), 0)
        XCTAssertNil(select(buttons, nil))
        XCTAssertNil(select([buttons[0]], left))
        XCTAssertNil(select([], right))
        XCTAssertEqual(select([buttons[0]], nil), 0)
    }
}
