# Getting started

Set up Errand in an app, write a worker, and enqueue work.

## Add the background task identifiers

Errand runs all its work through two `BGTaskScheduler` identifiers, derived from your bundle ID.
In your app's Info.plist:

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

## Write a worker

A worker is a value with a stable ``Worker/name`` and a ``Worker/run(_:)`` method. Errand saves only the name,
so register every worker on every launch. Workers may run more than once (see <doc:WhatIOSGuarantees>), so make
them safe to repeat, and call ``WorkContext/checkpoint(_:)`` in long loops so a stopped run can resume.

```swift
struct UploadAlbum: Worker {
    static let name = "upload-album"
    let api: AlbumAPI

    func run(_ context: WorkContext) async throws -> WorkResult {
        let album = try context.input(Album.self)
        let start = context.lastCheckpoint(Int.self) ?? 0
        for index in start..<album.photos.count {
            try await api.upload(album.photos[index], idempotencyKey: "\(context.id)-\(index)")
            try await context.checkpoint(index + 1)
        }
        return .success
    }
}
```

## Create Errand at launch

```swift
func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    var workers = WorkerRegistry()
    try! workers.register { UploadAlbum(api: .shared) }
    errand = try! Errand(workers: workers)
    errand.registerBackgroundTasks()        // before this method returns
    Task { try await errand.start() }       // recover interrupted work, ask for background time
    return true
}

func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                 completionHandler: @escaping () -> Void) {
    if !errand.handleEventsForBackgroundURLSession(identifier, completionHandler: completionHandler) {
        completionHandler()
    }
}
```

## Enqueue work

```swift
// One job, with constraints and a retry policy.
try await errand.enqueue(try WorkRequest(
    UploadAlbum.self, input: album,
    constraints: [.network(.unmetered), .batteryNotLow],
    backoff: .exponential(initialDelay: .seconds(30), maxAttempts: 5)
))

// A chain: each stage's output becomes the next stage's input.
let chain = WorkChain(try WorkRequest(CompressPhoto.self, input: photo))
    .then(try .upload(UploadWork(url: api, file: compressedURL), constraints: [.network(.unmetered)]))
try await errand.enqueueUnique("backup-\(photo.id)", policy: .keep, chain)

// Periodic work: iOS decides the real timing.
try await errand.enqueueUnique("sync", policy: .keep, .periodic(SyncFeed.self, interval: .seconds(3600)))
```

## Watch it

```swift
for await info in errand.updates(for: id) {
    print(info.state, info.progress(Int.self) ?? 0)
}
```

In SwiftUI, use ``WorkMonitor`` (iOS 17+) or ``WorkMonitorObject``. For a debug screen, add the `ErrandUI`
product and show `ErrandInspector(errand:)`.
