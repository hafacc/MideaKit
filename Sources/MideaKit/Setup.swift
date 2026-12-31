import Foundation

/// Errors thrown by ``Setup``.
public enum SetupError: Error {
  /// LAN discovery found no devices to set up.
  case noDevicesFound
  /// Devices were discovered, but none could be set up; each failure says why.
  case noCredentialsObtained([SetupFailure])
  /// Devices were discovered, but none could be set up, and the cloud reported at
  /// least one of them as not registered to the given account.
  case notInAccount([SetupFailure])
  /// A version-3 device needs a cloud key, but setup ran without an account.
  case accountRequired
}

/// A discovered device that setup couldn't provision, and why.
public struct SetupFailure: Error {
  /// The device as discovered.
  public let device: DiscoveredDevice
  /// Why it failed: ``SetupError/accountRequired``, a ``CloudError`` from the key
  /// fetch, or the error from the local check, such as ``HandshakeError/rejected``
  /// or ``TimeoutError``.
  public let error: any Error
}

/// One-shot setup: discover devices on the LAN, fetch each version-3 device's
/// token/key from the cloud, verify every device with a local query, and return
/// credentials ready to store. Version-2 devices need no cloud token. This is the
/// only step that contacts the cloud.
///
/// Run it once with the MSmartHome account the devices are registered to, persist
/// the result (``DeviceCredentials`` is `Codable`), and from then on construct a
/// ``MideaClient`` from the stored credentials without touching the cloud again:
///
/// ```swift
/// let credentials = try await Setup.run(account: "you@example.com", password: "pw")
/// try JSONEncoder().encode(credentials).write(to: storeURL)
/// ```
///
/// A home with only version-2 devices can call ``run(devices:reconnectDelay:)`` with no account.
/// To set up devices found some other way, pass them as `devices`.
public enum Setup {
  typealias KeyPair = (token: [UInt8], key: [UInt8])

  /// Discover devices, fetch and verify their keys, and return credentials to store.
  ///
  /// Signs in to the SmartHome cloud (see ``SmartHomeCloud``) only if a version-3
  /// device is found; version-2 devices need no cloud.
  ///
  /// - Parameters:
  ///   - account: The MSmartHome account email the devices are registered to.
  ///   - password: The MSmartHome account password.
  ///   - devices: The devices to set up; `nil` runs ``Discovery`` with its defaults.
  ///   - reconnectDelay: Seconds to leave between closing a connection and opening the
  ///     next; zero or less turns it off.
  /// - Returns: Credentials for every device that could be set up, ready to
  ///   store. Best-effort: a device whose key can't be fetched or that fails
  ///   local verification is omitted rather than failing the whole run.
  /// - Throws: ``SetupError/noDevicesFound`` if discovery finds no devices,
  ///   ``CloudError/loginRejected(code:message:)`` if the cloud rejects the email or
  ///   password, ``SetupError/notInAccount(_:)`` if no device could be set up and
  ///   the cloud reported a device as not in the account, or
  ///   ``SetupError/noCredentialsObtained(_:)`` if no device could be set up for
  ///   another reason. If the task is cancelled, throws `CancellationError`.
  public static func run(
    account: String, password: String, devices: [DiscoveredDevice]? = nil,
    reconnectDelay: TimeInterval = 1
  ) async throws -> [DeviceCredentials] {
    try await run(
      cloud: SmartHomeCloud(account: account, password: password), devices: devices,
      reconnectDelay: reconnectDelay)
  }

  /// Discover and verify version-2 devices, which need no cloud account.
  ///
  /// Version-3 devices found along the way fail with ``SetupError/accountRequired``;
  /// use ``run(account:password:devices:reconnectDelay:)`` for them.
  ///
  /// - Parameters:
  ///   - devices: The devices to set up; `nil` runs ``Discovery`` with its defaults.
  ///   - reconnectDelay: Seconds to leave between closing a connection and opening the
  ///     next; zero or less turns it off.
  /// - Returns: Credentials for every version-2 device that answered, ready to store.
  /// - Throws: ``SetupError/noDevicesFound`` if discovery finds no devices, or
  ///   ``SetupError/noCredentialsObtained(_:)`` if none could be set up. If the task is
  ///   cancelled, throws `CancellationError`.
  public static func run(
    devices: [DiscoveredDevice]? = nil, reconnectDelay: TimeInterval = 1
  ) async throws -> [DeviceCredentials] {
    try await run(cloud: nil, devices: devices, reconnectDelay: reconnectDelay)
  }

  private static func run(
    cloud: SmartHomeCloud?, devices: [DiscoveredDevice]?, reconnectDelay: TimeInterval
  ) async throws -> [DeviceCredentials] {
    try await reportingCancellation {
      try await provision(devices, cloud: cloud, reconnectDelay: reconnectDelay)
    }
  }

  private static func provision(
    _ devices: [DiscoveredDevice]?, cloud: SmartHomeCloud?, reconnectDelay: TimeInterval
  ) async throws -> [DeviceCredentials] {
    guard !reconnectDelay.isNaN else { throw InvalidTimeoutError.notANumber }
    let devices: [DiscoveredDevice] =
      if let devices { devices } else { try await Discovery.discover() }
    guard !devices.isEmpty else { throw SetupError.noDevicesFound }

    let session: SmartHomeSession? =
      if let cloud, devices.contains(where: { $0.version >= 3 }) {
        try await cloud.login()
      } else {
        nil
      }

    // Each device's cloud lookup + local verification is independent, so
    // provision them concurrently: total latency is ~one device's worth rather
    // than the sum over all devices.
    let outcomes = await withTaskGroup(of: Result<DeviceCredentials, SetupFailure>.self) {
      group in
      for device in devices {
        group.addTask {
          do {
            return .success(
              try await credentials(
                for: device, session: session, reconnectDelay: reconnectDelay))
          } catch {
            return .failure(SetupFailure(device: device, error: error))
          }
        }
      }
      var collected: [Result<DeviceCredentials, SetupFailure>] = []
      for await outcome in group { collected.append(outcome) }
      return collected
    }
    // Devices cut short would otherwise look like ones that failed.
    try Task.checkCancellation()
    return try collect(outcomes)
  }

  /// Return the credentials obtained, or throw the error that explains why there are none.
  static func collect(_ outcomes: [Result<DeviceCredentials, SetupFailure>]) throws
    -> [DeviceCredentials]
  {
    var results: [DeviceCredentials] = []
    var failures: [SetupFailure] = []
    for outcome in outcomes {
      switch outcome {
      case .success(let credentials): results.append(credentials)
      case .failure(let failure): failures.append(failure)
      }
    }
    guard results.isEmpty else { return results }
    let notOwned = failures.contains {
      if case CloudError.notDeviceOwner = $0.error { true } else { false }
    }
    throw notOwned
      ? SetupError.notInAccount(failures) : SetupError.noCredentialsObtained(failures)
  }

  /// Fetch and check the credentials for one device.
  ///
  /// A version-3 device's key comes from the cloud through `session`. The cloud may
  /// file it under either byte order of the device id, and may answer for both with
  /// different pairs, so this fetches both and returns the one the device accepts. The
  /// second is checked `reconnectDelay` after the first's connection closes. A version-2
  /// device needs no session.
  ///
  /// - Parameters:
  ///   - device: The device, as discovered.
  ///   - session: A session from ``SmartHomeCloud/login()``; needed for version 3.
  ///   - reconnectDelay: Seconds to leave between closing a connection and opening the
  ///     next; zero or less turns it off.
  /// - Returns: Credentials the device answered a local query with, ready to store.
  /// - Throws: `CancellationError` if the task is cancelled,
  ///   ``SetupError/accountRequired`` for a version-3 device without a session, or else
  ///   the first of these that applies:
  ///   a local check error other than ``HandshakeError/rejected``, such as a timeout;
  ///   ``CloudError/notDeviceOwner(message:)``, if the device rejected no pair;
  ///   any other cloud error except ``CloudError/keyNotFound(udpid:)``;
  ///   ``HandshakeError/rejected``; ``CloudError/keyNotFound(udpid:)``.
  public static func credentials(
    for device: DiscoveredDevice, session: SmartHomeSession?, reconnectDelay: TimeInterval = 1
  ) async throws -> DeviceCredentials {
    try await reportingCancellation {
      guard device.version >= 3 else {
        return try await checked(
          DeviceCredentials(device: device), reconnectDelay: reconnectDelay)
      }
      guard let session else { throw SetupError.accountRequired }
      return try await acceptedCredentials(for: device, reconnectDelay: reconnectDelay) {
        try await session.cloud.getToken(session, deviceId: device.id, bigEndian: $0)
      }
    }
  }

  /// Fetch the pair for each byte order with `fetchPair`, which is passed whether it's
  /// big-endian, and return the one `device` accepts.
  static func acceptedCredentials(
    for device: DiscoveredDevice, reconnectDelay: TimeInterval,
    fetchPair: @escaping @Sendable (Bool) async throws -> KeyPair
  ) async throws -> DeviceCredentials {
    async let littleEndian = result { try await fetchPair(false) }
    async let bigEndian = result { try await fetchPair(true) }
    var cloudError: (any Error)?
    var checkError: (any Error)?
    var keyRejected = false
    for fetched in [await littleEndian, await bigEndian] {
      switch fetched {
      case .failure(let error):
        cloudError = moreTelling(error, than: cloudError)
      case .success(let pair):
        do {
          return try await checked(
            DeviceCredentials(device: device, token: pair.token, key: pair.key),
            reconnectDelay: reconnectDelay)
        } catch HandshakeError.rejected {
          keyRejected = true
        } catch {
          checkError = error
        }
      }
    }
    throw credentialsError(check: checkError, cloud: cloudError, keyRejected: keyRejected)
  }

  /// Pick the error ``credentials(for:session:reconnectDelay:)`` throws from the last
  /// non-rejection check error, the most telling cloud error and whether a key was
  /// rejected; at least one is set, since each pair either fails its fetch or its check.
  static func credentialsError(
    check: (any Error)?, cloud: (any Error)?, keyRejected: Bool
  ) -> any Error {
    if let check {
      return check
    } else if let cloud {
      // A pair the cloud returned for the other byte order shows the account owns
      // the device, so "not the owner" or "no key" here only means no key under this
      // order.
      switch cloud {
      case CloudError.notDeviceOwner, CloudError.keyNotFound:
        return keyRejected ? HandshakeError.rejected : cloud
      default:
        return cloud
      }
    } else {
      return HandshakeError.rejected
    }
  }

  /// Keep the cloud error that explains a failed fetch better: not being the owner
  /// first, a missing key last.
  static func moreTelling(_ error: any Error, than current: (any Error)?) -> any Error {
    guard let current else { return error }
    switch (error as? CloudError, current as? CloudError) {
    case (.notDeviceOwner?, _), (_, .keyNotFound?): return error
    default: return current
    }
  }

  private static func result(
    _ fetch: () async throws -> KeyPair
  ) async -> Result<KeyPair, any Error> {
    do {
      return .success(try await fetch())
    } catch {
      return .failure(error)
    }
  }

  /// Run `body`, throwing `CancellationError` in place of its error if the task was
  /// cancelled: the network layers report a cancellation as errors of their own.
  private static func reportingCancellation<T>(
    _ body: () async throws -> T
  ) async throws -> T {
    do {
      return try await body()
    } catch {
      try Task.checkCancellation()
      throw error
    }
  }

  /// Return `credentials` if the device answers a local query with them.
  private static func checked(
    _ credentials: DeviceCredentials, reconnectDelay: TimeInterval
  ) async throws -> DeviceCredentials {
    let client = MideaClient(credentials: credentials, reconnectDelay: reconnectDelay)
    do {
      _ = try await client.refresh()
      await client.disconnect()
      return credentials
    } catch {
      await client.disconnect()
      throw error
    }
  }
}
