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

## Web and other unsupported platforms

You can safely use this package in web and other unsupported platforms. It will always return `true` for `isFirstInstance` method.

## Limitations

- ~~Currently this package does not provide a way to bring the existing instance to the front. If you have any ideas on how to achieve this, please open an issue or a pull request.~~ This limitation has been resolved in version 1.2.0.

## Deferred listening

Use this opt-in alternative to `isFirstInstance()` when some launches
only need exclusive access. Use the same discovery API across launches.

```dart
final instance = FlutterSingleInstance();
if (!await instance.acquire(timeout: const Duration(seconds: 30))) {
  final error = await instance.focus({'action': 'open'}, false);
  exit(error == null ? 0 : 1);
}

await initializeApplication();
if (shortLived) {
  await runCommandAndCleanUp();
  exit(0);
}
await instance.listen(onFocus: handleFocus);
```

Call `stopListening()` before shutdown. Ownership lasts until process exit,
including cleanup. A competing launch waits for publication or acquires
ownership after the previous process exits. Set `allowTakeover: false` to
reject the latter after waiting. A timeout raises `TimeoutException` before
sending any payload. Discovery never retries a dispatched call. A lost reply
does not establish whether the handler ran.

Only the owner may publish, once. A deferred listener reports failed focus
callbacks to the sender. The legacy API keeps its original behavior. Old
clients cannot participate in the deferred protocol. The local endpoint
does not authenticate its callers.
