import XCTest
import TelegramPresentationData
@testable import SettingsUI

/// The Server screen's list asserts its rows strictly ascending (`ItemListControllerNode`), and a debug build
/// crashed opening it on a server not ours: the share rows it shows there took the change row's place (#309).
/// The rows below are every one the screen can show, in the order `serverSettingsEntries` puts them; a server
/// shows a subsequence of them, so all of them ascending is every server's list ascending.
final class ServerSettingsEntriesTests: XCTestCase {
    func testEveryRowComesAfterTheOneAboveIt() {
        let theme = defaultPresentationTheme
        let rows: [ServerSettingsEntry] = [
            .current(theme, ""),
            .codeInfo(theme, ""),
            .share(theme, ""),
            .shareInfo(theme, ""),
            .change(theme, ""),
            .changeInfo(theme, ""),
            .sendLogs(theme, ""),
            .sendLogsInfo(theme, ""),
            .sourceCode(theme, ""),
            .sourceCodeInfo(theme, ""),
        ]
        for (earlier, later) in zip(rows, rows.dropFirst()) {
            XCTAssertTrue(earlier < later, "row \(earlier.stableId) is shown above row \(later.stableId) but does not sort before it")
        }
    }
}
