import XCTest
@testable import AmarWave

final class AmarWaveTests: XCTestCase {

    func testDefaultClusterPointsToAmarWave() {
        let config = AmarWaveConfiguration(cluster: "default")
        XCTAssertEqual(config.wsHost, "amarwave.com")
        XCTAssertEqual(config.wssPort, 443)
        XCTAssertEqual(config.resolvedApiHost, "amarwave.com")
    }

    func testListenersReceiveEventsUntilRemoved() {
        let channel = AmarWaveChannel(name: "chat")
        var got: [String] = []
        channel.bind(event: "message") { got.append($0 as? String ?? "") }
        channel.bindAll { event, _ in got.append(event) }

        channel.handleEvent("message", data: "hi")
        XCTAssertEqual(got, ["hi", "message"])

        channel.unbindAll()
        channel.handleEvent("message", data: "again")
        XCTAssertEqual(got.count, 2)
    }

    func testPublishWaitsForSubscription() {
        var sent: [String] = []
        let channel = AmarWaveChannel(name: "chat") { event, _, completion in
            sent.append(event)
            completion?(true)
        }

        channel.publish(event: "early")
        XCTAssertEqual(sent, [])

        channel.setSubscribed(true)
        channel.flushQueue()
        XCTAssertEqual(sent, ["early"])
    }
}
