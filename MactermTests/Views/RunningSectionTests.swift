import Foundation
@testable import Macterm
import Testing

struct RunningSectionTests {
    private static let runTimes: [Int: String] = [
        0: "<1m",
        59: "<1m",
        60: "1m",
        2519: "41m",
        4080: "1h 8m",
        7200: "2h",
        90000: "1d 1h",
    ]

    @Test(arguments: runTimes)
    func the_run_time_has_at_most_two_units(seconds: Int, expected: String) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let text = RunDuration.text(
            from: start,
            to: start.addingTimeInterval(TimeInterval(seconds)),
            locale: Locale(identifier: "en_US")
        )
        #expect(text == expected)
    }

    @Test
    func every_row_shows_until_the_section_takes_half_of_the_sidebar() {
        let row = RunningSectionMetrics.rowHeight
        #expect(RunningSectionMetrics.rowsHeight(count: 0, sidebarHeight: 1000) == 0)
        #expect(RunningSectionMetrics.rowsHeight(count: 12, sidebarHeight: 1000) == 12 * row)
        let capped = RunningSectionMetrics.rowsHeight(count: 40, sidebarHeight: 1000)
        #expect(capped + RunningSectionMetrics.headerHeight + RunningSectionMetrics.footerHeight <= 500)
        // Half a row at the end says that there are more.
        #expect((capped / row).truncatingRemainder(dividingBy: 1) == 0.5)
        // A sidebar that is not measured yet, or that is very short.
        #expect(RunningSectionMetrics.rowsHeight(count: 3, sidebarHeight: 0) == 1.5 * row)
    }
}
