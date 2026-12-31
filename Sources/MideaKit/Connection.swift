import Foundation
import Network
import Synchronization

/// Thrown when a connect or read does not complete within its timeout.
public struct TimeoutError: Error {}

/// A timeout or delay that isn't a number.
public enum InvalidTimeoutError: Error {
  /// The value is NaN.
  case notANumber
}

extension Duration {
  // Longer sleeps overflow the clock, and no process outlives a century.
  private static let longestTimeout: TimeInterval = 100 * 365 * 24 * 3600

  /// The time to sleep for a timeout in seconds, limited to between zero and a century.
  init(timeout: TimeInterval) throws {
    guard !timeout.isNaN else { throw InvalidTimeoutError.notANumber }
    self = .seconds(min(max(timeout, 0), Self.longestTimeout))
  }
}

/// When this process last closed a connection to each device, shared by every client.
enum LastClosed {
  struct Address: Hashable {
    let host: String
    let port: UInt16
  }

  static let times = Mutex<[Address: ContinuousClock.Instant]>([:])

  /// Note that a connection to `address` closed just now.
  static func record(_ address: Address) {
    times.withLock { $0[address] = .now }
  }

  /// Wait until `delay` has passed since the last close to `address`, if there was one.
  static func wait(_ delay: Duration, after address: Address) async throws {
    try Task.checkCancellation()
    // Another client may close a connection to the same device during the sleep.
    while let ready = times.withLock({ $0[address] })?.advanced(by: delay), ready > .now {
      try await Task.sleep(until: ready, clock: .continuous)
    }
  }
}

/// Errors from the version-3 key handshake.
public enum HandshakeError: Error {
  /// The device turned down the token, or answered with a reply the key can't
  /// verify: the token/key pair is wrong for this device. Trying again won't help.
  case rejected
}

/// One thing a reader can observe: a complete framed packet, the expiry of a
/// read's own timer, or the end of the stream.
private enum Event: Sendable {
  case packet([UInt8])
  // The token identifies the read that armed the timer, so a timer that fires
  // just as its packet lands can't time out a later read.
  case timeout(UInt64)
  case ended(any Error)
}

/// The received bytes waiting to be framed, owned exclusively by the receive
/// pump, so it needs no lock.
private struct FrameBuffer {
  private var buffer = [UInt8]()
  // Index of the first unconsumed byte in `buffer`. Consuming a packet advances
  // this instead of shifting the array; the prefix is reclaimed in bulk by
  // `compactBuffer()`, keeping packet assembly O(1) amortized rather than O(n²).
  private var bufferStart = 0

  mutating func append(_ data: Data) {
    buffer.append(contentsOf: data)
  }

  /// Pull one complete 8370 packet from `buffer`, or nil if a whole packet isn't
  /// buffered yet. Advances `bufferStart` past consumed bytes.
  mutating func extractPacket() -> [UInt8]? {
    guard let start = indexOfStart(0x83, 0x70) else { return nil }
    bufferStart = start  // discard any garbage before the start marker
    let available = buffer.count - bufferStart
    guard available >= 6 else { return nil }
    let total = (Int(buffer[bufferStart + 2]) << 8 | Int(buffer[bufferStart + 3])) + 8
    guard available >= total else { return nil }
    let packet = Array(buffer[bufferStart..<(bufferStart + total)])
    bufferStart += total
    compactBuffer()
    return packet
  }

  /// Pull one complete bare 0x5A5A packet from `buffer`, or nil if a whole packet
  /// isn't buffered yet. Its total length lives at bytes 4-5, little-endian.
  /// Advances `bufferStart` past consumed bytes.
  mutating func extractV2Packet() -> [UInt8]? {
    guard let start = indexOfStart(0x5A, 0x5A) else { return nil }
    bufferStart = start  // discard any garbage before the start marker
    let available = buffer.count - bufferStart
    guard available >= 6 else { return nil }
    let total = Int(buffer[bufferStart + 4]) | (Int(buffer[bufferStart + 5]) << 8)
    guard total >= 6, available >= total else { return nil }
    let packet = Array(buffer[bufferStart..<(bufferStart + total)])
    bufferStart += total
    compactBuffer()
    return packet
  }

  /// Index of the next `first second` start marker at or after `bufferStart`, or
  /// nil if none is buffered yet.
  private func indexOfStart(_ first: UInt8, _ second: UInt8) -> Int? {
    guard buffer.count - bufferStart >= 2 else { return nil }
    var index = bufferStart
    while index < buffer.count - 1 {
      if buffer[index] == first && buffer[index + 1] == second { return index }
      index += 1
    }
    return nil
  }

  /// Reclaim the consumed prefix. Resets to empty once fully drained (the common
  /// steady state); otherwise compacts only when the prefix grows large, so the
  /// O(n) shift is amortized away rather than paid per packet.
  private mutating func compactBuffer() {
    if bufferStart == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      bufferStart = 0
    } else if bufferStart > 4096 {
      buffer.removeFirst(bufferStart)
      bufferStart = 0
    }
  }
}

/// TCP transport for the Midea LAN protocol. Version-3 devices use the "8370"
/// framing with the key handshake; version-2 devices use the unauthenticated
/// `0x5A5A` framing directly, with no handshake.
///
/// Not thread-safe: drive it from a single task, awaiting each call in turn.
/// `@unchecked Sendable` because the receive pump is the sole owner of its frame
/// buffer and hands finished packets over through an `AsyncStream`, while the
/// reader-side state (`events`, `terminalError`, `timeoutToken`, `packetId`,
/// `localKey`, `isPumping`, `mayBeOpen`) is only touched by that single driving task.
public final class MideaConnection: @unchecked Sendable {
  private var connection: NWConnection?
  private let address: LastClosed.Address
  private let deviceId: UInt64
  private let version: Int

  private let eventContinuation: AsyncStream<Event>.Continuation
  private var events: AsyncStream<Event>.Iterator
  private var terminalError: (any Error)?
  private var timeoutToken: UInt64 = 0

  private var packetId: UInt16 = 0
  private var localKey: [UInt8]?

  private var isPumping = false
  // Whether the device may have accepted the connection, even if this side never heard of it.
  private var mayBeOpen = false

  /// Create a connection to the device. No socket is opened until ``connect(timeout:)``.
  ///
  /// - Parameters:
  ///   - host: The device's IP address or hostname.
  ///   - port: The device's control port.
  ///   - deviceId: The device's numeric id.
  ///   - version: The device's LAN protocol version (2 or 3); selects the framing
  ///     and whether ``authenticate(token:key:timeout:)`` is required.
  public init(host: String, port: UInt16, deviceId: UInt64, version: Int) {
    self.deviceId = deviceId
    self.version = version
    self.address = LastClosed.Address(host: host, port: port)
    // `NetworkConnection` closes only by cancelling a task inside one of its calls, which can
    // crash the process when it lands as the call starts.
    self.connection = NWConnection(
      host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
    self.events = stream.makeAsyncIterator()
    self.eventContinuation = continuation
  }

  deinit {
    disconnect()
  }

  /// Open the TCP socket, returning once the connection is ready. A refusal is
  /// thrown at once, and trying again takes a new ``MideaConnection``. Anything
  /// else that keeps the connection from opening yet, such as a host that can't be
  /// found, is waited out until the timeout. This doesn't leave a gap after an earlier
  /// connection to the device; only ``MideaClient`` waits out its `reconnectDelay`.
  ///
  /// - Parameter timeout: How long, in seconds, to wait for the connection.
  ///   Infinity waits forever; zero or less times out at once unless the
  ///   connection is already open.
  /// - Throws: ``TimeoutError`` if the timeout elapses,
  ///   ``InvalidTimeoutError/notANumber`` if it is NaN, or a network error if the
  ///   connection is refused or fails outright.
  public func connect(timeout: TimeInterval = 6) async throws {
    let limit = try Duration(timeout: timeout)
    guard let connection else { throw ProtocolError.connectionClosed }
    // Installing the handler before reading `state` leaves no gap for a `.ready`
    // that lands between the check and the wait.
    let (states, stateContinuation) = AsyncStream.makeStream(of: NWConnection.State.self)
    connection.stateUpdateHandler = { stateContinuation.yield($0) }
    defer { stateContinuation.finish() }

    if connection.state == .ready {
      return
    } else if let error = Self.connectError(in: connection.state) {
      throw error
    } else {
      startPump()
      do {
        try await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask {
            for await state in states {
              if state == .ready { return }
              if let error = Self.connectError(in: state) { throw error }
            }
            throw CancellationError()
          }
          group.addTask {
            try await Task.sleep(for: limit)
            throw TimeoutError()
          }
          defer { group.cancelAll() }
          _ = try await group.next()
        }
      } catch let error as NWError where error == .posix(.ECONNREFUSED) {
        mayBeOpen = false
        throw error
      }
    }
  }

  /// The error that ends a connect in `state`, or nil if it may still succeed.
  private static func connectError(in state: NWConnection.State) -> NWError? {
    switch state {
    case .failed(let error): error
    // A refused connection doesn't dial again when the device starts listening. Other
    // reasons to wait can clear when the network path changes.
    case .waiting(let error) where error == .posix(.ECONNREFUSED): error
    case .cancelled: .posix(.ECANCELED)
    default: nil
    }
  }

  /// Close the socket.
  public func disconnect() {
    connection?.cancel()
    connection = nil
    if mayBeOpen {
      mayBeOpen = false
      LastClosed.record(address)
    }
  }

  /// Perform the V3 key handshake and derive the session key used to encrypt
  /// subsequent frames.
  ///
  /// - Parameters:
  ///   - token: The authentication token sent to the device.
  ///   - key: The key the handshake response is verified against.
  ///   - timeout: How long, in seconds, to wait for the device's reply.
  /// - Throws: ``HandshakeError/rejected`` if the device refuses the token or its
  ///   reply doesn't verify against `key`, ``TimeoutError`` if the timeout elapses,
  ///   ``InvalidTimeoutError/notANumber`` if it is NaN, or another error if the
  ///   exchange fails.
  public func authenticate(token: [UInt8], key: [UInt8], timeout: TimeInterval = 8) async throws {
    try await writeRaw(encodeHandshake(token))
    let packet = try await readPacket(timeout: timeout)
    let data: [UInt8]
    do {
      data = try process(packet)
    } catch ProtocolError.errorPacket {
      throw HandshakeError.rejected
    }
    guard data.count == 64 else { throw ProtocolError.invalidHandshake }

    let payload = Array(data[0..<32])
    let receivedHash = Array(data[32...])
    let decrypted = try Crypto.decryptCBC(key: key, payload)
    guard Crypto.sha256(decrypted) == receivedHash else { throw HandshakeError.rejected }
    localKey = Crypto.xor(decrypted, key)
  }

  /// Send an application command frame to the device.
  ///
  /// - Parameter frame: The application command frame to send.
  /// - Throws: ``ProtocolError/notAuthenticated`` if a version-3 connection hasn't
  ///   finished ``authenticate(token:key:timeout:)``, or a network error if the send
  ///   fails. Cancelling the calling task throws `CancellationError` and closes the
  ///   connection.
  public func sendApplicationFrame(_ frame: [UInt8]) async throws {
    let packet = try V2Packet.encode(deviceId: deviceId, command: frame)
    // V3 wraps the 0x5A5A packet in the encrypted 8370 layer; V2 sends it bare.
    try await writeRaw(version >= 3 ? try encodeEncrypted(packet) : packet)
  }

  /// Read one application command frame from the device. Buffered bytes survive a
  /// timeout, so the stream stays in sync.
  ///
  /// - Parameter timeout: How long, in seconds, to wait for more bytes; a short
  ///   value lets a caller probe without blocking long. Infinity waits forever;
  ///   zero or less returns only a frame that has already arrived.
  /// - Returns: The decoded application command frame.
  /// - Throws: ``TimeoutError`` if the timeout elapses,
  ///   ``InvalidTimeoutError/notANumber`` if it is NaN, a ``ProtocolError`` if the
  ///   device closed the connection or a frame can't be decoded, or a network
  ///   error if the connection failed. Cancelling the calling task
  ///   throws `CancellationError` and leaves the connection permanently
  ///   unusable, so discard it — as callers already do on any error.
  public func readApplicationFrame(timeout: TimeInterval = 8) async throws -> [UInt8] {
    let packet = try await readPacket(timeout: timeout)
    // V3 unwraps the 8370 layer around the 0x5A5A packet; V2 reads it bare.
    return try V2Packet.decode(version >= 3 ? try process(packet) : packet)
  }

  /// Drop every packet received so far, so the next read returns the reply to the
  /// next request rather than a report the device pushed while the connection was
  /// idle. Throws if the stream has already ended, as every later read will.
  func discardBufferedPackets() async throws {
    if let terminalError { throw terminalError }

    // The stream is first-in, first-out, so everything ahead of this marker was already waiting.
    timeoutToken &+= 1
    let marker = timeoutToken
    eventContinuation.yield(.timeout(marker))
    while let event = await events.next() {
      switch event {
      case .packet:
        continue
      case .timeout(let fired):
        if fired == marker { return }
      case .ended(let error):
        terminalError = error
        throw error
      }
    }
    // As in `readPacket`, the stream only runs out when this task is cancelled.
    terminalError = CancellationError()
    throw CancellationError()
  }

  private func nextPacketId() -> UInt16 {
    let id = packetId
    packetId = (packetId &+ 1) & 0xFFF
    return id
  }

  private func encodeHandshake(_ token: [UInt8]) -> [UInt8] {
    let id = nextPacketId()
    var header: [UInt8] = [0x83, 0x70]
    header += be16(UInt16(token.count))
    header += [0x20, 0x00]  // magic byte + (pad<<4 | HANDSHAKE_REQUEST)
    return header + be16(id) + token
  }

  private func encodeEncrypted(_ data: [UInt8]) throws -> [UInt8] {
    guard let key = localKey else { throw ProtocolError.notAuthenticated }
    let id = nextPacketId()
    let remainder = (data.count + 2) % 16
    let pad = remainder == 0 ? 0 : 16 - remainder
    let length = data.count + pad + 32

    var header: [UInt8] = [0x83, 0x70]
    header += be16(UInt16(length))
    header += [0x20, UInt8((pad << 4) | 0x06)]  // pad<<4 | ENCRYPTED_REQUEST

    var payload = be16(id) + data
    payload += (0..<pad).map { _ in UInt8.random(in: 0...255) }

    let hash = Crypto.sha256(header + payload)
    let encrypted = try Crypto.encryptCBC(key: key, payload)
    return header + encrypted + hash
  }

  /// Validate a received 8370 packet and return its application-level bytes:
  /// for a handshake response the raw 64-byte key material, for an encrypted
  /// response the decrypted inner (0x5A5A) packet.
  private func process(_ packet: [UInt8]) throws -> [UInt8] {
    guard packet.count >= 6, packet[0] == 0x83, packet[1] == 0x70 else {
      throw ProtocolError.badStartOfPacket
    }
    guard packet[4] == 0x20 else { throw ProtocolError.badStartOfPacket }

    let type = packet[5] & 0xF
    switch type {
    case 0x1:  // HANDSHAKE_RESPONSE
      guard packet.count >= 8 else { throw ProtocolError.invalidHandshake }
      return Array(packet[8...])  // 6 header + 2 packet id
    case 0x3:  // ENCRYPTED_RESPONSE
      guard let key = localKey else { throw ProtocolError.notAuthenticated }
      // 6-byte header + at least an empty encrypted body + 32-byte hash.
      guard packet.count >= 38 else { throw ProtocolError.shortPacket }
      let header = Array(packet[0..<6])
      let encrypted = Array(packet[6..<(packet.count - 32)])
      let receivedHash = Array(packet[(packet.count - 32)...])
      let decrypted = try Crypto.decryptCBC(key: key, encrypted)
      guard Crypto.sha256(header + decrypted) == receivedHash else {
        throw ProtocolError.hashMismatch
      }
      let pad = Int(header[5] >> 4)
      // Reject a body too short to hold the 2-byte id and the declared padding,
      // so a malformed (or hostile) packet can't slice out of bounds.
      guard decrypted.count >= 2 + pad else { throw ProtocolError.shortPacket }
      return pad > 0
        ? Array(decrypted[2..<(decrypted.count - pad)])
        : Array(decrypted[2...])
    case 0xF:  // ERROR
      throw ProtocolError.errorPacket
    default:
      throw ProtocolError.unexpectedPacketType(type)
    }
  }

  /// Wait for the pump to deliver the next complete packet. `timeout` bounds only
  /// this wait: it arms a separate timer task that posts a token-tagged event and
  /// leaves the pump alone. Every received byte therefore stays buffered
  /// across a timeout, so the stream stays in sync and a later read resumes
  /// cleanly, and a timer that fires just too late is ignored by every read but
  /// the one that armed it.
  private func readPacket(timeout: TimeInterval) async throws -> [UInt8] {
    let limit = try Duration(timeout: timeout)
    startPump()
    if let terminalError { throw terminalError }

    timeoutToken &+= 1
    let token = timeoutToken
    let timer = Task { [eventContinuation] in
      do {
        try await Task.sleep(for: limit)
      } catch {
        return
      }
      eventContinuation.yield(.timeout(token))
    }
    defer { timer.cancel() }

    while let event = await events.next() {
      switch event {
      case .packet(let packet):
        return packet
      case .timeout(let fired) where fired == token:
        throw TimeoutError()
      case .timeout:
        continue  // a stale timer armed by an earlier read
      case .ended(let error):
        terminalError = error
        // Cancelling a send closes the connection, which can read as the device closing it.
        try Task.checkCancellation()
        throw error
      }
    }
    // `next()` only returns nil once this task has been cancelled, and that kills
    // the stream for good, so nothing can be read from this connection again.
    terminalError = CancellationError()
    throw CancellationError()
  }

  /// Open the socket and start the single long-lived receive loop that feeds the
  /// event stream. Idempotent. Keeping one receive in flight — and never ending it
  /// when a reader times out — means bytes are never lost mid-stream, so the framing
  /// stays in sync across timeouts. The loop holds the connection, not `self`, so a
  /// dropped ``MideaConnection`` can still deinit while a receive is pending.
  private func startPump() {
    guard !isPumping, let connection else { return }
    isPumping = true
    mayBeOpen = true
    connection.start(queue: DispatchQueue(label: "MideaConnection"))
    Self.pump(connection, into: eventContinuation, version: version, frames: FrameBuffer())
  }

  /// Receive once, report every packet that completes, and go again until the stream ends.
  private static func pump(
    _ connection: NWConnection, into events: AsyncStream<Event>.Continuation, version: Int,
    frames: FrameBuffer
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      content, _, isComplete, error in
      var frames = frames
      if let content { frames.append(content) }
      while let packet = (version >= 3 ? frames.extractPacket() : frames.extractV2Packet()) {
        events.yield(.packet(packet))
      }
      if let error {
        events.yield(.ended(error))
      } else if isComplete {
        // A clean EOF is the peer closing the socket, not a malformed frame.
        events.yield(.ended(ProtocolError.connectionClosed))
      } else {
        pump(connection, into: events, version: version, frames: frames)
      }
    }
  }

  /// Send `data`, closing the connection if the task is cancelled first.
  private func writeRaw(_ data: [UInt8]) async throws {
    // A caller that skips connect() still needs the pump, both to open the socket
    // and to notice the peer closing it.
    startPump()
    guard let connection else { throw ProtocolError.connectionClosed }
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          connection.send(
            content: Data(data),
            completion: .contentProcessed { error in
              if let error {
                continuation.resume(throwing: error)
              } else {
                continuation.resume()
              }
            })
        }
      } onCancel: {
        connection.cancel()
      }
    } catch {
      // A send cut short by cancellation throws a network error, which reads as a drop.
      try Task.checkCancellation()
      throw error
    }
  }

  private func be16(_ value: UInt16) -> [UInt8] {
    withUnsafeBytes(of: value.bigEndian) { Array($0) }
  }
}
