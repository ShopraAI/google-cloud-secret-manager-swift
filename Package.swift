// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "google-cloud-secret-manager",
  platforms: [
    .macOS(.v15)
  ],
  products: [
    .library(name: "GoogleCloudSecretManager", targets: ["GoogleCloudSecretManager"])
  ],
  dependencies: [
    // Range (not exact) so this package composes with consumers that pin the auth fork
    // exactly — today's 0.1.1 pins and the pending 1.2.x re-tag both fall inside it.
    .package(url: "https://github.com/ShopraAI/google-cloud-auth-swift.git", "0.1.1"..<"2.0.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.34.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
  ],
  targets: [
    .target(
      name: "GoogleCloudSecretManager",
      dependencies: [
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "GoogleCloudAuth", package: "google-cloud-auth-swift"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
      ]
    ),
    .testTarget(
      name: "GoogleCloudSecretManagerTests",
      dependencies: [
        "GoogleCloudSecretManager",
        .product(name: "GoogleCloudAuth", package: "google-cloud-auth-swift"),
        .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ]
    ),
  ]
)
