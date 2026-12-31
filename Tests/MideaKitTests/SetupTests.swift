import Foundation
import Testing

@testable import MideaKit

/// The connections a fake device saw during setup.
private actor CheckLog {
  /// The first byte of the token each connection sent.
  private(set) var tokens: [UInt8] = []
  private(set) var closes = 0
  /// Whether a connection opened before every earlier one had closed.
  private(set) var overlapped = false

  func opened(tokenByte: UInt8) {
    if closes < tokens.count { overlapped = true }
    tokens.append(tokenByte)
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

  private static let firstPair: Setup.KeyPair = (
    [UInt8](repeating: 1, count: 64), [UInt8](repeating: 1, count: 32)
  )
  private static let secondPair: Setup.KeyPair = (
    [UInt8](repeating: 2, count: 64), [UInt8](repeating: 2, count: 32)
  )

  /// A version-3 device that accepts only `secondPair`.
  private func startDevice(log: CheckLog) async throws -> FakeDevice {
    try await FakeDevice.start { connection in
      let request = try await connection.receive(atLeast: 72, atMost: 65536).content
      await log.opened(tokenByte: request[8])
      if Array(request[8..<72]) == Self.secondPair.token {
        let key = Self.secondPair.key
        try await connection.send(Data(try ClientTests.handshakeReply(key: key)))
        while try await !connection.receive(atLeast: 1, atMost: 65536).metadata.endOfStream {
          try await connection.send(Data(try ClientTests.encryptedStateReply(key: key)))
        }
      } else {
        try await connection.send(
          Data([0x83, 0x70, 0x00, 0x02, 0x20, 0x0F, 0x00, 0x00, 0x00, 0x00]))
        _ = try? await connection.receive(atLeast: 1, atMost: 65536)
      }
      await log.closed()
    }
  }

  private func discovered(_ device: FakeDevice, version: Int) -> DiscoveredDevice {
    DiscoveredDevice(
      id: 1, ip: "127.0.0.1", port: device.port, version: version, name: "ac",
      serialNumber: nil)
  }

  private func checkPairs(
    on device: FakeDevice, reconnectDelay: TimeInterval
  ) async throws -> DeviceCredentials {
    try await Setup.acceptedCredentials(
      for: discovered(device, version: 3), reconnectDelay: reconnectDelay
    ) { bigEndian in
      bigEndian ? Self.secondPair : Self.firstPair
    }
  }

  /// The second key is checked after the first key's connection closes and the delay passes.
  @Test(.timeLimit(.minutes(1))) func secondKeyWaitsForDelay() async throws {
    let log = CheckLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let start = ContinuousClock.now
    let credentials = try await checkPairs(on: device, reconnectDelay: 0.3)
    #expect(start.duration(to: .now) >= .milliseconds(300))
    #expect(credentials.token == Self.secondPair.token)
    #expect(await log.tokens == [1, 2])
    #expect(await log.overlapped == false)
  }

  /// Cancelling while the second key waits ends setup without checking it.
  @Test(.timeLimit(.minutes(1))) func cancelledDelayStopsSetup() async throws {
    let log = CheckLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let checking = Task { try await checkPairs(on: device, reconnectDelay: 3600) }
    while await log.closes == 0 { try await Task.sleep(for: .milliseconds(10)) }
    checking.cancel()
    let result = await checking.result

    #expect(throws: CancellationError.self) { try result.get() }
    #expect(await log.tokens == [1])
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
      await log.opened(tokenByte: 0)
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
    }
    defer { silent.stop() }

    let devices = (finished == 0 ? [silent] : [answering, silent]).map {
      discovered($0, version: 2)
    }
    let running = Task { try await Setup.run(devices: devices) }
    while true {
      if await log.closes == finished, await !log.tokens.isEmpty { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    running.cancel()
    let result = await running.result

    #expect(throws: CancellationError.self) { try result.get() }
  }

  /// A NaN delay is refused as such, not as a device that couldn't be set up.
  @Test func notANumberDelayThrows() async {
    await #expect(throws: InvalidTimeoutError.notANumber) {
      try await Setup.run(devices: [device], reconnectDelay: .nan)
    }
  }
}
