# PhotoBackup

A small app showing Errand's main features: pick photos, and each one is backed up by a chain of
background work that survives the app being suspended, expired or killed.

For each photo, `enqueueUnique("backup-<id>", policy: .keep, …)` saves a three-step chain:

1. **Compress** (`CompressPhoto`): a 2048 px JPEG made with ImageIO. Needs storage not low.
2. **Upload**: either `SimulatedUpload`, which "uploads" in ten checkpointed chunks so you can watch it
   expire and resume, or a real `UploadWork` HTTP POST on Errand's background `URLSession`.
   Wi-Fi-only and charging-only toggles become its constraints.
3. **Record** (`RecordBackup`): remembers the photo is backed up.

The list follows the chains live with `WorkMonitorObject`; the *Inspector* button opens `ErrandInspector`.

## Run it

Open `PhotoBackup.xcodeproj`, choose your team under *Signing & Capabilities*, and run on a device
(background tasks don't run in the Simulator, but foreground backups do).

To see background behavior, pick photos, leave the app, and trigger a launch from the debugger:

```
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"dev.errand.PhotoBackup.<TEAM>.errand.processing"]
```
