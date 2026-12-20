# ``ErrandUI``

A SwiftUI debug screen for Errand.

## Overview

``ErrandInspector`` lists every piece of work grouped by state. For each one it shows its details,
input, progress, output and state history, and lets you run it now or cancel it. It can also simulate
refresh and processing launches inside the app.

```swift
.sheet(isPresented: $showsInspector) {
    ErrandInspector(errand: errand)
}
```

It's meant for debug builds and internal tools, not for end users.

## Topics

- ``ErrandInspector``
