import Testing
@testable import homeclaw_cli

struct ConfigCommandTests {
    @Test func accessorySummaryShowsPendingDiscovery() {
        let summary = Config.accessorySummary([
            "homekit_ready": false, "total_accessories": 0, "filtered_accessories": 5,
        ])
        #expect(summary == "HomeKit discovery pending")
    }

    @Test func accessorySummaryShowsCountsForReadyAndOlderServers() {
        let counts = ["total_accessories": 8, "filtered_accessories": 5]
        var ready: [String: Any] = counts
        ready["homekit_ready"] = true
        #expect(Config.accessorySummary(ready) == "5 of 8 exposed")
        #expect(Config.accessorySummary(counts) == "5 of 8 exposed")
    }
}
