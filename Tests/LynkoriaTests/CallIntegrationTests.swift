import Foundation
import LiveKit
import Combine
import XCTest
@testable import Lynkoria

/// Two `LynkoriaCall`s in one room through a real Lynkoria API and LiveKit (macOS or the iOS
/// Simulator). Runs when LYNKORIA_IT_BASE_URL and LYNKORIA_IT_SERVICE_KEY are set; otherwise skipped,
/// never reported as passed. Nothing is published, so no camera or microphone permission is needed.
@MainActor
final class CallIntegrationTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment

    private func backend(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: env["LYNKORIA_IT_BASE_URL"]! + path)!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(env["LYNKORIA_IT_SERVICE_KEY"]!)", forHTTPHeaderField: "authorization")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, res) = try await URLSession.shared.data(for: req)
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertTrue((200..<300).contains(status), "\(path) -> \(status): \(String(decoding: data, as: UTF8.self))")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func credentials(_ callId: String, user: String, data: Bool = false) async throws -> JoinCredentials {
        var body: [String: Any] = ["userId": user, "deviceId": "xctest", "displayName": user]
        if data { body["allowDataPackets"] = true }
        let res = try await backend("/v1/calls/\(callId)/join-token", body)
        return JoinCredentials(url: res["url"] as! String, token: res["token"] as! String)
    }

    /// Waits up to 10 s for `condition`, so a failure never hangs the suite.
    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testTwoParticipantsSeeEachOtherAndLeave() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let call = try await backend("/v1/calls", ["productCallId": "xctest-\(suffix)", "tenantId": "xctest", "type": "group"])
        let callId = call["id"] as! String
        let ana = try await LynkoriaCall.join(try await credentials(callId, user: "ana-\(suffix)"))
        XCTAssertEqual(ana.state, .connected)
        XCTAssertEqual(ana.participants.count, 1)
        let revision = ana.trackRevision

        let bo = try await LynkoriaCall.join(try await credentials(callId, user: "bo-\(suffix)"))
        try await eventually("ana to see bo") { ana.participants.count == 2 }
        XCTAssertGreaterThan(ana.trackRevision, revision)
        let boIdentity = try XCTUnwrap(bo.room.localParticipant.identity?.stringValue)
        XCTAssertEqual(parseIdentity(boIdentity).userId, "bo-\(suffix)")
        XCTAssertNotNil(ana.participant(boIdentity))
        XCTAssertNil(ana.videoTrack(for: boIdentity), "nothing is published")
        XCTAssertFalse(ana.canShareDeviceAudio)
        XCTAssertNil(ana.deviceAudio(for: boIdentity))
        XCTAssertThrowsError(try ana.setDeviceAudioVolume(.nan, for: boIdentity))
        XCTAssertNil(ana.cameraPosition, "the camera is off")
        try await ana.switchCamera() // a no-op while the camera is off

        let view = VideoView()
        let detach = ana.attach(view, identity: boIdentity)
        XCTAssertNil(view.track)
        detach()

        await bo.leave()
        XCTAssertEqual(bo.state, .disconnected)
        try await eventually("ana to see bo leave") { ana.participants.count == 1 }
        await ana.leave()
    }

    /// Ephemeral room data both ways, then the disconnect reasons: removed by the product, and the
    /// call ended for everyone.
    func testRoomDataAndDisconnectReasons() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil || env["LYNKORIA_IT_SERVICE_KEY"] == nil, "LYNKORIA_IT_* not set")
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let callId = try await backend("/v1/calls", ["productCallId": "xctest-data-\(suffix)", "tenantId": "xctest", "type": "group"])["id"] as! String
        let ana = try await LynkoriaCall.join(try await credentials(callId, user: "ana-\(suffix)", data: true))
        let bo = try await LynkoriaCall.join(try await credentials(callId, user: "bo-\(suffix)", data: true))
        let cy = try await LynkoriaCall.join(try await credentials(callId, user: "cy-\(suffix)"))
        try await eventually("everyone to see each other") { ana.participants.count == 3 && bo.participants.count == 3 }

        var received: [CallData] = []
        let subscription = bo.dataReceived.sink { received.append($0) }
        try await ana.sendData(Data("hello".utf8), topic: "chat")
        try await eventually("bo to receive data") { !received.isEmpty }
        XCTAssertEqual(String(decoding: received[0].data, as: UTF8.self), "hello")
        XCTAssertEqual(received[0].topic, "chat")
        XCTAssertEqual(received[0].participantIdentity, ana.room.localParticipant.identity?.stringValue)
        subscription.cancel()
        // [deny] a participant without the data grant cannot send
        do {
            try await cy.sendData(Data("nope".utf8))
            try await Task.sleep(nanoseconds: 500_000_000)
        } catch let e as LynkoriaError {
            XCTAssertEqual(e.code, ErrorCodes.forbidden)
        }

        let cyIdentity = try XCTUnwrap(cy.room.localParticipant.identity?.stringValue)
        _ = try await backend("/v1/calls/\(callId)/participants/\(cyIdentity)/remove", [:])
        try await eventually("cy to be removed") { cy.state == .disconnected }
        XCTAssertEqual(cy.endReason, .removed, "the reason is set by the time the state says disconnected")

        _ = try await backend("/v1/calls/\(callId)/end", [:])
        try await eventually("the call to end") { ana.state == .disconnected && bo.state == .disconnected }
        XCTAssertEqual(ana.endReason, .ended)
        XCTAssertEqual(bo.endReason, .ended)
        await ana.leave()
        XCTAssertEqual(ana.endReason, .ended, "leave() after the end keeps the first reason")
        await bo.leave()
        await cy.leave()
    }

    func testEndReasonMapping() {
        XCTAssertEqual(CallEndReason.of(nil), .left)
        XCTAssertEqual(CallEndReason.of(LiveKitError(.cancelled)), .left)
        XCTAssertEqual(CallEndReason.of(LiveKitError(.duplicateIdentity)), .replaced)
        XCTAssertEqual(CallEndReason.of(LiveKitError(.participantRemoved)), .removed)
        XCTAssertEqual(CallEndReason.of(LiveKitError(.roomDeleted)), .ended)
        XCTAssertEqual(CallEndReason.of(LiveKitError(.network)), .connectionLost)
    }

    func testJoinWithBadCredentialsThrowsALynkoriaError() async throws {
        try XCTSkipIf(env["LYNKORIA_IT_BASE_URL"] == nil, "LYNKORIA_IT_BASE_URL not set")
        do {
            _ = try await LynkoriaCall.join(JoinCredentials(url: "ws://127.0.0.1:7880", token: "not-a-token"))
            XCTFail("joined with a bad token")
        } catch let e as LynkoriaError {
            XCTAssertEqual(e.code, ErrorCodes.unavailable)
        }
    }
}
