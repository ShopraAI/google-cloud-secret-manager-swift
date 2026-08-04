import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

// @testable for GoogleCloudAuth too: `Session`'s memberwise init is internal, and the stub
// provider must mint one. Fine here — tests always build in debug, where testability is on.
@testable import GoogleCloudAuth
@testable import GoogleCloudSecretManager

@Suite struct SecretManagerClientTests {

  @Test func accessSecretVersionShouldReturnDecodedPayload() async throws {
    let secretJSON = #"{"user":"vip-user","password":"vip-password"}"#
    let base64 = Data(secretJSON.utf8).base64EncodedString()
    let server = try await MockSecretManagerServer(
      response: """
        {
            "name": "projects/p/secrets/s/versions/1",
            "payload": {"data": "\(base64)"}
        }
        """
    )
    defer { server.stop() }

    let client = SecretManagerClient(
      authorizationProvider: StaticTokenProvider(accessToken: "test-token"),
      baseURL: server.url)

    let payload = try await client.accessSecretVersion("projects/p/secrets/s/versions/latest")

    #expect(String(decoding: payload, as: UTF8.self) == secretJSON)

    let request = try #require(server.lastRequest())
    #expect(request.method == .GET)
    #expect(request.uri == "/v1/projects/p/secrets/s/versions/latest:access")
    #expect(request.headers.first(name: "Authorization") == "Bearer test-token")
  }

  @Test func accessSecretVersionShouldThrowRemoteErrorForErrorEnvelope() async throws {
    let server = try await MockSecretManagerServer(
      statusCode: .forbidden,
      response: """
        {
            "error": {
                "code": 403,
                "message": "Permission denied on secret",
                "status": "PERMISSION_DENIED"
            }
        }
        """
    )
    defer { server.stop() }

    let client = SecretManagerClient(
      authorizationProvider: StaticTokenProvider(accessToken: "test-token"),
      baseURL: server.url)

    do {
      _ = try await client.accessSecretVersion("projects/p/secrets/s/versions/latest")
      Issue.record("Expected RemoteError")
    } catch let error as SecretManagerClient.RemoteError {
      #expect(error.code == 403)
      #expect(error.message == "Permission denied on secret")
    }
  }

  @Test func accessSecretVersionShouldThrowPayloadErrorForUndecodableBase64() async throws {
    let server = try await MockSecretManagerServer(
      response: """
        {
            "name": "projects/p/secrets/s/versions/1",
            "payload": {"data": "not!!valid@@base64"}
        }
        """
    )
    defer { server.stop() }

    let client = SecretManagerClient(
      authorizationProvider: StaticTokenProvider(accessToken: "test-token"),
      baseURL: server.url)

    do {
      _ = try await client.accessSecretVersion("projects/p/secrets/s/versions/latest")
      Issue.record("Expected PayloadError")
    } catch let error as SecretManagerClient.PayloadError {
      // The error names the ref and never echoes payload content.
      #expect("\(error)".contains("projects/p/secrets/s/versions/latest"))
      #expect(!"\(error)".contains("base64,"))
    }
  }

  @Test func accessSecretVersionShouldThrowUnparsableRemoteErrorForNonJSONBody() async throws {
    let server = try await MockSecretManagerServer(
      statusCode: .internalServerError,
      response: "upstream exploded"
    )
    defer { server.stop() }

    let client = SecretManagerClient(
      authorizationProvider: StaticTokenProvider(accessToken: "test-token"),
      baseURL: server.url)

    do {
      _ = try await client.accessSecretVersion("projects/p/secrets/s/versions/latest")
      Issue.record("Expected UnparsableRemoteError")
    } catch let error as SecretManagerClient.UnparsableRemoteError {
      #expect(error.statusCode == 500)
      #expect(error.description == "upstream exploded")
    }
  }
}

// MARK: - Static token provider

private actor StaticTokenProvider: Provider {
  let accessToken: String

  init(accessToken: String) {
    self.accessToken = accessToken
  }

  nonisolated func createSession(scopes: [Scope], eventLoopGroup: EventLoopGroup) async throws
    -> Session
  {
    Session(
      accessToken: accessToken,
      expiration: .absolute(Date().addingTimeInterval(3600))
    )
  }

  func shutdown() async throws {}
}

// MARK: - Mock server

/// A one-shot local HTTP server standing in for secretmanager.googleapis.com, recording each
/// request head so tests can assert the path, method, and auth header the client sent.
private final class MockSecretManagerServer: Sendable {

  let url: String
  private let channel: any Channel
  private let eventLoopGroup: MultiThreadedEventLoopGroup
  private let recordedRequests: NIOLockedValueBox<[HTTPRequestHead]>

  init(statusCode: HTTPResponseStatus = .ok, response: String) async throws {
    let recordedRequests = NIOLockedValueBox<[HTTPRequestHead]>([])

    final class HTTPHandler: ChannelInboundHandler {

      typealias InboundIn = HTTPServerRequestPart

      let statusCode: HTTPResponseStatus
      let response: String
      let recordedRequests: NIOLockedValueBox<[HTTPRequestHead]>

      init(
        statusCode: HTTPResponseStatus, response: String,
        recordedRequests: NIOLockedValueBox<[HTTPRequestHead]>
      ) {
        self.statusCode = statusCode
        self.response = response
        self.recordedRequests = recordedRequests
      }

      func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let reqPart = unwrapInboundIn(data)
        let channel = context.channel

        switch reqPart {
        case .head(let head):
          recordedRequests.withLockedValue { $0.append(head) }
        case .body:
          break
        case .end:
          var head = HTTPResponseHead(version: .http1_1, status: statusCode)
          head.headers.add(name: "Content-Type", value: "application/json")
          _ = channel.write(HTTPServerResponsePart.head(head))
          var outputBuffer = channel.allocator.buffer(capacity: response.utf8.count)
          outputBuffer.writeString(response)
          _ = channel.write(HTTPServerResponsePart.body(.byteBuffer(outputBuffer)))
          channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
            channel.close(promise: nil)
          }
        }
      }
    }

    let host = "127.0.0.1"
    let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let bootstrap = ServerBootstrap(group: eventLoopGroup)
      .serverChannelOption(ChannelOptions.backlog, value: 256)
      .serverChannelOption(
        ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1
      )
      .childChannelInitializer { channel in
        channel.pipeline.configureHTTPServerPipeline().flatMap { _ in
          channel.pipeline.addHandler(
            HTTPHandler(
              statusCode: statusCode, response: response, recordedRequests: recordedRequests))
        }
      }
      .childChannelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
      .childChannelOption(
        ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1
      )

    // Bind to an ephemeral port so parallel test runs never collide.
    let channel = try await bootstrap.bind(host: host, port: 0).get()
    guard let port = channel.localAddress?.port else {
      throw MockServerError.noLocalAddress
    }

    self.url = "http://\(host):\(port)"
    self.channel = channel
    self.eventLoopGroup = eventLoopGroup
    self.recordedRequests = recordedRequests
  }

  enum MockServerError: Error {
    case noLocalAddress
  }

  func lastRequest() -> HTTPRequestHead? {
    recordedRequests.withLockedValue { $0.last }
  }

  func stop() {
    try? channel.close().wait()
    try? eventLoopGroup.syncShutdownGracefully()
  }
}
