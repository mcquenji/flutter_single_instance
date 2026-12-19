/// A simple way to check if your application is already running.
///
/// ---
///
/// ```dart
/// import 'dart:io';
///
/// import 'package:flutter/material.dart';
/// import 'package:flutter_single_instance/flutter_single_instance.dart';
///
/// void main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///
///   if (await FlutterSingleInstance().isFirstInstance()) {
///     runApp(const MyApp());
///   } else {
///     print("App is already running");
///
///     final err = await FlutterSingleInstance().focus();
///
///     if (err != null) {
///       print("Error focusing running instance: $err");
///     }
///
///     exit(0);
///   }
/// }
/// ```
library flutter_single_instance;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_single_instance/src/focus.dart';
import 'package:flutter_single_instance/src/generated/focus.pbgrpc.dart';
import 'package:flutter_single_instance/src/instance.dart';
import 'package:grpc/grpc.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

import 'src/instance_lease.dart';
import 'src/linux.dart';
import 'src/macos.dart';
import 'src/unsupported.dart';
import 'src/windows.dart';

/// Result of [FlutterSingleInstance.acquire].
enum InstanceAcquisition {
  /// This process acquired ownership immediately.
  acquired,

  /// This process acquired ownership after waiting for the discovery lock.
  acquiredAfterWaiting,

  /// Another instance is listening. Send requests to that instance.
  existing,
}

/// Provides utilities for checking if this is the first instance of the app.
/// Make sure to call `WidgetsFlutterBinding.ensureInitialized()` before using this class.
abstract class FlutterSingleInstance {
  static FlutterSingleInstance? _singelton;

  /// Internal constructor for implementations.
  @protected
  FlutterSingleInstance.internal();

  /// The port used for the RPC server receiving focus requests.
  ///
  /// Defaults to `0`, letting the OS choose a random port.
  static int port = 0;

  /// The address used for the RPC server receiving focus requests.
  ///
  /// Defaults to `InternetAddress.loopbackIPv4`.
  static dynamic address = InternetAddress.loopbackIPv4;

  /// The process name used to verify the process saved in the pid file.
  ///
  /// If not set [getProcessName] will be used with the current [pid].
  static String? processName;

  Server? _server;
  Instance? _instance;
  Future<bool>? _isFirstInstance;

  /// Logger for this class.
  @protected
  Logger get logger => Logger('FlutterSingleInstance.$runtimeType');

  /// Provides utilities for checking if this is the first instance of the app.
  /// Make sure to call `WidgetsFlutterBinding.ensureInitialized()` before using this class.
  factory FlutterSingleInstance() {
    _singelton ??= kIsWeb
        ? Unsupported()
        : Platform.isMacOS
            ? MacOS()
            : Platform.isLinux
                ? Linux()
                : Platform.isWindows
                    ? Windows()
                    : Unsupported();

    return _singelton!;
  }

  /// If enabled [FlutterSingleInstance.isFirstInstance] will always return true.
  /// Defaults to [kDebugMode].
  static bool debugMode = kDebugMode;

  /// Called before this instance is focused with metadata provided by the calling instance.
  ///
  /// ```dart
  /// FlutterSingleInstance.onFocus = (metadata) {
  ///   print("Focused instance with metadata: $metadata"); // "Focused instance with metadata: {hello: world}"
  /// };
  ///
  /// FlutterSingleInstance().focus({"hello": "world"});
  /// ```
  static FutureOr<void> Function(Map<String, dynamic>)? onFocus;

  InstanceLease? _lease;
  Future<InstanceAcquisition>? _acquisition;
  bool _stopping = false;
  Future<void>? _publication;

  /// Claims the instance without starting an RPC server.
  ///
  /// Call once per process, instead of [isFirstInstance]. The caller decides
  /// whether to continue after waiting. Throws [TimeoutException] only when
  /// the discovery lock remains busy past [timeout].
  Future<InstanceAcquisition> acquire({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (debugMode || this is Unsupported) return InstanceAcquisition.acquired;
    if (_acquisition != null ||
        _isFirstInstance != null ||
        _lease != null ||
        _stopping) {
      throw StateError('Instance discovery already started');
    }
    return _acquisition = _acquire(timeout);
  }

  Future<InstanceAcquisition> _acquire(Duration timeout) async {
    final name = processName ?? await getProcessName(pid);
    if (name == null) throw StateError('Unknown process name');
    return _discover(name, timeout);
  }

  Future<InstanceAcquisition> _discover(String name, Duration timeout) async {
    // Never reuse a previously discovered port after a failed lookup.
    _instance = null;
    final file = await getPidFile(name);
    if (file == null) return InstanceAcquisition.acquired;
    await file.parent.create(recursive: true);
    final lease = await InstanceLease.acquire(file, timeout);
    final peer = lease.peer;
    if (peer != null) {
      _instance = Instance.fromJson(jsonDecode(peer) as Map<String, dynamic>);
      return InstanceAcquisition.existing;
    }
    _lease = lease;
    return lease.waited
        ? InstanceAcquisition.acquiredAfterWaiting
        : InstanceAcquisition.acquired;
  }

  /// Installs handlers and publishes the owner acquired by [acquire].
  /// Omit the handlers for ordinary window activation. Short-lived owners
  /// simply exit without calling this method.
  Future<void> listen({
    FutureOr<void> Function(Map<String, dynamic>)? onFocus,
  }) async {
    if (debugMode || this is Unsupported) return;
    final acquisition = _acquisition;
    if (acquisition == null ||
        await acquisition == InstanceAcquisition.existing ||
        _publication != null ||
        _stopping) {
      throw StateError('Only an unpublished owner can listen');
    }
    if (onFocus != null) FlutterSingleInstance.onFocus = onFocus;
    await _startListening();
  }

  Future<void> _startListening() async {
    final lease = _lease;
    if (lease == null) return;
    if (_stopping) throw StateError('Instance is shutting down');
    await (_publication = _publish(lease));
  }

  Future<void> _publish(InstanceLease lease) async {
    final instance = Instance(pid: pid, port: await startRpcServer());
    await lease.publish(jsonEncode(instance.toJson()));
  }

  /// Permanently rejects new calls and withdraws discovery. The transport
  /// and ownership stay alive until process exit so cleanup can finish.
  Future<void> beginShutdown() async {
    if (_stopping) return;
    _stopping = true;
    final publication = _publication;
    if (publication == null) return;
    await publication;
    await _lease!.withdraw();
  }

  /// Retrieves the process name of the given [pid].
  /// Returns [null] if the process does not exist.
  Future<String?> getProcessName(int pid);

  /// Checks if this is the first running instance of the app.
  ///
  /// Returns `true` if this is the first instance, `false` if another instance is already running.
  /// If this is the first instance, a PID file will be created and an RPC server will be started.
  /// If another instance is running, its information will be stored in [_instance] for use by
  /// [focus].
  ///
  /// [maxRetries] specifies the maximum number of attempts until this instance ultimately reports as a subsequent one.
  /// If set to `1` (default) this instance immediately reports as subsequent if another instance is already running.
  /// [retryInterval] specifies the interval between retries (defaults to `1000` milliseconds).
  ///
  /// **Note:** If [debugMode] is `true`, this method always returns `true`. The method result is
  /// cached, and the cache is cleared if activation fails after max retries.
  Future<bool> isFirstInstance({
    int maxRetries = 1,
    Duration retryInterval = const Duration(milliseconds: 1000),
  }) async {
    if (_acquisition != null) throw StateError('Already using acquire()');
    if (_isFirstInstance != null) {
      return _isFirstInstance!;
    }

    assert(maxRetries >= 1, 'maxRetries must be greater than or equal to 1');
    assert(retryInterval != Duration.zero, 'retryInterval must be non-zero');

    _isFirstInstance = () async {
      if (debugMode) {
        logger.finest("Debug mode enabled, reporting as first instance");
        return true;
      }

      var processName = FlutterSingleInstance.processName ??
          await getProcessName(pid); // Get name of current process.
      processName!;

      // Retry logic for activating instance.
      bool result = false;
      int attempt = 0;

      while (attempt < maxRetries) {
        // Wait before retrying (skip for first attempt).
        if (attempt > 0) {
          logger.finest(
              "Retrying activateInstance (attempt $attempt/$maxRetries)");
          await Future.delayed(retryInterval);
        }

        result = await activateInstance(processName);

        if (result) {
          break; // Exit loop if activation succeeds.
        }

        attempt++;
      }

      if (!result) {
        // Reset the isFirstInstance future to allow for retries.
        _isFirstInstance = null;
      }

      return result;
    }();

    return _isFirstInstance!;
  }

  /// Activates the first instance of the app and writes a pid file to the temp directory.
  @protected
  Future<bool> activateInstance(String processName) async {
    if (_lease != null) return true;

    // Keep retry timing and the boolean result of isFirstInstance(). Only
    // the advanced API waits for publication within a single attempt.
    try {
      final result = await _discover(processName, Duration.zero);
      if (result == InstanceAcquisition.existing) return false;
    } on Exception catch (error, stack) {
      logger.finest('Instance discovery failed', error, stack);
      return false;
    } on TypeError catch (error, stack) {
      // A peer may have published malformed JSON.
      logger.finest('Invalid instance record', error, stack);
      return false;
    }
    await _startListening();
    return true;
  }

  /// Returns the pid file.
  /// Does not check if file exists.
  Future<File?> getPidFile(String processName) async {
    var tmp = await getTemporaryDirectory();

    return File('${tmp.path}/$processName.pid');
  }

  /// Starts an RPC server that listens for focus requests.
  @protected
  Future<int> startRpcServer() async {
    if (_server != null) {
      logger.finest("RPC server already started");
      return _server!.port!;
    }

    logger.finest("Starting RPC server");

    _server = Server.create(
      services: [
        FocusService(
          accepting: () => !_stopping,
          strictFocus: _acquisition != null,
        ),
      ],
      codecRegistry: CodecRegistry(
        codecs: const [
          GzipCodec(),
          IdentityCodec(),
        ],
      ),
    );

    await _server!.serve(port: port, address: address);

    logger.finest("RPC server started on port ${_server!.port}");

    return _server!.port!;
  }

  /// Focuses the running instance of the app and returns `null` if the operation was successful or an error message if it failed.
  ///
  /// The [metadata] parameter is passed to the focused instance's [onFocus] callback.
  /// If [bringToFront] is true, the focused instance will be brought to the front.
  Future<String?> focus([Object? metadata, bool bringToFront = true]) async {
    if (_instance == null) return "No instance to focus";
    if (_server != null) return "This is the first instance";

    logger.finest("Focusing instance: $_instance");

    try {
      final channel = ClientChannel(
        'localhost',
        port: _instance!.port,
        options: ChannelOptions(
          credentials: ChannelCredentials.insecure(),
          codecRegistry: CodecRegistry(
            codecs: const [
              GzipCodec(),
              IdentityCodec(),
            ],
          ),
        ),
      );

      if (metadata == null) {
        metadata = <String, dynamic>{};
      }
      final json = jsonEncode(metadata);
      final binary = utf8.encode(json);

      final client = FocusServiceClient(channel);

      final response = await client
          .focus(FocusRequest(metadata: binary, bringToFront: bringToFront));

      if (response.success) {
        logger.finest("Instance focused");

        return null;
      } else {
        logger.finest('Failed to focus instance', response.error);

        return response.error;
      }
    } catch (e) {
      logger.finest('Failed to focus instance', e);
      return e.toString();
    }
  }
}
