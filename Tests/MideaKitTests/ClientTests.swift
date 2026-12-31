import Foundation
import Network
import Synchronization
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

  /// Count a request and return how many have arrived.
  func requestReceived(bytesLeftOver: Bool) -> Int {
    requests += 1
    if bytesLeftOver { pipelined = true }
    return requests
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

/// Runs jobs in order, except that those arriving while paused wait until it resumes.
private final class PausingExecutor: TaskExecutor {
  private let queue = DispatchQueue(label: "PausingExecutor")
  private let paused = Atomic(false)

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }

  func pause() {
    if !paused.exchange(true, ordering: .relaxed) { queue.suspend() }
  }

  func resume() {
    if paused.exchange(false, ordering: .relaxed) { queue.resume() }
  }
}

@Suite struct ClientTests {
  private let deviceId: UInt64 = 0x0000_0102_0304

  /// Captured from a real unit; parses as a 0xC0 state response at 22 °C.
  static let stateResponse = Hex.decode(
    "aa23ac00000000000303c00146507f7f000000000064580000000000000000000000001a")!

  /// A version-2 device that answers every request with `stateResponse` after
  /// `replyDelay`, recording what it saw in `log`. It closes the connection instead
  /// of answering request number `unanswered`, and after answering request number
  /// `lastAnswered`.
  private func startDevice(
    log: RequestLog, replyDelay: Duration = .zero, unanswered: Int? = nil, lastAnswered: Int? = nil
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
          let request = await log.requestReceived(bytesLeftOver: !pending.isEmpty)
          if request == unanswered { return }
          try await Task.sleep(for: replyDelay)
          let reply = try V2Packet.encode(deviceId: deviceId, command: Self.stateResponse)
          try await connection.send(Data(reply))
          if request == lastAnswered { return }
        }
        if received.metadata.endOfStream { return }
      }
    }
  }

  /// A device that closes every connection on its first request.
  private func startDroppingDevice(log: RequestLog) async throws -> FakeDevice {
    try await FakeDevice.start { connection in
      await log.connectionOpened()
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
    }
  }

  private static let token = [UInt8](repeating: 0, count: 64)
  static let key = [UInt8](repeating: 0, count: 32)
  /// The secret in `handshakeReply`, which the session key is derived from.
  static let secret = [UInt8](repeating: 1, count: 32)

  /// A version-3 handshake reply that verifies against `key`.
  static func handshakeReply(key: [UInt8] = ClientTests.key) throws -> [UInt8] {
    let header: [UInt8] = [0x83, 0x70, 0x00, 0x40, 0x20, 0x01, 0x00, 0x00]
    return header + (try Crypto.encryptCBC(key: key, secret)) + Crypto.sha256(secret)
  }

  /// A version-3 state report, encrypted for a session that `key` opened.
  static func encryptedStateReply(key: [UInt8]) throws -> [UInt8] {
    let packet = try V2Packet.encode(deviceId: 1, command: stateResponse)
    let padding = (16 - (packet.count + 2) % 16) % 16
    let length = packet.count + padding + 32
    let header: [UInt8] = [
      0x83, 0x70, UInt8(length >> 8), UInt8(length & 0xFF), 0x20, UInt8(padding << 4 | 0x3),
    ]
    let payload = [0, 0] + packet + [UInt8](repeating: 0, count: padding)
    let encrypted = try Crypto.encryptCBC(key: Crypto.xor(secret, key), payload)
    return header + encrypted + Crypto.sha256(header + payload)
  }

  private func client(
    port: UInt16, version: Int = 2, reconnectDelay: TimeInterval = 0
  ) -> MideaClient {
    MideaClient(
      host: "127.0.0.1", port: port, deviceId: deviceId, version: version, token: Self.token,
      key: Self.key, reconnectDelay: reconnectDelay)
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

  /// A call cancelled while it waits its turn throws at once without reaching the device,
  /// and the calls before and behind it still finish, one at a time.
  @Test(.timeLimit(.minutes(1))) func cancelledQueuedCallDoesNotRun() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, replyDelay: .seconds(1))
    defer { device.stop() }

    let client = client(port: device.port)
    async let slow = client.refresh()
    // Let each call take its turn before the next one queues behind it.
    try await Task.sleep(for: .milliseconds(200))
    let queued = Task { try await client.refresh() }
    try await Task.sleep(for: .milliseconds(100))
    async let behind = client.refresh()
    try await Task.sleep(for: .milliseconds(100))

    queued.cancel()
    let result = await queued.result
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(await log.requests == 1)
    let start = ContinuousClock.now
    #expect(try await slow.targetTemperature == 22.0)
    #expect(start.duration(to: .now) >= .milliseconds(200))
    #expect(try await behind.targetTemperature == 22.0)
    #expect(await log.requests == 2)
    #expect(await log.pipelined == false)
    await client.disconnect()
  }

  /// A cancelled disconnect still closes the connection, but only once the call before it
  /// is done.
  @Test(.timeLimit(.minutes(1))) func cancelledDisconnectClosesInTurn() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, replyDelay: .milliseconds(500))
    defer { device.stop() }

    let client = client(port: device.port)
    async let slow = client.refresh()
    try await Task.sleep(for: .milliseconds(200))
    let disconnecting = Task { await client.disconnect() }
    disconnecting.cancel()

    #expect(try await slow.targetTemperature == 22.0)
    await disconnecting.value
    #expect(await log.connections == 1)
    _ = try await client.refresh()
    #expect(await log.connections == 2)
    await client.disconnect()
  }

  /// A call cancelled after its last reply arrives but before it returns throws, and leaves
  /// no dead connection behind. Version 3 connects, and version 2 refreshes.
  @Test(.timeLimit(.minutes(1)), arguments: [2, 3])
  func cancelAsReplyArrivesDropsConnection(version: Int) async throws {
    let deviceId = self.deviceId
    let executor = PausingExecutor()
    let (arrivals, arrival) = AsyncStream<Void>.makeStream()
    let device = try await FakeDevice.start { connection in
      if version == 3 {
        _ = try await connection.receive(atLeast: 1, atMost: 65536)
        try await connection.send(Data(try Self.handshakeReply()))
      }
      let reply =
        version == 3
        ? try Self.encryptedStateReply(key: Self.key)
        : try V2Packet.encode(deviceId: deviceId, command: Self.stateResponse)
      while try await !connection.receive(atLeast: 1, atMost: 65536).metadata.endOfStream {
        // Let the client start waiting for the reply, so that only its arrival is held up.
        try await Task.sleep(for: .milliseconds(100))
        executor.pause()
        try await connection.send(Data(reply))
        try await Task.sleep(for: .milliseconds(100))
        arrival.yield()
      }
    }
    defer { device.stop() }

    // A dispatch queue can't be released while suspended.
    defer { executor.resume() }

    let client = client(port: device.port, version: version)
    let call = Task(executorPreference: executor) {
      if version == 3 { try await client.connect() } else { _ = try await client.refresh() }
    }
    for await _ in arrivals { break }
    call.cancel()
    executor.resume()
    let result = await call.result
    #expect(throws: CancellationError.self) { try result.get() }

    #expect(try await client.refresh().targetTemperature == 22.0)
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

  /// A connection that drops once open is reopened after the delay and the request sent again.
  @Test(.timeLimit(.minutes(1))) func droppedConnectionReconnects() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, unanswered: 1)
    defer { device.stop() }

    let client = client(port: device.port, reconnectDelay: 0.3)
    let start = ContinuousClock.now
    #expect(try await client.refresh().targetTemperature == 22.0)
    #expect(start.duration(to: .now) >= .milliseconds(300))
    await client.disconnect()

    #expect(await log.connections == 2)
    #expect(await log.requests == 2)
  }

  /// A connection that drops again after reconnecting throws.
  @Test(.timeLimit(.minutes(1))) func secondDropThrows() async throws {
    let log = RequestLog()
    let device = try await startDroppingDevice(log: log)
    defer { device.stop() }

    await #expect(throws: (any Error).self) { try await client(port: device.port).refresh() }
    #expect(await log.connections == 2)
  }

  /// A reconnect that fails after a drop throws its own error, without another attempt.
  @Test(.timeLimit(.minutes(1))) func failedReconnectThrows() async throws {
    let log = RequestLog()
    let device = try await FakeDevice.start { connection in
      await log.connectionOpened()
      let connections = await log.connections
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      if connections == 1 {
        try await connection.send(Data(try Self.handshakeReply()))
      } else {
        try await connection.send(
          Data([0x83, 0x70, 0x00, 0x02, 0x20, 0x0F, 0x00, 0x00, 0x00, 0x00]))
      }
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
    }
    defer { device.stop() }

    await #expect(throws: HandshakeError.rejected) {
      try await client(port: device.port, version: 3).refresh()
    }
    #expect(await log.connections == 2)
  }

  /// A rejected key isn't tried again.
  @Test(.timeLimit(.minutes(1))) func rejectedHandshakeIsNotRetried() async throws {
    let log = RequestLog()
    let device = try await FakeDevice.start { connection in
      await log.connectionOpened()
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await connection.send(Data([0x83, 0x70, 0x00, 0x02, 0x20, 0x0F, 0x00, 0x00, 0x00, 0x00]))
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
    }
    defer { device.stop() }

    await #expect(throws: HandshakeError.rejected) {
      try await client(port: device.port, version: 3).refresh()
    }
    #expect(await log.connections == 1)
  }

  /// A toggle on a connection the device closed while idle reconnects and is sent once.
  @Test(.timeLimit(.minutes(1))) func toggleAfterIdleCloseIsSentOnce() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, lastAnswered: 1)
    defer { device.stop() }

    let client = client(port: device.port)
    _ = try await client.refresh()
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await client.toggleDisplay().targetTemperature == 22.0)
    await client.disconnect()

    #expect(await log.connections == 2)
    #expect(await log.requests == 2)
  }

  /// A toggle whose reply is lost throws instead of being sent again.
  @Test(.timeLimit(.minutes(1))) func toggleWithLostReplyIsSentOnce() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log, unanswered: 1)
    defer { device.stop() }

    await #expect(throws: (any Error).self) {
      try await client(port: device.port).toggleDisplay()
    }
    #expect(await log.connections == 1)
    #expect(await log.requests == 1)
  }

  /// Cancelling a call while it waits to reconnect ends it without another connection.
  @Test(.timeLimit(.minutes(1))) func cancelledCallDoesNotReconnect() async throws {
    let log = RequestLog()
    let device = try await startDroppingDevice(log: log)
    defer { device.stop() }

    let client = client(port: device.port, reconnectDelay: 3600)
    let refreshing = Task { try await client.refresh() }
    try await Task.sleep(for: .milliseconds(500))
    refreshing.cancel()
    let result = await refreshing.result

    #expect(throws: CancellationError.self) { try result.get() }
    #expect(await log.connections == 1)
  }

  /// Cancelling a call that waits for a handshake reply (version 3) or a state reply
  /// (version 2) ends it promptly and closes the connection.
  @Test(.timeLimit(.minutes(1)), arguments: [2, 3])
  func cancelledWaitForReplyClosesConnection(version: Int) async throws {
    let (requests, request) = AsyncStream<Void>.makeStream()
    let (closes, close) = AsyncStream<Void>.makeStream()
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      request.finish()
      _ = try? await connection.receive(atLeast: 1, atMost: 65536)
      close.finish()
    }
    defer { device.stop() }

    let client = client(port: device.port, version: version)
    let refreshing = Task { try await client.refresh() }
    for await _ in requests {}
    let start = ContinuousClock.now
    refreshing.cancel()
    let result = await refreshing.result
    #expect(throws: CancellationError.self) { try result.get() }
    for await _ in closes {}
    #expect(start.duration(to: .now) < .seconds(1))
    withExtendedLifetime(client) {}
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

  /// The read timeout bounds the wait for a reply (version 2), for a handshake reply,
  /// and for the warm-up and reply that follow a handshake, and running out throws
  /// without another connection.
  @Test(.timeLimit(.minutes(1)), arguments: [(2, false), (3, false), (3, true)])
  func readTimeoutIsHonored(version: Int, answersHandshake: Bool) async throws {
    let log = RequestLog()
    let device = try await FakeDevice.start { connection in
      await log.connectionOpened()
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      if answersHandshake { try await connection.send(Data(try Self.handshakeReply())) }
      try await Task.sleep(for: .seconds(30))
    }
    defer { device.stop() }

    let credentials = DeviceCredentials(
      name: "ac", id: deviceId, ip: "127.0.0.1", port: device.port, version: version,
      token: Self.token, key: Self.key, serialNumber: nil)
    let start = ContinuousClock.now
    await #expect(throws: TimeoutError.self) {
      try await MideaClient.withSession(credentials: credentials, readTimeout: 0.2) { client in
        try await client.refresh()
      }
    }
    #expect(start.duration(to: .now) < .seconds(4))
    #expect(await log.connections == 1)
  }

  /// The connect timeout bounds the wait for a device that never answers, and running
  /// out throws without waiting for another attempt.
  @Test(.timeLimit(.minutes(1))) func connectTimeoutIsHonored() async throws {
    let silent = try SilentPort()
    defer { silent.close() }
    let client = MideaClient(
      host: "127.0.0.1", port: silent.number, deviceId: deviceId, version: 2, token: [],
      key: [], connectTimeout: 0.2)
    let start = ContinuousClock.now
    await #expect(throws: TimeoutError.self) { try await client.refresh() }
    #expect(start.duration(to: .now) < .seconds(1))
  }

  /// A NaN read timeout is refused before a toggle is sent, or even a connection opened.
  @Test(.timeLimit(.minutes(1))) func notANumberReadTimeoutSendsNothing() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let client = MideaClient(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2, token: [], key: [],
      readTimeout: .nan)
    await #expect(throws: InvalidTimeoutError.notANumber) { try await client.toggleDisplay() }
    #expect(await log.connections == 0)
  }

  /// A second client waits out the delay after the first one's connection closes,
  /// whether the first disconnects or is only released.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func laterClientWaitsForDelay(disconnects: Bool) async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let start = ContinuousClock.now
    do {
      let first = client(port: device.port)
      _ = try await first.refresh()
      if disconnects { await first.disconnect() }
    }
    let second = client(port: device.port, reconnectDelay: 0.3)
    _ = try await second.refresh()
    #expect(start.duration(to: .now) >= .milliseconds(300))
    await second.disconnect()
    #expect(await log.connections == 2)
  }

  /// A delay without end holds up neither the first connection nor one to another port.
  @Test(.timeLimit(.minutes(1))) func otherPortDoesNotWait() async throws {
    let log = RequestLog()
    let devices = [try await startDevice(log: log), try await startDevice(log: log)]
    defer { for device in devices { device.stop() } }

    for device in devices {
      let client = client(port: device.port, reconnectDelay: .infinity)
      _ = try await client.refresh()
      await client.disconnect()
    }
    #expect(await log.connections == 2)
  }

  /// A delay of zero or less turns the wait off.
  @Test(.timeLimit(.minutes(1)), arguments: [0, -1, -TimeInterval.infinity])
  func zeroDelayDoesNotWait(delay: TimeInterval) async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    let client = client(port: device.port, reconnectDelay: delay)
    _ = try await client.refresh()
    await client.disconnect()
    let start = ContinuousClock.now
    _ = try await client.refresh()
    #expect(start.duration(to: .now) < .seconds(1))
    await client.disconnect()
  }

  /// A NaN delay is refused without connecting.
  @Test(.timeLimit(.minutes(1))) func notANumberDelayThrows() async throws {
    let log = RequestLog()
    let device = try await startDevice(log: log)
    defer { device.stop() }

    await #expect(throws: InvalidTimeoutError.notANumber) {
      try await client(port: device.port, reconnectDelay: .nan).refresh()
    }
    #expect(await log.connections == 0)
  }

  /// A connect that times out may still have been accepted, so the next one waits.
  @Test(.timeLimit(.minutes(1))) func timedOutConnectStartsDelay() async throws {
    let silent = try SilentPort()
    defer { silent.close() }

    let client = MideaClient(
      host: "127.0.0.1", port: silent.number, deviceId: deviceId, version: 2, token: [],
      key: [], connectTimeout: 0, reconnectDelay: 0.3)
    let start = ContinuousClock.now
    for _ in 0..<2 {
      await #expect(throws: TimeoutError.self) { try await client.refresh() }
    }
    #expect(start.duration(to: .now) >= .milliseconds(300))
  }

  /// A refused connection never opened, so the next one doesn't wait, even without end.
  @Test(.timeLimit(.minutes(1))) func refusedConnectionDoesNotStartDelay() async throws {
    let client = client(port: try await FakeDevice.closedPort(), reconnectDelay: .infinity)
    for _ in 0..<2 {
      await #expect(throws: NWError.posix(.ECONNREFUSED)) { try await client.refresh() }
    }
  }

  /// A connection that failed its handshake did open, so the next one waits.
  @Test(.timeLimit(.minutes(1))) func failedHandshakeStartsDelay() async throws {
    let log = RequestLog()
    let device = try await startDroppingDevice(log: log)
    defer { device.stop() }

    let client = client(port: device.port, version: 3, reconnectDelay: 0.3)
    let start = ContinuousClock.now
    for _ in 0..<2 {
      await #expect(throws: (any Error).self) { try await client.refresh() }
    }
    #expect(start.duration(to: .now) >= .milliseconds(300))
    #expect(await log.connections == 2)
  }
}
