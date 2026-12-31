import Foundation
import Network

/// High-level local control of one air conditioner.
///
/// Holds a persistent authenticated connection and reuses it across calls, so
/// repeated ``refresh()`` polls are cheap (a single query/response, no
/// handshake). The connection is re-established lazily when absent, expired, or
/// after a failed call.
///
/// The device accepts one connection at a time and may take about a second to free it.
/// So a new connection waits until `reconnectDelay` has passed since this process last
/// closed one to the same host and port, whichever client closed it, or gave up on one
/// that wasn't refused. The wait isn't part of `connectTimeout`. The default of one
/// second isn't measured.
///
/// If a timeout or the delay is NaN, calls throw ``InvalidTimeoutError/notANumber``.
///
/// If an open connection drops, the call reconnects and sends again once, except as
/// noted on ``toggleDisplay(beep:)``. If opening a connection fails or times out, the
/// call throws at once, and trying again is up to the app: wait 1 second first, then 2
/// seconds. Trying again won't help after ``HandshakeError/rejected``. If it still
/// fails, the device may have a new address, which ``Discovery`` can find.
///
/// Being an actor, it can be held from any context — the main actor included —
/// and its work runs on its own executor rather than the caller's. Calls on one
/// client are serialized in the order they're made, so overlapping calls from a
/// polling timer, a UI action, and anywhere else are safe: each waits for the
/// one before it to finish on the single connection, and a call queued behind a
/// slow one only starts its own timeout once its turn comes.
///
/// Version-3 devices use a token/key handshake; version-2 devices use an
/// unauthenticated `0x5A5A` transport with no handshake. The client selects the
/// right one from the credentials' `version`.
///
/// Construct it from the ``DeviceCredentials`` that ``Setup/run(account:password:devices:reconnectDelay:)``
/// returns, then reuse the instance:
///
/// ```swift
/// import MideaKit
///
/// // One-time setup contacts the cloud to fetch each device's key:
/// let credentials = try await Setup.run(account: "you@example.com", password: "pw").first!
///
/// // Everything after is local. Persist the credentials and reuse the client:
/// let client = MideaClient(credentials: credentials)
/// let state = try await client.refresh()
/// print(state.targetTemperature, state.mode)  // e.g. 22.0 cool
///
/// // Change only the fields you set; the rest carry over from current state:
/// _ = try await client.apply { set in
///   set.powerOn = true
///   set.targetTemperature = 22
///   set.mode = .cool
/// }
/// ```
public actor MideaClient {
  private let host: String
  private let port: UInt16
  private let deviceId: UInt64
  private let version: Int
  private let token: [UInt8]
  private let key: [UInt8]
  private let connectTimeout: TimeInterval
  private let readTimeout: TimeInterval
  private let reconnectDelay: TimeInterval

  private var connection: MideaConnection?
  private var authenticatedAt: Date?

  // Each arriving call waits on this before it runs, so calls take the connection in turn.
  private var queueTail: Task<Void, Never>?

  // Re-authenticate before the device's ~12h session key expires.
  private let sessionLifetime: TimeInterval = 11 * 3600

  // After auth the device needs a beat before it answers queries. Rather than a
  // flat wait, send one getState and proceed the instant its reply lands. A brief
  // floor avoids querying at the very instant auth completes.
  private let warmUpFloor: Duration = .milliseconds(200)

  /// Create a client for a device, given the address and keys obtained during
  /// setup. When you have stored ``DeviceCredentials``, prefer
  /// ``init(credentials:connectTimeout:readTimeout:reconnectDelay:)``.
  ///
  /// - Parameters:
  ///   - host: The device's IP address or hostname.
  ///   - port: The device's control port.
  ///   - deviceId: The device's numeric id.
  ///   - version: The device's LAN protocol version (2 or 3). Version 3 performs
  ///     the token/key handshake; version 2 uses the unauthenticated transport and
  ///     ignores `token`/`key`.
  ///   - token: The authentication token bytes (empty for version 2).
  ///   - key: The session key bytes (empty for version 2).
  ///   - connectTimeout: Seconds to wait for a connection to open.
  ///   - readTimeout: Seconds each read from the device may wait.
  ///   - reconnectDelay: Seconds to leave between closing a connection and opening the
  ///     next; zero or less turns it off.
  public init(
    host: String, port: UInt16, deviceId: UInt64, version: Int, token: [UInt8], key: [UInt8],
    connectTimeout: TimeInterval = 6, readTimeout: TimeInterval = 8,
    reconnectDelay: TimeInterval = 1
  ) {
    self.host = host
    self.port = port
    self.deviceId = deviceId
    self.version = version
    self.token = token
    self.key = key
    self.connectTimeout = connectTimeout
    self.readTimeout = readTimeout
    self.reconnectDelay = reconnectDelay
  }

  /// Run `body` with a client built from `credentials`, disconnecting when it
  /// returns or throws — the scoped equivalent of pairing a client with a
  /// trailing `await client.disconnect()`.
  ///
  /// ```swift
  /// let state = try await MideaClient.withSession(credentials: creds) { client in
  ///   try await client.refresh()
  /// }
  /// ```
  ///
  /// `body` runs on the caller's actor, so it can reach the caller's own state
  /// directly; the client's work still happens on the client's executor.
  ///
  /// - Parameters:
  ///   - credentials: The stored credentials for the device.
  ///   - connectTimeout: Seconds to wait for a connection to open.
  ///   - readTimeout: Seconds each read from the device may wait.
  ///   - reconnectDelay: Seconds to leave between closing a connection and opening the
  ///     next; zero or less turns it off.
  ///   - body: A closure run with the client; it connects lazily on first use.
  /// - Returns: Whatever `body` returns.
  public static nonisolated(nonsending) func withSession<T>(
    credentials: DeviceCredentials, connectTimeout: TimeInterval = 6,
    readTimeout: TimeInterval = 8, reconnectDelay: TimeInterval = 1,
    _ body: (MideaClient) async throws -> T
  ) async rethrows -> T {
    let client = MideaClient(
      credentials: credentials, connectTimeout: connectTimeout, readTimeout: readTimeout,
      reconnectDelay: reconnectDelay)
    do {
      let result = try await body(client)
      await client.disconnect()
      return result
    } catch {
      await client.disconnect()
      throw error
    }
  }

  /// Eagerly establish the connection (optional; calls connect lazily anyway).
  public func connect() async throws {
    try await serialized {
      try await ensureConnected()
    }
  }

  /// Close the live connection and drop the cached session, if any. The next
  /// call reconnects lazily. Like every call it waits its turn, so a disconnect
  /// issued during a refresh closes the socket once that refresh is done rather
  /// than mid-frame.
  public func disconnect() async {
    // A task of its own, so that a cancelled caller still closes the socket, and only in
    // turn. It starts at once to keep the caller's place in line.
    await Task.immediate { try? await serialized { dropConnection() } }.value
  }

  /// Query and return the device's current state.
  ///
  /// - Returns: The device's current state.
  /// - Throws: ``TimeoutError`` if the device doesn't answer in time,
  ///   ``HandshakeError/rejected`` if the token/key is wrong, a ``ProtocolError``
  ///   if the exchange fails, or a network error if the device can't be reached.
  public func refresh() async throws -> ACState {
    try await serialized {
      try await withConnection { connection in
        try await connection.sendApplicationFrame(Command.getState())
        return try await self.readState(connection)
      }
    }
  }

  /// Send a fully specified ``SetState`` to the device and return the resulting
  /// state. Use the closure form of `apply` to change only some fields.
  ///
  /// - Parameter set: The complete state to send to the device.
  /// - Returns: The device's state after applying the change.
  /// - Throws: ``SetStateError/targetTemperatureNotANumber`` if the target temperature
  ///   is NaN, or the same errors as ``refresh()``.
  public func apply(_ set: SetState) async throws -> ACState {
    let command = try set.encode()
    return try await serialized {
      try await withConnection { connection in
        try await connection.sendApplicationFrame(command)
        return try await self.readState(connection)
      }
    }
  }

  /// Toggle the LED display and return the resulting state.
  ///
  /// This is a relative change, so unlike the other calls it is never sent twice: a
  /// lost reply throws. If the connection is found closed before the toggle is sent, the
  /// call still reconnects once. A call that throws may still have toggled the display:
  /// before repeating it, wait and check ``ACState/displayOn`` with ``refresh()``, since
  /// the first reading may be old.
  ///
  /// - Parameter beep: Whether the unit beeps to acknowledge the command.
  /// - Returns: The device's state after toggling the display.
  /// - Throws: The same errors as ``refresh()``.
  public func toggleDisplay(beep: Bool = true) async throws -> ACState {
    try await serialized {
      try await withConnection(resend: false) { connection in
        try await connection.sendApplicationFrame(Command.toggleDisplay(beep: beep))
        return try await self.readState(connection)
      }
    }
  }

  /// Read the current state, apply a change on top of it, and send it back —
  /// all on the live connection. Only the fields you set in `change` differ from
  /// the device's current state; everything else carries over.
  ///
  /// ```swift
  /// let state = try await client.apply { set in
  ///   set.powerOn = true
  ///   set.targetTemperature = 21.5
  ///   set.fanSpeed = .auto
  /// }
  /// ```
  ///
  /// The device can keep reporting its old state for a while after a change, so a
  /// second `apply` soon after can undo the first. Put changes made close together in
  /// one `apply`.
  ///
  /// If the connection drops, the same values are sent again, so a relative change
  /// (such as raising the temperature by one) isn't applied twice. A call that throws
  /// may still have applied the change: before repeating a relative one, wait and check
  /// with ``refresh()``, since the first reading may be old.
  ///
  /// - Parameter change: A closure that mutates a ``SetState`` seeded from the
  ///   device's current state.
  /// - Returns: The device's state after applying the change.
  /// - Throws: ``SetStateError/targetTemperatureNotANumber`` if the target temperature
  ///   is NaN, or the same errors as ``refresh()``.
  public func apply(_ change: sending (inout SetState) -> Void) async throws -> ACState {
    try await serialized {
      // The first attempt may reach the device and lose only its reply, so a retry resends the
      // same state: running `change` on the new state would apply a relative edit twice.
      var changed: SetState?
      return try await withConnection { connection in
        let set: SetState
        if let changed {
          set = changed
        } else {
          try await connection.sendApplicationFrame(Command.getState())
          var seeded = SetState(from: try await self.readState(connection))
          change(&seeded)
          changed = seeded
          set = seeded
        }
        let command = try set.encode()
        // A report pushed since the state was read would pass for the change's reply.
        try await connection.discardBufferedPackets()
        try await connection.sendApplicationFrame(command)
        return try await self.readState(connection)
      }
    }
  }

  /// Run `operation` once every call made before it has finished. A call whose
  /// task is cancelled while it waits its turn throws `CancellationError` at once,
  /// without ever touching the device; the calls behind it keep waiting their turn.
  ///
  /// Only public entry points go through here — a queued operation calling
  /// another one would wait on itself.
  private func serialized<T>(_ operation: () async throws -> T) async throws -> T {
    let predecessor = queueTail
    // The place in line has to be taken before the first suspension, to preserve arrival order.
    let (turn, release) = AsyncStream<Void>.makeStream()
    let (ready, start) = AsyncStream<Void>.makeStream()
    queueTail = Task {
      await predecessor?.value
      start.finish()
      for await _ in turn {}
    }
    defer { release.finish() }

    // Unlike waiting on `predecessor`, this ends early when the task is cancelled.
    for await _ in ready {}
    try Task.checkCancellation()
    return try await operation()
  }

  private func dropConnection() {
    connection?.disconnect()
    connection = nil
    authenticatedAt = nil
  }

  /// Open the connection unless a live one is already open. This makes one attempt:
  /// only the app knows how long it can wait for another. A device still freeing an
  /// earlier connection could refuse it, so that is waited out first.
  private func ensureConnected() async throws {
    // Otherwise the first read would throw this, after its request was sent.
    _ = try Duration(timeout: readTimeout)
    if connection != nil, let authenticatedAt,
      Date().timeIntervalSince(authenticatedAt) < sessionLifetime
    {
      return
    }
    dropConnection()
    try await LastClosed.wait(
      Duration(timeout: reconnectDelay), after: LastClosed.Address(host: host, port: port))
    let connection = MideaConnection(host: host, port: port, deviceId: deviceId, version: version)
    do {
      try await connection.connect(timeout: connectTimeout)
      if version >= 3 {
        // V2 has no handshake, so no post-auth warm-up either.
        try await connection.authenticate(token: token, key: key, timeout: readTimeout)
        try await warmUp(connection)
      }
      // A cancel that lands as the last reply arrives ends the connection's reads for good.
      try Task.checkCancellation()
    } catch {
      connection.disconnect()  // don't leak the half-open socket
      throw error
    }
    self.connection = connection
    self.authenticatedAt = Date()
  }

  /// Wait until the freshly authenticated device will answer queries: send one
  /// getState and consume its reply, returning the moment it lands. getState is
  /// idempotent, so the lone probe is harmless. The reply is read with the normal
  /// timeout and fully consumed here — not read with a short ceiling and abandoned
  /// — so a slow unit's late answer can't linger in the buffer and desync every
  /// later request from its response. If the probe fails, the first real call
  /// surfaces the failure; only cancellation is thrown from here.
  private func warmUp(_ connection: MideaConnection) async throws {
    try await Task.sleep(for: warmUpFloor)
    do {
      try await connection.sendApplicationFrame(Command.getState())
      _ = try await connection.readApplicationFrame(timeout: readTimeout)
    } catch {
      try Task.checkCancellation()
    }
  }

  /// Run an operation on the live connection. If the connection drops (e.g. the
  /// device closed it while idle), reconnect and try once more; if the reconnect
  /// fails, throw its error. With `resend` false, for a relative command that must not
  /// apply twice, `operation` never runs twice, but a connection found closed before it
  /// starts is still reopened. Protocol, auth, and timeout errors are surfaced
  /// immediately.
  private func withConnection<T>(
    resend: Bool = true, _ operation: (MideaConnection) async throws -> T
  ) async throws -> T {
    var canReconnect = true
    while true {
      try await ensureConnected()
      guard let connection else { throw ProtocolError.notAuthenticated }
      var started = false
      do {
        try await connection.discardBufferedPackets()
        started = true
        let result = try await operation(connection)
        // As in `ensureConnected`, the connection is dead even though the reply arrived.
        try Task.checkCancellation()
        return result
      } catch {
        // Any failure may have left the stream mid-frame, so drop the connection;
        // the next call reconnects cleanly.
        dropConnection()
        guard canReconnect, resend || !started, Self.isDrop(error) else { throw error }
        canReconnect = false
      }
    }
  }

  /// Whether `error` means an open connection dropped: the peer closed the socket, or
  /// the network layer faulted.
  private static func isDrop(_ error: Error) -> Bool {
    if case ProtocolError.connectionClosed = error { return true }
    return error is NWError
  }

  private func readState(_ connection: MideaConnection) async throws -> ACState {
    // Skip any unsolicited non-state frames until a 0xC0 state response.
    for _ in 0..<4 {
      let frame = try await connection.readApplicationFrame(timeout: readTimeout)
      if let state = try ACState.parse(frame: frame) { return state }
    }
    throw ProtocolError.noStateResponse
  }
}
