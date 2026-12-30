import XCTest
@testable import MpTracker

@objcMembers private final class AdjustSample: NSObject {
    let network = "facebook"
    let campaign = "Winter (1234567890)"
    let trackerToken = "example"
    let costType = "cpi"
    let costAmount = NSNumber(value:1.25)
    let costCurrency = "usd"
    let clickLabel = "mp_handoff=never-send"
    let jsonResponse: NSDictionary = ["creative_id":"654321", "deeplink":"music://handoff?appCode=A#mp_handoff=never-send"]
}

final class AdjustAttributionTests: XCTestCase {
    func testReadAndSeparateHandoff() {
        let object = AdjustSample()
        let fields = MpAdjustAttribution.parse(object)
        XCTAssertEqual(fields["campaign"],"Winter")
        XCTAssertEqual(fields["campaign_id"],"1234567890")
        XCTAssertEqual(fields["creative_id"],"654321")
        XCTAssertEqual(fields["cost_currency"],"USD")
        XCTAssertEqual(fields["cost_amount"],"1.25")
        XCTAssertNil(fields["click_label"])
        XCTAssertFalse(fields.values.contains(where: { $0.contains("never-send") }))
        let url = MpAdjustAttribution.link(object)!
        XCTAssertEqual(MpAdjustRoutes.automaticTarget(url, app:"A"),"music://handoff")
        XCTAssertNil(MpAdjustRoutes.automaticTarget(url, app:"B"))
        XCTAssertNil(MpAdjustRoutes.automaticTarget(URL(string:"https://other.example/?appCode=A")!, app:"A"))
        XCTAssertNil(MpAdjustAttribution.merge(["campaign":"Other"],fields))
    }
}
