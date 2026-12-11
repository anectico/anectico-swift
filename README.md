# Anectico for iOS

Person-centric product analytics, errors and crashes for iOS apps. One `distinctId` ties product
events, handled errors and crashes to the same person. Swift, no third-party dependencies,
iOS 15 and later.

This repository is a read-only mirror of the SDK. Pull requests are welcome; they are applied upstream and arrive here with the next release.

- [iOS guide](https://anectico.com/docs/instrument/ios)
- [iOS SDK reference](https://anectico.com/docs/reference/ios-sdk)
- [Changelog](CHANGELOG.md) · [Security policy](SECURITY.md) · [License](LICENSE)

## Install

In Xcode, choose **File → Add Package Dependencies…**, enter
`https://github.com/anectico/anectico-swift` and add the `Anectico` product. In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/anectico/anectico-swift", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Anectico", package: "anectico-swift")]),
],
```

Requires Xcode 15.3 (Swift 5.10) or later. macOS is not a supported platform; the package declares
it only so the SDK's own tests run on a Mac host.

## Configure

```swift
import Anectico

try Anectico.configure(
    AnecticoOptions(
        apiKey: "an_eu_<native-ingest-key>",
        captureApiKey: "an_eu_<mobile-capture-key>",
        environment: "production",
        release: "com.acme.Shop@2.4.1+318"
    )
)
```

The SDK derives its host from the key's region prefix; set `endpoint` only to override it. An app
passes only the keys it uses: `apiKey` (errors and crashes), `captureApiKey` (product events) and
`deliveryApiKey` with `projectId` (remote flags and surveys). Never ship server, read or
management keys in an app.

## Use

```swift
Anectico.identify("user_42", properties: ["plan": "pro"])
Anectico.capture("checkout_completed", properties: ["items": 3])
Anectico.captureError(error)

let result = await Anectico.flush()
print(result.accepted, result.dropped, result.pending)

if let flags = Anectico.flags {
    _ = try await flags.reload(keys: ["new-checkout"])
    let checkout = flags.boolean("new-checkout", fallback: false)
}
```

`Anectico.optOut()` withdraws product analytics and `Anectico.optIn()` renews it. See the
[reference](https://anectico.com/docs/reference/ios-sdk) for errors, crashes, surveys and delivery
results.
