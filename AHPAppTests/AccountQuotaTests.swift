import Foundation
import Testing
@testable import AHPApp

/// What a quota meter says on screen, and above all that a number the host
/// left out is never shown as one.
struct AccountQuotaTests {
    private func meter(_ json: String) throws -> QuotaMeter {
        try JSONDecoder().decode(QuotaMeter.self, from: Data(json.utf8))
    }

    @Test func aClaudeMeterIsRead() throws {
        let meter = try meter(#"""
        {"meterId":"five_hour","label":"five hour","window":"PT5H","usedPercent":41.9,"status":"ok",
         "resetsAt":"2026-01-01T05:00:00+00:00","_meta":{"ahp-py/observedAt":"2026-01-01T00:00:00.123456+00:00"}}
        """#)
        #expect(meter.title == "5-hour limit")
        #expect(meter.amount == "41% used")
        #expect(meter.level == .ok)
        #expect(meter.resetDate == Date(timeIntervalSince1970: 1_767_243_600))
        #expect(meter.observedDate != nil)
    }

    @Test func aMissingNumberIsNotZero() throws {
        let meter = try meter(#"{"meterId":"seven_day","status":"warning"}"#)
        #expect(meter.amount == nil)
        #expect(meter.usedFraction == nil)
        #expect(meter.level == .warning)
        #expect(meter.statusText == "Near limit")
    }

    @Test func whatTheAccountDoesNotHaveIsNotALimitReached() throws {
        let meter = try meter(#"""
        {"meterId":"overage","status":"unavailable","_meta":{"ahp-py/statusReason":"Not turned on for this account"}}
        """#)
        #expect(meter.title == "Extra usage")
        #expect(meter.statusText == "Not available")
        #expect(meter.level == .ok)
        #expect(meter.meta?.statusReason == "Not turned on for this account")
    }

    @Test func aCountIsAFractionOfItsLimit() throws {
        let used = try meter(#"{"meterId":"premium","label":"premium","used":3,"limit":12,"unit":"requests"}"#)
        #expect(used.title == "Premium")
        #expect(used.amount == "3 of 12 requests used")
        #expect(used.usedFraction == 0.25)
        let left = try meter(#"{"meterId":"credits","remaining":2,"limit":20,"unit":"credits"}"#)
        #expect(left.amount == "2 credits left")
        #expect(left.level == .warning)
        #expect(try meter(#"{"meterId":"x","used":1,"limit":0}"#).usedFraction == nil)
    }

    @Test func overTheLimitFillsTheBarAndNoMore() throws {
        let meter = try meter(#"{"meterId":"x","usedPercent":130}"#)
        #expect(meter.usedFraction == 1)
        #expect(meter.level == .exceeded)
    }

    @Test func aGatewaySourceNamesItsMachine() throws {
        let result = try JSONDecoder().decode(ListQuotaSourcesResult.self, from: Data(
            #"{"sources":[{"id":"ab","label":"claude","_meta":{"ahp-gateway/node":"studio"}},{"id":"cd"}]}"#.utf8
        ))
        #expect(result.sources.map(\.meta?.node) == ["studio", nil])
        #expect(result.incomplete == nil)
    }
}
