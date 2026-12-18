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

import 'src/linux.dart';
import 'src/macos.dart';
import 'src/unsupported.dart';
import 'src/windows.dart';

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
  RandomAccessFile? _locker;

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

  /// Handles JSON requests independently of [onFocus].
  ///
  /// Validate untrusted input before acting on it. The local RPC server does
  /// not authenticate callers. Leave this unset to reject requests.
  static FutureOr<Map<String, dynamic>> Function(Map<String, dynamic>)?
      onRequest;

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
    if (_locker != null) {
      logger.finest("Already activated instance, returning true");
      return true;
    }

    // A failed lookup must not leave a previously discovered peer active.
    _instance = null;

    final pidFile = await getPidFile(processName);
    if (pidFile == null) {
      logger.finest("Failed to get pid file, assuming first instance");
      return true;
    }

    // Try to lock the file, if it fails, another instance is running.
    try {
      final file = File(pidFile.path + ".lock");
      await file.create(recursive: true);
      final locker = await file.open(mode: FileMode.write);
      _locker = await locker.lock();
    } catch (_) {}

    if (_locker == null) {
      // Another instance is running, try to read the pid file.
      try {
        final data = await pidFile.readAsString();
        final json = jsonDecode(data);

        _instance = Instance.fromJson(json);

        logger.finest("Failed to lock pid file, reporting as second instance");
      } catch (e, s) {
        logger.finest(
            "Pid file is wrong format, reporting as second instance", e, s);
      }

      return false;
    } else {
      // This is the first instance, create a new instance and write it to the pid file.
      final instance = Instance(
        pid: pid,
        port: await startRpcServer(),
      );

      // Write the instance to the pid file.
      await pidFile.writeAsString(jsonEncode(instance.toJson()));

      logger.finest("Activated $instance at ${pidFile.path}");
      return true;
    }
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
      services: [FocusService()],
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

  /// Sends a JSON object to the instance discovered by [isFirstInstance].
  ///
  /// Returns the JSON object produced by [onRequest] without focusing a window.
  /// Throws [GrpcError] if no peer was discovered or on RPC
  /// failure, including an absent handler or an expired deadline. A timeout
  /// does not undo work already started by the handler.
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> metadata, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final peer = _instance;
    if (peer == null || _server != null) {
      throw GrpcError.unavailable('No running peer discovered');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be positive');
    }
    final channel = ClientChannel(
      address,
      port: peer.port,
      options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
    );
    try {
      final response = await FocusServiceClient(channel).sendRequest(
        InstanceRequest(metadata: utf8.encode(jsonEncode(metadata))),
        options: CallOptions(timeout: timeout),
      );
      final data = jsonDecode(utf8.decode(response.data));
      if (data is! Map<String, dynamic>) {
        throw const FormatException('Expected a JSON object');
      }
      return data;
    } finally {
      await channel.shutdown();
    }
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
