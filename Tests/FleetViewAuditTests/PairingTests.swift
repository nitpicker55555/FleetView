import FleetViewAuth
import FleetViewClient
import Foundation

/// Pairing is the only thing between "on the same Wi-Fi" and "can type into every agent", so each
/// promise DeviceRegistry makes is pinned here.
final class PairingTests: FileTestCase {
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var file: URL { URL(fileURLWithPath: dir + "/devices.json") }

    private func registry() -> DeviceRegistry {
        DeviceRegistry(file: file, now: { [unowned self] in self.clock })
    }

    private func pairOnce(_ r: DeviceRegistry) -> (token: String, device: DeviceRegistry.Device) {
        let offer = r.newOffer()
        guard case .paired(let token, let device) = r.pair(code: offer.code, name: "Phone", model: "iPhone17,1") else {
            XCTFail("pairing with the offered code failed"); fatalError()
        }
        return (token, device)
    }

    // MARK: - Codes

    func testCodeShapeAndAlphabet() {
        let r = registry()
        for _ in 0..<50 {
            let code = r.newOffer().code
            XCTAssertEqual(code.count, PairingCode.length)
            XCTAssertTrue(code.allSatisfy { PairingCode.alphabet.contains($0) }, code)
        }
    }

    func testTheCodeIsAcceptedTypedLooselyAndOnlyOnce() {
        let r = registry()
        let code = r.newOffer().code
        // Read off the screen as shown, in lower case, with the dash.
        let typed = PairingCode.display(code).lowercased()
        guard case .paired = r.pair(code: typed, name: "a", model: "b") else { return XCTFail("not paired") }
        XCTAssertEqual(r.pair(code: code, name: "a", model: "b"), .refused(.noOffer, remaining: nil))
    }

    func testAnExpiredCodeIsRefused() {
        let r = registry()
        let code = r.newOffer().code
        clock += DeviceRegistry.codeLifetime + 1
        XCTAssertEqual(r.pair(code: code, name: "a", model: "b"), .refused(.expired, remaining: nil))
        XCTAssertNil(r.currentOffer)
    }

    func testWrongGuessesBurnTheCode() {
        let r = registry()
        let code = r.newOffer().code
        for left in stride(from: DeviceRegistry.maxAttempts - 1, through: 1, by: -1) {
            XCTAssertEqual(r.pair(code: "ZZZZZZZZ", name: "a", model: "b"), .refused(.wrongCode, remaining: left))
        }
        XCTAssertEqual(r.pair(code: "ZZZZZZZZ", name: "a", model: "b"), .refused(.exhausted, remaining: 0))
        // Even the right code is no good now: a guesser who used the tries up must not get a sixth.
        XCTAssertEqual(r.pair(code: code, name: "a", model: "b"), .refused(.exhausted, remaining: nil))
        XCTAssertNil(r.currentOffer)
    }

    func testANewOfferReplacesTheOld() {
        let r = registry()
        let first = r.newOffer().code
        _ = r.newOffer()
        if case .paired = r.pair(code: first, name: "a", model: "b") { XCTFail("an old code still paired") }
    }

    // MARK: - Tokens

    func testTheTokenAuthenticatesAndOnlyItsHashIsStored() throws {
        let r = registry()
        let (token, device) = pairOnce(r)
        XCTAssertTrue(token.hasPrefix(DeviceRegistry.tokenPrefix))
        XCTAssertEqual(r.authenticate(token: token)?.id, device.id)
        XCTAssertNil(r.authenticate(token: token + "x"))
        XCTAssertNil(r.authenticate(token: "fvd_nope"))
        let onDisk = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(onDisk.contains(token), "the token itself was written to devices.json")
        XCTAssertTrue(onDisk.contains(device.tokenHash))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testARevokedTokenIsRefusedAndStaysListed() {
        let r = registry()
        let (token, device) = pairOnce(r)
        XCTAssertTrue(r.revoke(id: device.id))
        XCTAssertNil(r.authenticate(token: token))
        XCTAssertNotNil(r.devices.first { $0.id == device.id }?.revoked)
        XCTAssertFalse(r.revoke(id: device.id), "revoking twice should report nothing to do")
    }

    func testDevicesSurviveARelaunch() {
        let (token, device) = pairOnce(registry())
        let again = registry()
        XCTAssertEqual(again.authenticate(token: token)?.id, device.id)
    }

    func testLastSeenIsCoarse() {
        let r = registry()
        let (token, _) = pairOnce(r)
        let paired = r.devices[0].lastSeen
        clock += 5
        _ = r.authenticate(token: token)
        XCTAssertEqual(r.devices[0].lastSeen, paired, "lastSeen moved within its resolution")
        clock += DeviceRegistry.lastSeenResolution
        _ = r.authenticate(token: token)
        XCTAssertEqual(r.devices[0].lastSeen, clock)
    }

    func testBearerHeaderParsing() {
        XCTAssertEqual(DeviceRegistry.bearer(fromHeader: "Bearer fvd_abc"), "fvd_abc")
        XCTAssertEqual(DeviceRegistry.bearer(fromHeader: "bearer   fvd_abc "), "fvd_abc")
        XCTAssertNil(DeviceRegistry.bearer(fromHeader: "Basic dXNlcg=="))
        XCTAssertNil(DeviceRegistry.bearer(fromHeader: "Bearer "))
        XCTAssertNil(DeviceRegistry.bearer(fromHeader: nil))
    }

    // MARK: - The file is never overwritten with less than it held

    func testAnUnreadableFileIsNeverWrittenOver() throws {
        let garbage = Data("{ this is not json".utf8)
        try garbage.write(to: file)
        let r = registry()
        XCTAssertTrue(r.readOnly)
        _ = pairOnce(r)                       // works in memory…
        XCTAssertEqual(try Data(contentsOf: file), garbage)   // …but the file is as it was
    }

    func testOneBadRowCostsOnlyThatRowAndBlocksSaving() throws {
        let (token, _) = pairOnce(registry())
        // A row from some future build with a field this one cannot read.
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var rows = json["devices"] as! [[String: Any]]
        rows.append(["id": "future", "created": 12345])     // created is not ISO-8601: undecodable
        json["devices"] = rows
        let written = try JSONSerialization.data(withJSONObject: json)
        try written.write(to: file)

        let r = registry()
        XCTAssertNotNil(r.authenticate(token: token), "the good row was lost with the bad one")
        XCTAssertTrue(r.readOnly)
        _ = pairOnce(r)
        XCTAssertEqual(try Data(contentsOf: file), written, "the undecodable row was saved away")
    }

    // MARK: - The QR link

    func testPairingLinkRoundTrips() {
        let link = PairingLink(machineId: "0123456789abcdef", name: "Studio Mac", host: "studio",
                               lan: "192.168.1.9", tailscale: "100.101.7.23", port: 8080, code: "abcd-efgh")
        XCTAssertEqual(link.code, "ABCDEFGH")
        XCTAssertEqual(PairingLink(url: link.url), link)
        XCTAssertTrue(link.url.absoluteString.hasPrefix("fleetview://pair?v=1&"))
    }

    func testPairingLinkRefusesWhatItCannotUse() {
        XCTAssertNil(PairingLink(url: URL(string: "https://pair?v=1&m=a&c=b&p=8080")!))
        XCTAssertNil(PairingLink(url: URL(string: "fleetview://pair?v=2&m=a&c=b&p=8080")!))
        XCTAssertNil(PairingLink(url: URL(string: "fleetview://pair?v=1&m=a&p=8080")!))      // no code
        XCTAssertNil(PairingLink(url: URL(string: "fleetview://pair?v=1&m=a&c=b&p=0")!))
        // A newer Mac's extra keys are ignored, not refused.
        XCTAssertNotNil(PairingLink(url: URL(string: "fleetview://pair?v=1&m=a&c=b&p=8080&x=1")!))
    }
}
