import XCTest
@testable import AmarWave

final class AmarWaveTests: XCTestCase {

    func testDefaultClusterPointsToAmarWave() {
        let config = AmarWaveConfiguration(cluster: "default")
        XCTAssertEqual(config.wsHost, "amarwave.com")
        XCTAssertEqual(config.wssPort, 443)
        XCTAssertEqual(config.resolvedApiHost, "amarwave.com")
    }

    func testTLSIsOnByDefaultForTheCloud() {
        XCTAssertTrue(AmarWaveConfiguration().useTLS)
        XCTAssertTrue(AmarWaveConfiguration(cluster: "default").useTLS)
        XCTAssertTrue(AmarWaveConfiguration(wsHost: "realtime.example.com").useTLS)
    }

    func testTLSIsOffByDefaultForALocalServer() {
        XCTAssertFalse(AmarWaveConfiguration(cluster: "local").useTLS)
        XCTAssertFalse(AmarWaveConfiguration(wsHost: "localhost", wsPort: 3001).useTLS)
        XCTAssertFalse(AmarWaveConfiguration(wsHost: "127.0.0.1", wsPort: 3001).useTLS)
    }

    func testLocalNetworkAddressesAreLocal() {
        for host in ["localhost", "app.localhost", "127.0.0.1", "127.8.8.8", "::1", "10.0.2.2", "192.168.1.5", "172.16.0.9", "172.31.255.1"] {
            XCTAssertFalse(AmarWaveConfiguration(wsHost: host).useTLS, host)
        }
        for host in ["realtime.example.com", "172.15.0.1", "172.32.0.1", "11.0.0.1", "192.169.1.1", "10.example.com", "localhost.example.com", "10.0.0.1.example.com"] {
            XCTAssertTrue(AmarWaveConfiguration(wsHost: host).useTLS, host)
        }
        XCTAssertFalse(AmarWaveConfiguration(wsHost: "realtime.example.com", useTLS: false).useTLS)
        XCTAssertTrue(AmarWaveConfiguration(wsHost: "192.168.1.5", useTLS: true).useTLS)
    }

    func testAnExplicitUseTLSAlwaysWins() {
        XCTAssertFalse(AmarWaveConfiguration(cluster: "default", useTLS: false).useTLS)
        XCTAssertTrue(AmarWaveConfiguration(cluster: "local", useTLS: true).useTLS)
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

    func testPresenceChannelKeepsMemberList() {
        let channel = AmarWavePresenceChannel(name: "presence-room")
        var log: [String] = []
        channel.bind(event: "member_added") { _ in log.append("+\(channel.memberCount)") }
        channel.bind(event: "member_removed") { _ in log.append("-\(channel.memberCount)") }

        channel.setMe(channelData: #"{"user_id":7,"user_info":{"name":"Me"}}"#)
        channel.handleEvent("subscribed", data: ["presence": ["count": 1, "ids": ["7"], "hash": ["7": NSNull()]]])
        XCTAssertEqual(channel.me?["user_id"] as? String, "7")
        XCTAssertNotNil(channel.members["7"])

        let ali: [String: Any] = ["user_id": "ali", "user_info": ["name": "Ali"]]
        channel.handleEvent("amarwave_internal:member_added", data: ali)
        XCTAssertEqual(channel.members["ali"]?["name"] as? String, "Ali")
        channel.handleEvent("amarwave_internal:member_removed", data: ["user_id": "ali"])
        XCTAssertEqual(log, ["+2", "-1"])
    }

    func testClientEventsNeedPrivateOrPresenceSubscription() {
        var sent: [String] = []
        func make(_ name: String) -> AmarWaveChannel {
            AmarWaveChannel(name: name, clientEvent: { event, _ in sent.append(event); return true })
        }
        let channel = make("private-room")
        XCTAssertFalse(channel.sendClientEvent(event: "typing"))
        channel.setSubscribed(true)
        XCTAssertTrue(channel.sendClientEvent(event: "typing", data: ["on": true]))
        XCTAssertTrue(channel.sendClientEvent(event: "client-stop"))
        XCTAssertEqual(sent, ["client-typing", "client-stop"])

        let publicChannel = make("chat")
        publicChannel.setSubscribed(true)
        XCTAssertFalse(publicChannel.sendClientEvent(event: "typing"))
    }
}
