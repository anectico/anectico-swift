# Changelog

All notable changes to the Anectico iOS SDK are recorded here. The SDK follows
[Semantic Versioning](https://semver.org/); after 1.0.0, a breaking change to the public API needs a
new major version.

## 1.0.0

First public release. The public API is the surface documented in the
[iOS SDK reference](https://anectico.com/docs/reference/ios-sdk).

- Supports iOS 15 and later. macOS is not a supported platform.
- Configure with `Anectico.configure(_:)` and `AnecticoOptions`. The ingest host is derived from the
  key's region prefix, and one `endpoint` option overrides it.
- Separate keys for each job: `apiKey` for errors and crashes, `captureApiKey` for product events and
  `deliveryApiKey` for remote flags and surveys.
- Product analytics: `identify`, `group`, `capture`, `screen`, `reset`, `optOut` and `optIn`.
  `capture`, `screen`, `identify` and `group` return the event's message ID and take a trailing
  `options: CaptureOptions`, whose `messageId` supplies your own ID. An ID returned before
  `configure` gets no event outcome.
- Errors and crashes: `captureError` and `captureMessage` with `ErrorCaptureOptions` and
  `CaptureLevel`, breadcrumbs, user context and `errorsSampleRate`. They return an
  `ErrorCaptureResult` whose `reason` is an `ErrorCaptureReason`.
- `flush()` and `shutdown()` return a `FlushResult`; every later `shutdown()` returns the same final
  result.
- Delivery diagnostics through `onEventOutcome`, `onDeliveryError` and `stats()`. Callbacks are
  `@Sendable` and can run on any thread, including the main thread.
- Remote flags (`Anectico.flags`) and headless surveys (`Anectico.surveys`). Results carry a
  `DeliveryStatus` and, on failure, a `DeliveryFailure` value; only invalid arguments throw
  `AnecticoError`. `flags.bootstrap` is synchronous. Flag payloads and person properties are
  `AnecticoJSON`, whose numbers are `Double`.
- Failed sends retry with exponential backoff and jitter, and a server `Retry-After` lengthens the
  wait but never shortens it.
- After five consecutive sends with no HTTP response, the delivery-error callback fires once with
  reason `unreachable` and the events stay queued; it is not a drop.
- The capture queue is persisted on disk and survives an unreadable file or a damaged line.
- Entering the background holds a background task until the flush finishes or the system expires it.
- Growable value sets such as `DeliveryStatus`, `FlushStatus` and `CaptureLevel` are string-backed
  structs, so a new value is not a breaking change.
- Native session replay and the per-thread crash-stack helpers
  (`prepareCurrentThreadForCrashReporting`, `restoreCurrentThreadCrashStack`) are experimental. They
  are available only through `@_spi(Experimental) import Anectico` and are not covered by the 1.0
  compatibility promise.
- An event refused as `invalid_event` says why: the event outcome carries `field` (the path of the
  refused input, never its value) and `rule` (the broken rule in lower case, such as
  `disallowed_characters`); both are empty for every other outcome. The capture acknowledgement
  decoder ignores fields it does not know, so a newer server can add them.
- Flag evaluation and survey delivery retries back off exponentially: one second, doubling per
  consecutive failure up to 60 seconds, plus up to half again of jitter; a `Retry-After` hint
  (counted up to 60 seconds) lengthens the wait but never shortens it.
- A native replay `Retry-After` hint is counted up to 60 seconds, as on Android.
