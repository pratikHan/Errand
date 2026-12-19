# Errand

[![CI](https://github.com/pratikHan/Errand/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/Errand/actions/workflows/ci.yml)

Durable, constraint-aware background work for iOS, like Android's WorkManager, built on Swift concurrency.

> 🚧 **Work in progress** — not ready for production use yet.

## Requirements

- iOS 16+ / iPadOS 16+ / visionOS 1+
- Swift 6 (strict concurrency)

## Installation

Coming soon (Swift Package Manager).

The package has two products:

- `Errand`: the library.
- `ErrandTesting`: a test kit (simulated scheduler, controllable clock) for your own tests.

## App setup (iOS / visionOS)

Errand runs all work through two `BGTaskScheduler` identifiers, `<bundle ID>.errand.refresh` and `<bundle ID>.errand.processing`. In your app's Info.plist:

```xml
<key>BGTaskSchedulerPermittedIdentifiers</key>
<array>
    <string>$(PRODUCT_BUNDLE_IDENTIFIER).errand.refresh</string>
    <string>$(PRODUCT_BUNDLE_IDENTIFIER).errand.processing</string>
</array>
<key>UIBackgroundModes</key>
<array>
    <string>fetch</string>
    <string>processing</string>
</array>
```

Then, in `application(_:didFinishLaunchingWithOptions:)`:

```swift
var workers = WorkerRegistry()
try workers.register { CompressPhoto() }
let errand = try Errand(workers: workers)
errand.registerBackgroundTasks()        // before launch finishes
Task { try await errand.start() }       // recover interrupted work, resubmit requests
```

### Simulating background launches

`BGTaskScheduler` doesn't run tasks in the Simulator. On a device, pause in the debugger after enqueueing work and run:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateExpirationForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
```

[`Examples/ErrandDeviceCheck`](Examples/ErrandDeviceCheck) is a small app that runs a scripted check of all this on a device.

## License

MIT. See [LICENSE](LICENSE).
