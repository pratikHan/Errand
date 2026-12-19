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
- `ErrandUI`: `ErrandInspector`, a SwiftUI debug screen.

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

### Foreground

While the app is active, due work runs straight away (up to `maxConcurrentWork` at a time). When the app goes to the background, work that's already running finishes on borrowed background time; everything else waits for a background task.

### Uploads and downloads

Transfers run on a background `URLSession`, so they keep going while the app is suspended:

```swift
try await errand.enqueue(try .upload(UploadWork(url: api, file: photoURL), constraints: [.network(.unmetered)]))
try await errand.enqueue(try .download(DownloadWork(url: modelURL, destination: modelsDir.appending(path: "m.bin"))))
```

Forward the session's events from your app delegate:

```swift
func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                 completionHandler: @escaping () -> Void) {
    if !errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) {
        completionHandler()
    }
}
```

The work succeeds on a 2xx response, retries on 408, 429, 5xx or network errors, and fails otherwise; its output is a `TransferResult`.

### Watching work

```swift
for await info in errand.updates(for: id) {          // ends when the work finishes
    print(info.state, info.progress(Int.self) ?? 0)
}
for await uploads in errand.updates(taggedWith: "upload") { … }   // [WorkInfo] on every change
```

In SwiftUI, use `WorkMonitor` (`@Observable`, iOS 17+) or `WorkMonitorObject` (`ObservableObject`, iOS 16):

```swift
@State private var uploads = WorkMonitor(errand: errand, filter: .tagged("upload"))
```

`ErrandInspector(errand:)` (in `ErrandUI`) lists all work with its history, and can run it now, cancel it, or simulate a background launch.

### Simulating background launches

`BGTaskScheduler` doesn't run tasks in the Simulator. On a device, pause in the debugger after enqueueing work and run:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateExpirationForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
```

[`Examples/ErrandDeviceCheck`](Examples/ErrandDeviceCheck) is a small app that runs a scripted check of all this on a device.

## License

MIT. See [LICENSE](LICENSE).
