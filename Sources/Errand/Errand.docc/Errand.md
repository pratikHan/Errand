# ``Errand``

Durable, constraint-aware background work for iOS, built on Swift concurrency.

## Overview

Errand is to iOS what WorkManager is to Android. You enqueue work, with constraints, retries and chains,
and Errand saves it to disk at once. It then runs the work whenever iOS allows: right away while the app is
active, and otherwise in background refresh and processing windows. Long work checkpoints and resumes;
uploads and downloads continue on a background `URLSession` while the app is suspended.

```swift
struct CompressPhoto: Worker {
    static let name = "compress-photo"

    func run(_ context: WorkContext) async throws -> WorkResult {
        let photo = try context.input(PhotoRef.self)
        let compressed = try await compress(photo)
        return .success(compressed)
    }
}

var workers = WorkerRegistry()
try workers.register { CompressPhoto() }
let errand = try Errand(workers: workers)
errand.registerBackgroundTasks()

try await errand.enqueue(try WorkRequest(CompressPhoto.self, input: photo, constraints: [.requiresCharging]))
```

Errand's promise is: **the work will run eventually, when its constraints allow, and it is never lost.**
It does not promise *when*; see <doc:WhatIOSGuarantees>.

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:WhatIOSGuarantees>
- ``Errand/Errand``
- ``ErrandError``
- ``ErrandInfo``

### Describing work

- ``WorkRequest``
- ``WorkChain``
- ``ChainFailurePolicy``
- ``ExistingWorkPolicy``
- ``UniqueWorkOutcome``
- ``BackoffPolicy``
- ``WorkData``
- ``WorkID``

### Writing workers

- ``Worker``
- ``WorkResult``
- ``WorkContext``
- ``WorkerRegistry``
- ``WorkerRegistryError``
- ``ErrorClassifier``

### Constraints

- ``Constraints``
- ``Constraint``
- ``NetworkRequirement``
- ``DeviceConditions``
- ``NetworkStatus``
- ``DeviceConditionsMonitor``
- ``SystemConditionsMonitor``

### Uploads and downloads

- ``UploadWork``
- ``DownloadWork``
- ``Transfer``
- ``TransferResult``
- ``TransferClient``
- ``URLSessionTransferClient``
- ``TransferError``

### Observing work

- ``WorkInfo``
- ``WorkState``
- ``WorkEvent``
- ``WorkStateError``
- ``WorkTransition``
- ``WorkFilter``
- ``WorkMonitor``
- ``WorkMonitorObject``

### Background execution

- ``SchedulerBackend``
- ``BGTaskSchedulerBackend``
- ``BackgroundTask``
- ``BackgroundTaskKind``
- ``BackgroundTaskRequest``
- ``AppLifecycle``
- ``AppState``
- ``SystemAppLifecycle``
- ``BackgroundTimeToken``

### Testing and time

- <doc:TestingBackgroundWork>
- ``WorkClock``
- ``SystemWorkClock``
