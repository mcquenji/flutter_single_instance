import 'dart:convert';
import 'dart:io';

import 'package:flutter_single_instance/flutter_single_instance.dart';
import 'package:flutter_single_instance/src/focus.dart';
import 'package:flutter_single_instance/src/generated/focus.pbgrpc.dart';
import 'package:flutter_single_instance/src/unsupported.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';

class _RetryApp extends FlutterSingleInstance {
  _RetryApp() : super.internal();

  int attempts = 0;

  @override
  Future<String> getProcessName(int pid) async => 'example';

  @override
  Future<bool> activateInstance(String processName) async => ++attempts == 3;
}

void main() {
  setUp(() {
    final debug = FlutterSingleInstance.debugMode;
    FlutterSingleInstance.debugMode = false;
    addTearDown(() {
      FlutterSingleInstance.debugMode = debug;
      FlutterSingleInstance.onFocus = null;
    });
  });

  test(
    'simple launches retry, share concurrent checks and cache success',
    () async {
      final app = _RetryApp();
      expect(await app.isFirstInstance(), isFalse);
      final started = app.isFirstInstance(
        maxRetries: 2,
        retryInterval: const Duration(milliseconds: 1),
      );
      expect(await Future.wait([started, app.isFirstInstance()]), [true, true]);
      expect(await app.isFirstInstance(), isTrue);
      expect(app.attempts, 3);
      await expectLater(app.acquire(), throwsStateError);
    },
  );

  test('unsupported platforms skip discovery with either API', () async {
    expect(await Unsupported().isFirstInstance(), isTrue);
    final app = Unsupported();
    expect(await app.acquire(), InstanceAcquisition.acquired);
    await app.listen();
    await app.beginShutdown();
  });

  test('debug mode does not acquire locks or start a server', () async {
    FlutterSingleInstance.debugMode = true;
    final app = _RetryApp();
    expect(await app.acquire(), InstanceAcquisition.acquired);
    await app.listen();
    expect(await app.isFirstInstance(), isTrue);
    expect(app.attempts, 0);
  });

  Future<FocusServiceClient> connect(FocusService service) async {
    final server = Server.create(services: [service]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    addTearDown(server.shutdown);
    final channel = ClientChannel(
      '127.0.0.1',
      port: server.port!,
      options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
    );
    addTearDown(channel.shutdown);
    return FocusServiceClient(channel);
  }

  final request = FocusRequest(metadata: utf8.encode('{"file":"sample"}'));

  test(
    'simple focus still supports late callbacks and best-effort delivery',
    () async {
      final client = await connect(FocusService(accepting: () => true));
      expect((await client.focus(request)).success, isTrue);
      var calls = 0;
      FlutterSingleInstance.onFocus = (data) {
        calls++;
        throw StateError('handler failure');
      };
      expect((await client.focus(request)).success, isTrue);
      expect(calls, 1);
    },
  );

  test(
    'deferred focus permits empty activation and rejects undelivered data',
    () async {
      var accepting = true;
      final client = await connect(
        FocusService(accepting: () => accepting, strictFocus: true),
      );
      final empty = FocusRequest(metadata: utf8.encode('{}'));
      expect((await client.focus(empty)).success, isTrue);
      expect((await client.focus(request)).success, isFalse);
      FlutterSingleInstance.onFocus = (_) =>
          throw StateError('handler failure');
      expect((await client.focus(request)).success, isFalse);
      accepting = false;
      FlutterSingleInstance.onFocus = (_) => fail('called during shutdown');
      expect((await client.focus(empty)).success, isFalse);
    },
  );
}
