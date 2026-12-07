import Foundation
import XCTest
@testable import PhoneClawActivityContract

final class LiveLaunchRoutingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = LiveLaunchRequestStore.consumeLiveLandLaunchRequest()
        _ = LiveLaunchRequestStore.consumeVoiceLaunchRequest()
    }

    override func tearDown() {
        _ = LiveLaunchRequestStore.consumeLiveLandLaunchRequest()
        _ = LiveLaunchRequestStore.consumeVoiceLaunchRequest()
        super.tearDown()
    }

    func testCanonicalURLsRoundTrip() {
        XCTAssertEqual(LiveLaunchRoute.parse(LiveLaunchRoute.liveLandURL), .liveLand)
        XCTAssertEqual(LiveLaunchRoute.parse(LiveLaunchRoute.voiceURL), .voice)
    }

    func testParseHandlesCaseInsensitivityHostAndPathForms() throws {
        XCTAssertEqual(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "PHONECLAW://LIVELAND"))), .liveLand)
        XCTAssertEqual(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw:///liveland/"))), .liveLand)
        XCTAssertEqual(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw://LIVE?mode=voice&source=widget"))), .voice)
        XCTAssertEqual(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw:///live"))), .voice)
    }

    func testParseRejectsInvalidSchemeOrUnknownRoutes() throws {
        XCTAssertNil(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "https://liveland"))))
        XCTAssertNil(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "http://live?mode=voice"))))
        XCTAssertNil(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw://settings"))))
        XCTAssertNil(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw:///unknown"))))
        XCTAssertNil(LiveLaunchRoute.parse(try XCTUnwrap(URL(string: "phoneclaw://"))))
    }

    func testLaunchRequestStoreIsOneShotAndChannelsAreIndependent() {
        XCTAssertFalse(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())
        XCTAssertFalse(LiveLaunchRequestStore.consumeVoiceLaunchRequest())

        LiveLaunchRequestStore.requestLiveLandLaunch()
        XCTAssertFalse(LiveLaunchRequestStore.consumeVoiceLaunchRequest())
        XCTAssertTrue(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())
        XCTAssertFalse(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())

        LiveLaunchRequestStore.requestVoiceLaunch()
        XCTAssertFalse(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())
        XCTAssertTrue(LiveLaunchRequestStore.consumeVoiceLaunchRequest())
        XCTAssertFalse(LiveLaunchRequestStore.consumeVoiceLaunchRequest())
    }
}
