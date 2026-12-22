import XCTest
@testable import HomeClaw

@MainActor
final class SerialNumberReaderTests: XCTestCase {
    private var attempts: [UUID] = []
    private var running = 0
    private var mostRunning = 0

    private func item(_ id: UUID, succeeds: Bool = true) -> SerialNumberReader.Item {
        .init(id: id) { [self] in
            attempts.append(id)
            running += 1
            mostRunning = max(mostRunning, running)
            try? await Task.sleep(for: .milliseconds(5))
            running -= 1
            return succeeds
        }
    }

    func testReadsEachOnceInOrderAndSixAtATime() async {
        let reader = SerialNumberReader()
        let ids = (0..<14).map { _ in UUID() }
        var updates: [Int] = []
        await reader.read(ids.map { item($0) }) { updates.append(reader.readIDs.count) }
        XCTAssertEqual(updates, [6, 12, 14], "Found accessories must not wait for the whole home")
        XCTAssertEqual(Set(attempts.prefix(6)), Set(ids.prefix(6)))
        XCTAssertEqual(mostRunning, 6)

        await reader.read(ids.map { item($0) }) { XCTFail("Nothing new") }
        XCTAssertEqual(attempts.count, 14)
    }

    func testFailedReadIsTriedAgainLaterOnly() async {
        let reader = SerialNumberReader()
        let id = UUID()
        let start = SuspendingClock.now
        await reader.read([item(id, succeeds: false)], now: start) { XCTFail("Nothing was read") }
        XCTAssertEqual(reader.readIDs, [])
        await reader.read([item(id)], now: start + .seconds(59)) { XCTFail("Too early") }
        XCTAssertEqual(attempts, [id])
        var updates = 0
        await reader.read([item(id)], now: start + .seconds(60)) { updates += 1 }
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(reader.readIDs, [id])
    }

    func testSecondCallDoesNotReadWhileTheFirstRuns() async {
        let reader = SerialNumberReader()
        let first = Task { await reader.read([item(UUID())]) {} }
        while attempts.isEmpty { await Task.yield() }
        await reader.read([item(UUID())]) { XCTFail("The first call still runs") }
        await first.value
        XCTAssertEqual(attempts.count, 1)
    }
}
