# Errand

[![CI](https://github.com/pratikHan/Errand/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/Errand/actions/workflows/ci.yml)

Durable, constraint-aware background work for iOS, like Android's WorkManager, built on Swift concurrency.

Enqueue work with constraints, retries and chains. Errand saves it to disk at once, runs it whenever iOS allows
(in the foreground, in background refresh and processing windows, and on a background `URLSession` for transfers),
checkpoints long jobs, and makes all of it testable.

> **Early release (0.1).** The API may still change before 1.0.

## Features

- **Durable:** every request, state change and checkpoint is in SQLite before the call returns. Nothing is lost to crashes or kills.
- **Constraints:** network (any / unmetered), charging, battery not low, storage not low. Checked before every run; running work stops if they're lost.
- **Retries:** linear or exponential backoff with jitter, max attempts and max age. A pluggable classifier decides which errors are permanent.
- **Chains:** `WorkChain(a).then(b).then([c, d]).then(e)`, with outputs passed on as inputs and a configurable failure policy.
- **Unique work:** `keep`, `replace` or `append` by name.
- **Checkpoints:** long work resumes where it stopped when background time runs out.
- **Foreground and background:** runs straight away while the app is active, and multiplexes everything onto one refresh and one processing `BGTaskScheduler` task otherwise.
- **Uploads and downloads** on a background `URLSession` that outlive the app.
- **Observation:** `AsyncStream`s per job, tag or unique name, `@Observable` and `ObservableObject` models, and a SwiftUI debug inspector.
- **Testable:** a simulated scheduler, manual clock, and simulated network and app lifecycle in `ErrandTesting`.
- Swift 6 strict concurrency, an actor-based core, and no third-party dependencies.

## Requirements

- iOS 16+, iPadOS 16+ or visionOS 1+ (macOS builds for testing; no macOS background backend yet)
- Swift 6 / Xcode 16+

## Installation

Swift Package Manager:

```swift
.package(url: "https://github.com/pratikHan/Errand.git", from: "0.1.0")
```

| Product | Use |
|---------|-----|
| `Errand` | The library. |
| `ErrandTesting` | Test doubles for your test target: simulated scheduler, clock, conditions and lifecycle. |
| `ErrandUI` | `ErrandInspector`, a SwiftUI debug screen. |

## Quick start

**1. Info.plist**: Errand uses two task identifiers derived from your bundle ID.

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

**2. A worker.** Make it safe to run twice, and checkpoint long loops.

```swift
struct CompressPhoto: Worker {
    static let name = "compress-photo"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(PhotoRef.self)
        let output = try await Compressor.compress(photo)
        return .success(output)              // becomes the next step's input in a chain
    }
}
```

**3. Set up at launch** (in `application(_:didFinishLaunchingWithOptions:)`):

```swift
var workers = WorkerRegistry()
try workers.register { CompressPhoto() }
errand = try Errand(workers: workers)
errand.registerBackgroundTasks()            // before launch finishes
Task { try await errand.start() }           // recover interrupted work, ask for background time
```

If you use uploads or downloads, forward the background session events too:

```swift
func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                 completionHandler: @escaping () -> Void) {
    if !errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) {
        completionHandler()
    }
}
```

**4. Enqueue.**

```swift
let chain = WorkChain(try WorkRequest(CompressPhoto.self, input: photo))
    .then(try .upload(UploadWork(url: api, file: compressedURL), constraints: [.network(.unmetered), .requiresCharging]))
try await errand.enqueueUnique("backup-\(photo.id)", policy: .keep, chain)

for await infos in errand.updates(uniqueName: "backup-\(photo.id)") {
    print(infos.map(\.state))     // the chain's steps, on every change
}
```

In SwiftUI: `WorkMonitor(errand:filter:)` (`@Observable`, iOS 17+) or `WorkMonitorObject` (iOS 16).
For debugging: `ErrandInspector(errand:)` from `ErrandUI`.

## What iOS guarantees, and what it doesn't

Errand promises that **work will run eventually, when its constraints allow, and is never lost**. It can't promise *when*:

- **iOS decides when background time comes.** `earliestBeginDate` is only a lower bound. Windows depend on battery,
  usage and how often the app is opened, and work can wait hours. Exact-time execution isn't possible.
- **Windows are short and can end at any moment:** refresh about 30 s, processing usually minutes. Errand stops
  work cooperatively, puts it back in the queue (not counted as a retry), and resumes it from its last checkpoint.
- **Force-quitting** the app (swiping it away) makes iOS drop its pending background requests and cancel its
  transfers until the app is opened again. Errand resubmits on the next launch.
- **Background App Refresh off or Low Power Mode on** may mean no background windows at all; work then runs the
  next time the app is in the foreground.
- **Delivery is at least once.** The app can die after a worker finished but before its result was saved, so
  workers must be idempotent (checkpoints, upserts, idempotency keys).

The [DocC article](Sources/Errand/Errand.docc/WhatIOSGuarantees.md) has the details.

## Testing

`ErrandTesting` replaces everything Errand gets from the system, so whole flows run in milliseconds:

```swift
let clock = ManualClock()
let scheduler = SimulatedScheduler(clock: clock)
let errand = try Errand(storeURL: url, workers: workers, backend: scheduler, clock: clock,
                        conditions: scheduler.conditions, lifecycle: SimulatedLifecycle(), transfers: nil)
errand.registerBackgroundTasks()
try await errand.enqueue(request)

let report = try await scheduler.runBackgroundTask(.refresh)   // a 30-second window on the manual clock
await scheduler.forceQuit(errand)                              // then relaunch with a new Errand on the same store
```

On a device, trigger real launches from the debugger:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateExpirationForTaskWithIdentifier:@"<bundle ID>.errand.processing"]
```

The [testing article](Sources/Errand/Errand.docc/TestingBackgroundWork.md) has a device checklist.

## Examples

- [`Examples/PhotoBackup`](Examples/PhotoBackup): pick photos; each is compressed, uploaded and recorded by a
  unique chain with Wi-Fi and charging constraints, with live progress and the inspector.
- [`Examples/ErrandDeviceCheck`](Examples/ErrandDeviceCheck): a scripted self-test of Errand against the real
  `BGTaskScheduler` on a device.

## Documentation

The API is documented with DocC: in Xcode, choose *Product › Build Documentation*. Articles:
[Getting started](Sources/Errand/Errand.docc/GettingStarted.md),
[What iOS guarantees](Sources/Errand/Errand.docc/WhatIOSGuarantees.md),
[Testing background work](Sources/Errand/Errand.docc/TestingBackgroundWork.md).

## License

MIT. See [LICENSE](LICENSE).
