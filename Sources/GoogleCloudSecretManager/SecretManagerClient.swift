import AsyncHTTPClient
import Foundation
import GoogleCloudAuth
import NIOCore
import NIOFoundationCompat
import NIOHTTP1

/// A minimal GCP Secret Manager client: `accessSecretVersion` over the v1 REST API.
///
/// Auth comes from an injected `Provider`, so the caller decides the identity per client — pass a
/// `ServiceAccountImpersonationProvider` to read a secret as an impersonated service account
/// (the multi-tenant model: the tenant SA, not the host, holds `secretAccessor` on the secret).
/// Build one client per call like the other Google clients; identity must never be process-global.
///
/// Secret Manager has no service-specific OAuth scope — tokens must carry `cloud-platform`.
public final class SecretManagerClient: Sendable {

  let authorization: Authorization
  let client: HTTPClient
  let baseURL: String

  /// Creates a client against the production endpoint.
  ///
  /// - Parameter authorizationProvider: The auth provider used to mint access tokens. Defaults to
  ///   `DefaultProvider.shared` (process-wide ADC / Workload Identity). Pass a per-call provider
  ///   (e.g. a `ServiceAccountImpersonationProvider`) to act as a different identity for the
  ///   lifetime of this client.
  public convenience init(authorizationProvider: GoogleCloudAuth.Provider = DefaultProvider.shared)
  {
    self.init(
      authorizationProvider: authorizationProvider,
      baseURL: "https://secretmanager.googleapis.com")
  }

  /// `baseURL` is the seam for tests to point at a local mock server.
  init(authorizationProvider: GoogleCloudAuth.Provider, baseURL: String) {
    self.authorization = Authorization(
      scopes: ["https://www.googleapis.com/auth/cloud-platform"],
      provider: authorizationProvider,
      eventLoopGroup: .singletonMultiThreadedEventLoopGroup)

    self.client = HTTPClient(eventLoopGroupProvider: .shared(.singletonMultiThreadedEventLoopGroup))
    self.baseURL = baseURL
  }

  deinit {
    let client = self.client
    let authorization = self.authorization
    Task.detached {
      try? await client.shutdown()
      try? await authorization.shutdown()
    }
  }

  // MARK: - Errors

  public struct UnparsableRemoteError: Error {

    public let statusCode: UInt
    public let description: String
  }

  public struct RemoteError: Error, Decodable, CustomStringConvertible {

    public let code: Int
    public let message: String

    public var description: String {
      "Secret Manager error \(code): \(message)"
    }

    // MARK: - Decodable

    private enum RootCodingKeys: String, CodingKey {
      case error = "error"
    }

    private enum CodingKeys: String, CodingKey {
      case code = "code"
      case message = "message"
    }

    public init(from decoder: Decoder) throws {
      let rootContainer = try decoder.container(keyedBy: RootCodingKeys.self)
      let container = try rootContainer.nestedContainer(keyedBy: CodingKeys.self, forKey: .error)

      self.code = try container.decode(Int.self, forKey: .code)
      self.message = try container.decode(String.self, forKey: .message)
    }
  }

  /// Errors about the secret's stored payload. Carries the resource name only — never the content.
  public enum PayloadError: Error, CustomStringConvertible {
    case undecodableBase64(name: String)

    public var description: String {
      switch self {
      case .undecodableBase64(let name):
        "Secret Manager returned a payload for \(name) that is not decodable base64"
      }
    }
  }

  // MARK: - Requests

  /// Accesses a secret version and returns its decoded payload bytes.
  ///
  /// - Parameter name: A full version resource name:
  ///   `projects/<project>/secrets/<secret>/versions/<version|latest>`.
  public func accessSecretVersion(_ name: String) async throws -> Data {
    var request = HTTPClientRequest(url: baseURL + "/v1/" + name + ":access")
    request.method = .GET

    let accessToken = try await authorization.accessToken()
    request.headers.add(name: "Authorization", value: "Bearer " + accessToken)

    let response = try await client.execute(request, timeout: .seconds(30))

    switch response.status {
    case .ok:
      // Secret payloads cap at 64 KiB; 1 MB leaves headroom for the envelope and base64 overhead.
      let body = try await response.body.collect(upTo: 1024 * 1024)
      let envelope = try JSONDecoder().decode(AccessResponse.self, from: Data(buffer: body))
      guard let payload = Data(base64Encoded: envelope.payload.data) else {
        throw PayloadError.undecodableBase64(name: name)
      }
      return payload
    default:
      let responseBody = try await response.body.collect(upTo: 1024 * 10)  // 10 KB

      let remoteError: RemoteError
      do {
        remoteError = try JSONDecoder().decode(RemoteError.self, from: Data(buffer: responseBody))
      } catch {
        throw UnparsableRemoteError(
          statusCode: response.status.code, description: String(buffer: responseBody))
      }
      throw remoteError
    }
  }

  private struct AccessResponse: Decodable {

    struct Payload: Decodable {
      let data: String
    }

    let name: String
    let payload: Payload
  }
}
