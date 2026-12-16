import Foundation
import Testing
@testable import HomeClawFreshness

@Suite("Targeted lock observations")
struct LockStateReadTests {
    private func payload(succeeded: Bool) throws -> [String: Any] {
        let id = UUID()
        var report = AccessoryReadReport()
        report.record(characteristicID: id, attestation: .completed(succeeded: succeeded, at: Date(timeIntervalSince1970: 123)))
        let current = report.attesting(["name": "lock_current_state", "value": "locked"], characteristicID: id)
        return try LockStateRead.payload(detail: [
            "state": ["lock_current_state": "unlocked"],
            "services": [
                ["id": "selected", "characteristics": [current, ["name": "lock_target_state", "value": "locked"]]],
                ["id": "other", "characteristics": [["name": "lock_current_state", "value": "unlocked"]]],
            ],
        ], serviceID: "selected", report: report)
    }

    @Test func serviceIsolationAndLastKnownTarget() throws {
        let result = try payload(succeeded: true)
        let services = try #require(result["services"] as? [[String: Any]])
        #expect(services.count == 1)
        #expect(services[0]["id"] as? String == "selected")
        #expect(result["state"] == nil)
        #expect(result["read_attempted"] as? Int == 1)
        #expect(result["refreshed"] as? Bool == true)
        let rows = try #require(services[0]["characteristics"] as? [[String: Any]])
        #expect(rows[0]["value_source"] as? String == "live_read")
        let read = try #require(rows[0]["read"] as? [String: Any])
        #expect(read["observed_at"] as? String == "1970-01-01T00:02:03.000Z")
        #expect(rows[1]["value_source"] as? String == "last_known")
        #expect(rows[1]["read"] == nil)
    }

    @Test func failedReadNeverFresh() throws {
        let result = try payload(succeeded: false)
        #expect(result["refreshed"] as? Bool == false)
        #expect(result["read_succeeded"] as? Int == 0)
        let services = try #require(result["services"] as? [[String: Any]])
        let rows = try #require(services[0]["characteristics"] as? [[String: Any]])
        let read = try #require(rows[0]["read"] as? [String: Any])
        #expect(read["succeeded"] as? Bool == false)
        #expect(read["observed_at"] == nil)
        #expect(rows.allSatisfy { $0["value_source"] as? String == "last_known" })
    }

    @Test func missingAndAmbiguousSelection() throws {
        #expect(throws: LockStateRead.SelectionError.self) { try LockStateRead.unique([Int](), kind: "lock service") }
        #expect(throws: LockStateRead.SelectionError.self) { try LockStateRead.unique([1, 2], kind: "current lock state") }
        #expect(try LockStateRead.unique([1], kind: "lock service") == 1)
        for ids in [[String](), ["selected", "selected"], ["other"]] {
            #expect(throws: LockStateRead.SelectionError.self) {
                try LockStateRead.payload(detail: ["services": ids.map { ["id": $0] }], serviceID: "selected", report: AccessoryReadReport())
            }
        }
    }

    @Test func serviceSelectionRejectsWrongTypeAndNeverFallsBack() throws {
        struct Service { let id: UUID; let lock: Bool }
        let selected = UUID(), other = UUID()
        func select(_ services: [Service]) throws -> Service {
            try LockStateRead.service(in: services, id: selected, identifier: { $0.id }, isLock: { $0.lock })
        }
        #expect(try select([Service(id: selected, lock: true), Service(id: other, lock: true)]).id == selected)
        for services in [
            [], [Service(id: other, lock: true)],
            [Service(id: selected, lock: false), Service(id: other, lock: true)],
            [Service(id: selected, lock: true), Service(id: selected, lock: true)],
        ] {
            #expect(throws: LockStateRead.SelectionError.self) { try select(services) }
        }
    }

    @Test @MainActor func stalledReadHasBoundAndLateSuccessStaysFailed() async throws {
        try await confirmation("only the timeout completes the read") { timeoutFired in
            var callback: (@Sendable (Bool) -> Void)?
            let start = ContinuousClock.now
            let result = await BoundedCharacteristicRead.run(timeout: 0.02, onTimeout: { timeoutFired() }) {
                callback = $0
            }
            #expect(start.duration(to: .now) < .seconds(1))
            // A callback accepted after timeout would resume the checked
            // continuation a second time and fail the test.
            let complete = try #require(callback)
            complete(true)
            #expect(result.succeeded == false)
            #expect(result.observedAt == nil)
        }
        #expect(LockStateRead.timeout == 6)
    }

    @Test @MainActor func completionRetainsObservationTime() async {
        let before = Date()
        let result = await BoundedCharacteristicRead.run(timeout: 1) { completion in completion(true) }
        #expect(result.succeeded)
        #expect(result.observedAt.map { $0 >= before && $0 <= Date() } == true)
        let failed = await BoundedCharacteristicRead.run(timeout: 1) { completion in completion(false) }
        #expect(!failed.succeeded)
        #expect(failed.observedAt == nil)
    }
}
