import Foundation
import Testing

@testable import MideaKit

/// How many connections a fake device saw open and close during setup.
private actor CheckLog {
  private(set) var opens = 0
  private(set) var closes = 0

  func opened() {
    opens += 1
  }

  func closed() {
    closes += 1
  }
}

@Suite struct SetupTests {
  private let device = DiscoveredDevice(
    id: 1, ip: "10.0.0.7", port: 6444, version: 3, name: "ac", serialNumber: nil)

  private func failure(_ error: any Error) -> Result<DeviceCredentials, SetupFailure> {
    .failure(SetupFailure(device: device, error: error))
  }

  /// One device set up is a success, whatever happened to the others.
  @Test func returnsCredentialsDespiteOtherFailures() throws {
    let credentials = DeviceCredentials(
      name: "ac", id: 2, ip: "10.0.0.8", port: 6444, version: 2, token: [], key: [],
      serialNumber: nil)

    let results = try Setup.collect([.success(credentials), failure(TimeoutError())])

    #expect(results.map(\.id) == [2])
  }

  /// A device outside the account is reported as such, with every device's reason.
  @Test func reportsNotInAccount() {
    #expect {
      try Setup.collect([
        failure(TimeoutError()), failure(CloudError.notDeviceOwner(message: "no")),
      ])
    } throws: { error in
      guard case SetupError.notInAccount(let failures) = error else { return false }
      return failures.count == 2
    }
  }

  /// Without an ownership problem, the failures come back for the app to show.
  @Test func reportsEachFailure() {
    #expect {
      try Setup.collect([failure(HandshakeError.rejected)])
    } throws: { error in
      guard case SetupError.noCredentialsObtained(let failures) = error,
        case HandshakeError.rejected = failures[0].error
      else { return false }
      return failures[0].device.id == 1
    }
  }

  /// A version-3 device can't get a key without a cloud session.
  @Test func versionThreeNeedsASession() async {
    await #expect {
      try await Setup.credentials(for: device, session: nil)
    } throws: { error in
      if case SetupError.accountRequired = error { true } else { false }
    }
  }

  /// A rejected pair yields to a cloud error, since the other pair never got checked.
  @Test func cloudErrorBeatsRejection() {
    let error = Setup.credentialsError(
      check: nil, cloud: CloudError.invalidResponse("bad"), keyRejected: true)
    #expect({ if case CloudError.invalidResponse = error { true } else { false } }())
  }

  /// A rejected pair beats "not the owner", since the cloud returned that pair.
  @Test func rejectionBeatsNotOwner() {
    let error = Setup.credentialsError(
      check: nil, cloud: CloudError.notDeviceOwner(message: "no"),
      keyRejected: true)
    #expect({ if case HandshakeError.rejected = error { true } else { false } }())
  }

  /// With both fetches failed, any other cloud error beats a missing key.
  @Test func otherCloudErrorBeatsKeyNotFound() {
    let error = Setup.moreTelling(
      CloudError.api(code: 1, message: "down"), than: CloudError.keyNotFound(udpid: "00"))
    #expect({ if case CloudError.api = error { true } else { false } }())
  }

  /// With both fetches failed, not being the owner beats any other cloud error.
  @Test func notOwnerBeatsOtherCloudError() {
    let error = Setup.moreTelling(
      CloudError.api(code: 1, message: "down"), than: CloudError.notDeviceOwner(message: "no"))
    #expect({ if case CloudError.notDeviceOwner = error { true } else { false } }())
  }

  /// A rejected pair beats "no key", since the cloud returned that pair.
  @Test func rejectionBeatsKeyNotFound() {
    let error = Setup.credentialsError(
      check: nil, cloud: CloudError.keyNotFound(udpid: "00"), keyRejected: true)
    #expect({ if case HandshakeError.rejected = error { true } else { false } }())
  }

  /// A rejected pair yields to a timed-out check of the other pair.
  @Test func checkErrorBeatsRejection() {
    let error = Setup.credentialsError(
      check: TimeoutError(), cloud: nil, keyRejected: true)
    #expect(error is TimeoutError)
  }

  /// A failed check of a returned pair says more than a fetch that failed.
  @Test func checkErrorBeatsCloudError() {
    let error = Setup.credentialsError(
      check: TimeoutError(), cloud: CloudError.notDeviceOwner(message: "no"), keyRejected: false)
    #expect(error is TimeoutError)
  }

  /// With every returned pair rejected and no fetch failing, the rejection stands.
  @Test func rejectionWhenEveryPairRejected() {
    let error = Setup.credentialsError(check: nil, cloud: nil, keyRejected: true)
    #expect({ if case HandshakeError.rejected = error { true } else { false } }())
  }

  private func discovered(_ device: FakeDevice, version: Int) -> DiscoveredDevice {
    DiscoveredDevice(
      id: 1, ip: "127.0.0.1", port: device.port, version: version, name: "ac",
      serialNumber: nil)
  }

  /// Cancelling a run throws that, not a setup error listing the devices it cut short
  /// or the credentials of the `finished` devices alone.
  @Test(.timeLimit(.minutes(1)), arguments: [0, 1])
  func cancelledRunThrows(finished: Int) async throws {
    let log = CheckLog()
    let answering = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(deviceId: 1, command: ClientTests.stateResponse)
      try await connection.send(Data(reply))
      _ = try? await connection.receive(atLeast: 1, atMost: 65536)
      await log.closed()
    }
    defer { answering.stop() }
    let silent = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      await log.opened()
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
    }
    defer { silent.stop() }

    let devices = (finished == 0 ? [silent] : [answering, silent]).map {
      discovered($0, version: 2)
    }
    let running = Task { try await Setup.run(devices: devices) }
    while true {
      if await log.closes == finished, await log.opens == 1 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    running.cancel()
    let result = await running.result

    #expect(throws: CancellationError.self) { try result.get() }
  }
}
