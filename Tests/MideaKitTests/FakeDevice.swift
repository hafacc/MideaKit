import Darwin
import Foundation
import Network

@testable import MideaKit

/// A loopback stand-in for a version-2 device: it listens on an ephemeral port of
/// 127.0.0.1 and runs `handler` once per inbound connection, closing that connection
/// when the handler returns.
struct FakeDevice {
  let port: UInt16
  private let acceptLoop: Task<Void, Never>

  static func start(
    _ handler: @escaping @Sendable (NetworkConnection<TCP>) async throws -> Void
  ) async throws -> FakeDevice {
    // Listening on every address would let another program's listener on 127.0.0.1 with
    // the same port take the connections.
    let listener = try NetworkListener<TCP>(
      using: .parameters { TCP() }.localEndpoint(.hostPort(host: "127.0.0.1", port: .any)))
    let acceptLoop = Task<Void, Never> {
      _ = try? await listener.run { connection in
        try await handler(connection)
      }
    }
    // The port is only assigned once `run` has brought the listener up.
    for _ in 0..<150 {
      if let port = listener.port, port.rawValue != 0 {
        // An earlier test may have closed a connection to a device on the same port.
        LastClosed.forget(port: port.rawValue)
        return FakeDevice(port: port.rawValue, acceptLoop: acceptLoop)
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    acceptLoop.cancel()
    throw FakeDeviceError.neverListened
  }

  /// A port that refuses connections. It's closed rather than held, since a held one
  /// never answers; see ``SilentPort``.
  static func closedPort() async throws -> UInt16 {
    let device = try await start { _ in }
    device.stop()
    try await Task.sleep(for: .milliseconds(200))
    return device.port
  }

  func stop() {
    acceptLoop.cancel()
  }
}

/// A port of 127.0.0.1 that never answers: macOS ignores connections to a port that is
/// bound but not listening.
struct SilentPort {
  let number: UInt16
  private let descriptor: Int32

  init() throws {
    descriptor = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { [descriptor] pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
        bind(descriptor, generic, length) == 0
          && getsockname(descriptor, generic, &length) == 0
      }
    }
    guard bound else { throw FakeDeviceError.neverBound }
    number = UInt16(bigEndian: address.sin_port)
    LastClosed.forget(port: number)
  }

  func close() {
    Darwin.close(descriptor)
  }
}

enum FakeDeviceError: Error {
  case neverListened
  case neverBound
}

extension LastClosed {
  static func forget(port: UInt16) {
    times.withLock { $0[Address(host: "127.0.0.1", port: port)] = nil }
  }
}
