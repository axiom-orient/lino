import Foundation
import Network

final class LoopbackCallback: @unchecked Sendable {
  private let queue = DispatchQueue(label: "Lino.LoopbackCallback")
  private let listener: NWListener
  private let expectedState: String
  private let callbackPath: String
  private let allowsStatelessDenial: Bool
  private let ready = AsyncThrowingStream<UInt16, Error>.makeStream(
    bufferingPolicy: .bufferingNewest(1))
  private let received = AsyncThrowingStream<URL, Error>.makeStream(
    bufferingPolicy: .bufferingNewest(1))
  // Network callbacks and this state are confined to queue.
  private var connections: [ObjectIdentifier: NWConnection] = [:]
  private enum State { case listening, accepted, closed }
  private var state: State = .listening

  init(state: String, allowsStatelessDenial: Bool = false) throws {
    expectedState = state
    self.allowsStatelessDenial = allowsStatelessDenial
    callbackPath = allowsStatelessDenial ? "/auth/callback/\(state)" : "/auth/callback"
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
    listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { connection.cancel(); return }
      self.accept(connection)
    }
    listener.start(queue: queue)
  }

  func redirectURI() async throws -> URL {
    let port = try await first(ready.stream, timeout: .seconds(5))
    guard let redirect = URL(string: "http://127.0.0.1:\(port)\(callbackPath)") else {
      throw MobileAIError.invalidConfiguration
    }
    return redirect
  }

  func callback() async throws -> URL {
    try await first(received.stream, timeout: .seconds(180))
  }

  func close() {
    queue.async {
      guard self.state != .closed else { return }
      self.state = .closed
      self.listener.cancel()
      for connection in self.connections.values { connection.cancel() }
      self.connections.removeAll()
      self.ready.continuation.finish()
      self.received.continuation.finish()
    }
  }

  private func listenerChanged(_ state: NWListener.State) {
    guard self.state != .closed else { return }
    switch state {
    case .ready:
      guard let port = listener.port else {
        ready.continuation.finish(throwing: MobileAIError.callbackUnavailable)
        return
      }
      ready.continuation.yield(port.rawValue)
      ready.continuation.finish()
    case .failed:
      ready.continuation.finish(throwing: MobileAIError.callbackUnavailable)
      received.continuation.finish(throwing: MobileAIError.callbackUnavailable)
    default:
      break
    }
  }

  private func accept(_ connection: NWConnection) {
    guard state == .listening, connections.count < 8 else { connection.cancel(); return }
    let id = ObjectIdentifier(connection)
    connections[id] = connection
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 8) { [weak self, weak connection] in
      guard let self, let connection, self.connections[id] === connection else { return }
      self.connections.removeValue(forKey: id)?.cancel()
    }
    receive(on: connection, buffered: Data())
  }

  private func receive(on connection: NWConnection, buffered: Data) {
    let id = ObjectIdentifier(connection)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) {
      [weak self] data, _, done, error in
      guard let self, self.connections[id] != nil else { return }
      guard error == nil, let data, buffered.count + data.count <= 16_384 else {
        self.respond(on: connection, callback: nil)
        return
      }
      let request = buffered + data
      if request.range(of: Data([13, 10, 13, 10])) == nil && !done {
        self.receive(on: connection, buffered: request)
        return
      }
      let selected = self.state == .listening ? self.callbackURL(from: request) : nil
      if selected != nil { self.state = .accepted }
      self.respond(on: connection, callback: selected)
    }
  }

  private func callbackURL(from request: Data) -> URL? {
    guard let header = request.range(of: Data([13, 10, 13, 10])),
      let port = listener.port,
      let requestLine = String(data: request.prefix(upTo: header.lowerBound), encoding: .utf8)?
        .split(separator: "\r\n", omittingEmptySubsequences: true).first
    else { return nil }
    let fields = requestLine.split(separator: " ")
    guard fields.count == 3, fields[0] == "GET", fields[2].hasPrefix("HTTP/1."),
      fields[1].hasPrefix("\(callbackPath)?"),
      let components = URLComponents(string: "http://127.0.0.1:\(port.rawValue)\(fields[1])"),
      components.path == callbackPath, components.fragment == nil,
      let items = components.queryItems
    else {
      return nil
    }
    let states = items.filter { $0.name == "state" }.map(\.value)
    let statelessDenial =
      allowsStatelessDenial && states.isEmpty
      && items.filter { $0.name == "error" }.map(\.value) == ["access_denied"]
      && !items.contains { $0.name == "code" }
    guard states == [expectedState] || statelessDenial else { return nil }
    return components.url
  }

  private func respond(on connection: NWConnection, callback: URL?) {
    let status = callback == nil ? "400 Bad Request" : "200 OK"
    let body =
      callback == nil ? "Invalid sign-in callback." : "Request received. Return to your app."
    let message =
      "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n"
      + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
      + "Connection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    connection.send(
      content: Data(message.utf8),
      completion: .contentProcessed { [weak self] _ in
        self?.connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
      })
    if let callback {
      received.continuation.yield(callback)
      received.continuation.finish()
    }
  }

  private func first<T: Sendable>(_ stream: AsyncThrowingStream<T, Error>, timeout: Duration)
    async throws -> T
  {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask {
        var iterator = stream.makeAsyncIterator()
        guard let value = try await iterator.next() else {
          try Task.checkCancellation()
          throw MobileAIError.callbackUnavailable
        }
        return value
      }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw MobileAIError.authorizationTimedOut
      }
      defer { group.cancelAll() }
      guard let value = try await group.next() else { throw MobileAIError.callbackUnavailable }
      try Task.checkCancellation()
      return value
    }
  }
}
