import Foundation
import Network
import Synchronization
import Testing

@testable import MideaKit

@Suite struct ConnectionTests {
  private let deviceId: UInt64 = 0x0000_0102_0304

  private func isConnectionClosed(_ error: any Error) -> Bool {
    if case ProtocolError.connectionClosed = error {
      return true
    } else {
      return false
    }
  }

  /// A frame sent by the client arrives intact, and the device's reply comes back
  /// as the application frame it wrapped.
  @Test(.timeLimit(.minutes(1))) func roundTripsApplicationFrame() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      let request = try await connection.receive(atLeast: 1, atMost: 65536)
      #expect(try V2Packet.decode(Array(request.content)) == [0xAA, 0x01, 0x02])
      let reply = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x03])
      try await connection.send(Data(reply))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, 0x03])
  }

  /// A device that answers the handshake with an error packet has turned the token down.
  @Test(.timeLimit(.minutes(1))) func handshakeErrorPacketIsRejection() async throws {
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await connection.send(Data([0x83, 0x70, 0x00, 0x02, 0x20, 0x0F, 0x00, 0x00, 0x00, 0x00]))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 3)
    defer { connection.disconnect() }

    try await connection.connect()
    await #expect(throws: HandshakeError.rejected) {
      try await connection.authenticate(
        token: [UInt8](repeating: 0, count: 64), key: [UInt8](repeating: 0, count: 32))
    }
  }

  /// A read that times out mid-packet must leave the bytes it already saw in the
  /// buffer, so the next read picks the packet up where the first one left off.
  @Test(.timeLimit(.minutes(1))) func timeoutKeepsBufferedBytes() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(deviceId: deviceId, command: [0xCC, 0x04])
      try await connection.send(Data(reply[0..<4]))
      try await Task.sleep(for: .milliseconds(500))
      try await connection.send(Data(reply[4...]))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])

    do {
      _ = try await connection.readApplicationFrame(timeout: 0.1)
      Issue.record("the read should time out before the rest of the packet arrives")
    } catch {
      #expect(error is TimeoutError, "expected a timeout, got \(error)")
    }
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xCC, 0x04])
  }

  /// Two packets delivered in one write are handed back as two frames, in order.
  @Test(.timeLimit(.minutes(1))) func twoPacketsInOneWrite() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let first = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x01])
      let second = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x02])
      try await connection.send(Data(first + second))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, 0x01])
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, 0x02])
  }

  /// A device that closes the socket ends the read with `connectionClosed`, which
  /// is what marks the failure as worth a reconnect.
  @Test(.timeLimit(.minutes(1))) func peerCloseThrowsConnectionClosed() async throws {
    let device = try await FakeDevice.start { _ in }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    do {
      _ = try await connection.readApplicationFrame(timeout: 3)
      Issue.record("the read should fail once the device closes the socket")
    } catch {
      #expect(isConnectionClosed(error), "expected connectionClosed, got \(error)")
    }
  }

  /// A refusal is thrown at once, even with no time limit, and again by a later connect.
  @Test(.timeLimit(.minutes(1)), arguments: [6, .infinity])
  func refusedConnectionThrowsAtOnce(timeout: TimeInterval) async throws {
    let port = try await FakeDevice.closedPort()
    let connection = MideaConnection(host: "127.0.0.1", port: port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    let start = ContinuousClock.now
    for _ in 0..<2 {
      await #expect(throws: NWError.posix(.ECONNREFUSED)) {
        try await connection.connect(timeout: timeout)
      }
    }
    #expect(start.duration(to: .now) < .seconds(3))
  }

  /// An infinite timeout, or one too long for the clock to hold, waits for as long as it takes.
  @Test(.timeLimit(.minutes(1)), arguments: [.infinity, 1e300, 1e19, 1e10])
  func endlessTimeoutWaitsForReply(timeout: TimeInterval) async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await Task.sleep(for: .milliseconds(300))
      let reply = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x06])
      try await connection.send(Data(reply))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect(timeout: timeout)
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    #expect(try await connection.readApplicationFrame(timeout: timeout) == [0xBB, 0x06])
  }

  /// A connect with no time limit keeps waiting for a device that never answers, and
  /// still stops when its task is cancelled.
  @Test(.timeLimit(.minutes(1))) func infiniteConnectStopsOnCancel() async throws {
    let silent = try SilentPort()
    defer { silent.close() }
    let connection = MideaConnection(
      host: "127.0.0.1", port: silent.number, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    let connecting = Task { try await connection.connect(timeout: .infinity) }
    try await Task.sleep(for: .milliseconds(500))
    connecting.cancel()
    let result = await connecting.result
    #expect(throws: CancellationError.self) { try result.get() }
  }

  /// A zero or negative timeout has already run out, so it times out at once.
  @Test(.timeLimit(.minutes(1)), arguments: [0, -1, -1e300, -.infinity])
  func elapsedTimeoutTimesOut(timeout: TimeInterval) async throws {
    let device = try await FakeDevice.start { _ in try await Task.sleep(for: .seconds(10)) }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    await #expect(throws: TimeoutError.self) {
      try await connection.readApplicationFrame(timeout: timeout)
    }

    // This port never answers, so the connect can't win the race against its timeout.
    let silent = try SilentPort()
    defer { silent.close() }
    let unreachable = MideaConnection(
      host: "127.0.0.1", port: silent.number, deviceId: deviceId, version: 2)
    defer { unreachable.disconnect() }
    await #expect(throws: TimeoutError.self) {
      try await unreachable.connect(timeout: timeout)
    }
  }

  /// A NaN timeout is refused without spoiling the connection for later calls.
  @Test(.timeLimit(.minutes(1))) func notANumberTimeoutThrows() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x07])
      try await connection.send(Data(reply))
      try await Task.sleep(for: .seconds(10))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    await #expect(throws: InvalidTimeoutError.notANumber) {
      try await connection.connect(timeout: .nan)
    }
    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    await #expect(throws: InvalidTimeoutError.notANumber) {
      try await connection.readApplicationFrame(timeout: .nan)
    }
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, 0x07])
  }

  /// Disconnecting closes the socket, which the device sees as an end of stream.
  @Test(.timeLimit(.minutes(1))) func disconnectClosesSocket() async throws {
    let deviceId = self.deviceId
    let (endOfStream, report) = AsyncStream<Bool>.makeStream()
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      let reply = try V2Packet.encode(deviceId: deviceId, command: [0xBB, 0x05])
      try await connection.send(Data(reply))
      let next = try await connection.receive(atLeast: 1, atMost: 65536)
      report.yield(next.metadata.endOfStream)
      report.finish()
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, 0x05])

    connection.disconnect()
    var observed: Bool?
    for await value in endOfStream {
      observed = value
      break
    }
    #expect(observed == true)
  }

  /// A read whose timer fires at the instant its reply lands must not carry that
  /// expiry into the next read. Every request draws two sequence-tagged replies,
  /// so whichever read the short timeout straddles, the one after it is a 3 s read
  /// with a reply already on the way: it can only time out spuriously. The
  /// sequence tags also catch a reply matched to the wrong request.
  @Test(.timeLimit(.minutes(2))) func staleTimerDoesNotTimeOutLaterRead() async throws {
    let deviceId = self.deviceId
    let device = try await FakeDevice.start { connection in
      var pending = [UInt8]()
      while true {
        let received = try await connection.receive(atLeast: 1, atMost: 65536)
        pending.append(contentsOf: received.content)
        while pending.count >= 6 {
          let total = Int(pending[4]) | (Int(pending[5]) << 8)
          guard total >= 6, pending.count >= total else { break }
          let command = try V2Packet.decode(Array(pending[0..<total]))
          pending.removeFirst(total)
          let sequence = command[1]
          // Sweep the delay across the reader's 50 ms deadline so replies land on
          // both sides of it, and sometimes right on top of it.
          try await Task.sleep(for: .microseconds(43_000 + Int(sequence) % 9 * 500))
          for tag in UInt8(1)...UInt8(2) {
            let reply = try V2Packet.encode(deviceId: deviceId, command: [0xBB, sequence, tag])
            try await connection.send(Data(reply))
          }
        }
        if received.metadata.endOfStream { return }
      }
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    for sequence in 0..<45 {
      let tagged = UInt8(sequence % 9)
      try await connection.sendApplicationFrame([0xAA, tagged, 0x02])
      var first: [UInt8]
      do {
        first = try await connection.readApplicationFrame(timeout: 0.05)
      } catch is TimeoutError {
        first = try await connection.readApplicationFrame(timeout: 3)
      }
      #expect(first == [0xBB, tagged, 0x01])
      #expect(try await connection.readApplicationFrame(timeout: 3) == [0xBB, tagged, 0x02])
    }
  }

  /// Cancelling the task inside a read ends the connection's reads for good, so the
  /// read and every later one must fail promptly with `CancellationError` rather
  /// than hang.
  @Test(.timeLimit(.minutes(1))) func cancelledReadThrowsCancellationError() async throws {
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await Task.sleep(for: .seconds(30))
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])

    let reader = Task { try await connection.readApplicationFrame(timeout: 30) }
    try await Task.sleep(for: .milliseconds(100))
    let start = ContinuousClock.now
    reader.cancel()
    let result = await reader.result
    #expect(start.duration(to: .now) < .seconds(1))
    #expect(throws: CancellationError.self) { try result.get() }

    await #expect(throws: CancellationError.self) {
      try await connection.readApplicationFrame(timeout: 30)
    }
  }

  /// A send that finds its task cancelled throws that rather than a network error.
  @Test(.timeLimit(.minutes(1))) func cancelledSendThrowsCancellationError() async throws {
    let device = try await FakeDevice.start { _ in try await Task.sleep(for: .seconds(10)) }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    let sending = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    }
    let result = await sending.result
    #expect(throws: CancellationError.self) { try result.get() }
  }

  /// A cancelled send closes the connection, so a later connect throws at once rather
  /// than waiting for it to open.
  @Test(.timeLimit(.minutes(1))) func connectAfterCancelledSendThrows() async throws {
    let device = try await FakeDevice.start { _ in try await Task.sleep(for: .seconds(10)) }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    let sending = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    }
    _ = await sending.result
    await #expect(throws: NWError.posix(.ECANCELED)) { try await connection.connect(timeout: 5) }
  }

  /// Cancelling a send that waits for a device that stopped reading ends it promptly.
  @Test(.timeLimit(.minutes(1))) func cancelledBlockedSendThrows() async throws {
    let device = try await FakeDevice.start { _ in try await Task.sleep(for: .seconds(30)) }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    defer { connection.disconnect() }

    try await connection.connect()
    let finished = Atomic(0)
    let sending = Task {
      let frame = [UInt8](repeating: 0, count: 60000)
      while true {
        try await connection.sendApplicationFrame(frame)
        finished.add(1, ordering: .relaxed)
      }
    }
    // The sends block once the socket's buffers are full, and the count stops.
    var earlier = -1
    while finished.load(ordering: .relaxed) != earlier {
      earlier = finished.load(ordering: .relaxed)
      try await Task.sleep(for: .milliseconds(300))
    }

    let start = ContinuousClock.now
    sending.cancel()
    let result = await sending.result
    #expect(start.duration(to: .now) < .seconds(1))
    #expect(throws: CancellationError.self) { try result.get() }
  }

  /// Disconnecting closes this side's socket even if the device closed its own first.
  @Test(.timeLimit(.minutes(1))) func disconnectClosesAfterDevice() async throws {
    let (endOfStream, report) = AsyncStream<Void>.makeStream()
    let device = try await FakeDevice.start { connection in
      _ = try await connection.receive(atLeast: 1, atMost: 65536)
      try await connection.send(Data([0x5A]), endOfStream: true)
      _ = try? await connection.receive(atLeast: 1, atMost: 65536)
      report.finish()
    }
    defer { device.stop() }

    let connection = MideaConnection(
      host: "127.0.0.1", port: device.port, deviceId: deviceId, version: 2)
    try await connection.connect()
    try await connection.sendApplicationFrame([0xAA, 0x01, 0x02])
    await #expect(throws: ProtocolError.connectionClosed) {
      try await connection.readApplicationFrame(timeout: 3)
    }

    connection.disconnect()
    for await _ in endOfStream {}
    withExtendedLifetime(connection) {}
  }
}
