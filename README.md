# Flutter Single Instance

A simple way to check if your application is already running.

| Platform | Support |
| -------- | ------- |
| Android  | ⚠️      |
| iOS      | ⚠️      |
| Web      | ⚠️      |
| macOS    | ✅      |
| Windows  | ✅      |
| Linux    | ✅      |

✅ - Confirmed working. <br/>
⚠️ - Always reports as first instance.

> Note: In debug builds, this package will always report as the first instance to allow for easier testing. You can disable this behavior by setting `debugMode` to false.

## Installation

Add `flutter_single_instance` as a dependency in your `pubspec.yaml` file.

```bash
flutter pub add flutter_single_instance
```

### MacOS

Disable sandboxing and enable networking in `macos/Runner/DebugProfile.entitlements` and `macos/Runner/Release.entitlements` files.

```xml
<key>com.apple.security.app-sandbox</key>
<false/>

<key>com.apple.security.network.server</key>
<true/>

<key>com.apple.security.network.client</key>
<true/>
```

- `com.apple.security.app-sandbox`: Set to false to allow access to the filesystem.
- `com.apple.security.network.server`: Set to true to allow the app to act as a server and listen for incoming focus requests.
- `com.apple.security.network.client`: Set to true to allow the app to act as a client and send focus requests to the server (i.e. the main instance).

## Usage

A simple usage example:

```dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_single_instance/flutter_single_instance.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (await FlutterSingleInstance().isFirstInstance()) {
    runApp(const MyApp());
  } else {
    print("App is already running");

    final err = await FlutterSingleInstance().focus();

    if (err != null) {
      print("Error focusing running instance: $err");
    }

    exit(0);
  }
}
```

## Migrating to 2.0

Version 2.0 upgrades the `window_manager` dependency to v0.7.x and is **breaking**:

- The window_manager API has changed and **`windowManager` is no longer re-exported**. If your app used it directly, add `window_manager: ^0.7.2` to your `pubspec.yaml` and import it yourself. See the [window_manager docs](https://pub.dev/packages/window_manager).
- **`windowManager.ensureInitialized()` is gone.** `window_manager` no longer requires initialization, so remove `await windowManager.ensureInitialized()` from your `main()` (if your app uses the non-legacy import of window_manager).
- **Dart 3.14 / Flutter 3.50 required.** Bump your SDK constraint to `>=3.14.0 <4.0.0`.

## Advanced usage

Most applications only need `isFirstInstance()`. It acquires ownership and
starts listening in one step. Keep using its existing retry options and static
callbacks. Use `acquire()` instead when initialization must finish before other
processes can send work, or when a short-lived launch should never listen.

```dart
final instance = FlutterSingleInstance();
final result = await instance.acquire();
if (result == InstanceAcquisition.existing) {
  final error = await instance.focus();
  exit(error == null ? 0 : 1);
}

await initializeApplication();
await instance.listen();
```

Both `acquired` and `acquiredAfterWaiting` mean this process owns the instance.
The latter records contention on the discovery lock. A caller that cannot
continue after waiting can exit before initializing. A busy lock raises
`TimeoutException` after the configured timeout (30 seconds by default).

Call `listen(onFocus: handleFocus)` to receive data. Plain window activation
requires no callback. With deferred listening, undelivered metadata and
handler failures return an error. Never replay a call after a lost reply.

Call `beginShutdown()` before cleanup to reject new calls and withdraw the
endpoint permanently. Ownership lasts until process exit. Both APIs share
the same discovery protocol. Choose one entry point per process. Older
binaries that use whole-file locks cannot participate in deferred discovery.
The local endpoint does not authenticate callers.

## Web and other unsupported platforms

You can safely use this package in web and other unsupported platforms. It will always return `true` for `isFirstInstance` method.

## Limitations

- ~~Currently this package does not provide a way to bring the existing instance to the front. If you have any ideas on how to achieve this, please open an issue or a pull request.~~ This limitation has been resolved in version 1.2.0.
