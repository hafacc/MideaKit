import Foundation
import Network
import Testing

@testable import MideaKit

/// What the fake device saw: how many connections it accepted, how many requests
/// it answered, and whether a request's bytes ever arrived while an earlier
/// request on the same connection was still unanswered.
private actor RequestLog {
  private(set) var connections = 0
  private(set) var requests = 0
  private(set) var pipelined = false

  func connectionOpened() {
    connections += 1
  }

  func requestReceived(bytesLeftOver: Bool) {
    requests += 1
    if bytesLeftOver { pipelined = true }
  }
}

/// The fake device's mode and temperature byte, which starts at cooling to 22 °C.
private actor Settings {
  private(set) var current: UInt8 = 0x46
  private var stored = 0

  /// Take on a new setting and return how many have been stored.
  func store(_ setting: UInt8) -> Int {
    current = setting
    stored += 1
    return stored
  }
}

@Suite struct ClientTests {
  private let deviceId: UInt64 = 0x0000_0102_0304

  /// Captured from a real unit; parses as a 0xC0 state response at 22 °C.
  static let stateResponse = Hex.decode(
    "aa23ac00000000000303c00146507f7f000000000064580000000000000000000000001a")!

  /// A version-2 device that answers every request with `stateResponse` after
  /// `replyDelay`, recording what it saw in `log`.
  private func startDevice(
    log: RequestLog, replyDelay: Duration = .zero
  ) async throws -> FakeDevice {
    let deviceId = self.deviceId
    return try await FakeDevice.start { connection in
      await log.connectionOpened()
      var pending = [UInt8]()
      while true {
        let received = try await connection.receive(atLeast: 1, atMost: 65536)
        pending.append(contentsOf: received.content)
        while pending.count >= 6 {
          let total = Int(pending[4]) | (Int(pending[5]) << 8)
          guard total >= 6, pending.count >= total else { break }
          _ = try V2Packet.decode(Array(pending[0..<total]))
          pending.removeFirst(total)
          await log.requestReceived(bytesLeftOver: !pending.isEmpty)
          try await Task.sleep(for: replyDelay)
          let reply = try V2Packet.encode(deviceId: deviceId, command: Self.stateResponse)
          try await connection.send(Data(reply))
        }
        if received.metadata.endOfStream { return }
      }
    }
  }

  private static let token = [UInt8](repeating: 0, count: 64)
  private static let key = [UInt8](repeating: 0, count: 32)

  /// A version-3 handshake reply that verifies against `key`.
  private static func handshakeReply() throws -> [UInt8] {
    let secret = [UInt8](repeating: 1, count: 32)
    let header: [UInt8] = [0x83, 0x70, 0x00, 0x40, 0x20, 0x01, 0x00, 0x00]
    return header + (try Crypto.encryptCBC(key: key, secret)) + Crypto.sha256(secret)
  }

  private func client(port: UInt16, version: Int = 2) -> MideaClient {
    MideaClient(
      host: "127.0.0.1", port: port, deviceId: deviceId, version: version, token: Self.token,
      key: Self.key)
  }

  /// Five refreshes fired at once all come back, and the device sees a single
  /// connection carrying one request at a time: none of them raced ahead to open
  /// its own socket or to send while an answer was still outstanding.
  @Test(.timeLimit(.minutes(1))) func overlappingCallsAreSerialized() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, replyDelay: .milliseconds(50))
    defer { device.stop() }

    let client = client(port: device.port)
    let states = try await withThrowingTaskGroup(of: ACState.self) { group in
      for _ in 0..<5 {
        group.addTask { try await client.refresh() }
      }
      return try await group.reduce(into: [ACState]()) { $0.append($1) }
    }
    await client.disconnect()

    #expect(states.count == 5)
    #expect(states.allSatisfy { $0.targetTemperature == 22.0 })
    #expect(await log.connections == 1)
    #expect(await log.requests == 5)
    #expect(await log.pipelined == false)
  }

  /// A call cancelled while it waits its turn throws without reaching the device,
  /// and the call it was queued behind still finishes.
  @Test(.timeLimit(.minutes(1))) func cancelledQueuedCallDoesNotRun() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, replyDelay: .seconds(1))
    defer { device.stop() }

    let client = client(port: device.port)
    async let slow = client.refresh()
    // Let the slow refresh take its turn before the second one queues behind it.
    try await Task.sleep(for: .milliseconds(200))

    let queued = Task { try await client.refresh() }
    queued.cancel()
    let result = await queued.result

    #expect(throws: CancellationError.self) { try result.get() }
    #expect(try await slow.targetTemperature == 22.0)
    #expect(await log.requests == 1)
    await client.disconnect()
  }

  /// A state response like `stateResponse`, with `setting` as its mode and temperature byte.
  private static func stateResponse(setting: UInt8) -> [UInt8] {
    var frame = Array(stateResponse.dropLast())
    frame[12] = setting
    return frame + [Frame.checksum(frame[1...])]
  }

  /// Reports the device pushes while the connection is idle don't use up the next
  /// refresh's reads or stand in for its reply.
  @Test(.timeLimit(.minutes(1))) func ignoresReportsPushedWhileIdle() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      var pushed = try V2Packet.encode(deviceId: deviceId, command: Self.stateResponse)
      let notice = Frame.build(frameType: .query, body: [0xA0, 0x00, 0x00])
      for _ in 0..<5 { pushed += try V2Packet.encode(deviceId: deviceId, command: notice) }
      try await connection.send(Data(pushed))
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(
        deviceId: deviceId, command: Self.stateResponse(setting: 0x47))
      try await connection.send(Data(reply))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let client = client(port: device.port)
    #expect(try await client.refresh().targetTemperature == 22.0)
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await client.refresh().targetTemperature == 23.0)
    await client.disconnect()
  }

  /// A relative change whose reply is lost is sent again as it was, not worked out
  /// again from the state it already changed.
  @Test(.timeLimit(.minutes(1))) func resentChangeIsAppliedOnce() async throws {
    let deviceId = self.deviceId
    let settings = Settings()
    let device = try await FakeDevice.start { connection in
      while true {
        let received = try await connection.receive(atLeast: 1, atMost: 65536)
        if received.metadata.endOfStream { return }
        let command = try V2Packet.decode(Array(received.content))
        if command[10] == 0x40, await settings.store(command[12]) == 1 { return }
        let reply = try V2Packet.encode(
          deviceId: deviceId, command: Self.stateResponse(setting: await settings.current))
        try await connection.send(Data(reply))
      }
    }
    defer { device.stop() }

    let client = client(port: device.port)
    let state = try await client.apply { $0.targetTemperature += 1 }
    await client.disconnect()

    #expect(state.targetTemperature == 23.0)
  }

  /// A report pushed while a change is being worked out doesn't stand in for its reply.
  @Test(.timeLimit(.minutes(1))) func ignoresReportPushedBeforeChange() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      let report = Data(try V2Packet.encode(deviceId: deviceId, command: Self.stateResponse))
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await connection.send(report)
      // Long enough apart that the client takes the first for its reply on its own.
      try await Task.sleep(for: .milliseconds(100))
      try await connection.send(report)
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(
        deviceId: deviceId, command: Self.stateResponse(setting: 0x47))
      try await connection.send(Data(reply))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let client = client(port: device.port)
    let state = try await client.apply {
      $0.targetTemperature = 23
      Thread.sleep(forTimeInterval: 0.3)
    }
    #expect(state.targetTemperature == 23.0)
    await client.disconnect()
  }

  /// A state with a NaN target temperature is refused without connecting.
  @Test(.timeLimit(.minutes(1))) func notANumberStateDoesNotConnect() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let client = client(port: device.port)
    var set = SetState(from: try #require(try ACState.parse(frame: Self.stateResponse)))
    set.targetTemperature = .nan
    await #expect(throws: SetStateError.targetTemperatureNotANumber) {
      try await client.apply(set)
    }
    #expect(await log.connections == 0)
  }

  /// A change to a NaN target temperature is refused, with no change sent.
  @Test(.timeLimit(.minutes(1))) func notANumberChangeThrows() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    await #expect(throws: SetStateError.targetTemperatureNotANumber) {
      try await client(port: device.port).apply { $0.targetTemperature = .nan }
    }
    #expect(await log.requests == 1)
  }

  /// Cancelling a connect during its warm-up throws, and the next call opens a new connection.
  @Test(.timeLimit(.minutes(1))) func cancelledWarmUpThrows() async throws {
    let log = RequestLog()
    let device = try await FakeDevice.start { connection in
      await log.connectionOpened()
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await connection.send(Data(try Self.handshakeReply()))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let client = client(port: device.port, version: 3)
    let connecting = Task { try await client.connect() }
    try await Task.sleep(for: .milliseconds(500))
    connecting.cancel()
    let result = await connecting.result
    #expect(throws: CancellationError.self) { try result.get() }

    let reconnecting = Task { try await client.connect() }
    try await Task.sleep(for: .milliseconds(500))
    reconnecting.cancel()
    _ = await reconnecting.result
    #expect(await log.connections == 2)
  }
}
