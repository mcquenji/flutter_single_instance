import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_single_instance/flutter_single_instance.dart';
import 'package:flutter_single_instance/src/focus.dart';
import 'package:flutter_single_instance/src/generated/focus.pbgrpc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';

class _SecondInstance extends FlutterSingleInstance {
  _SecondInstance(this.pidFile) : super.internal();

  final File pidFile;

  @override
  Future<String> getProcessName(int pid) async => 'request_test';

  @override
  Future<File> getPidFile(String processName) async => pidFile;
}

class _FocusOnlyService extends FocusService {
  @override
  ServiceMethod? $lookupMethod(String name) =>
      name == 'Focus' ? super.$lookupMethod(name) : null;
}

Future<int> _serve(FocusService service) async {
  final server = Server.create(services: [service]);
  await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
  addTearDown(server.shutdown);
  return server.port!;
}

Future<_SecondInstance> _discover(FocusService service) async {
  final port = await _serve(service);
  final dir = await Directory.systemTemp.createTemp('request_test');
  addTearDown(() => dir.delete(recursive: true));
  final file = File.fromUri(dir.uri.resolve('instance.pid'));
  await file.writeAsString(jsonEncode({'pid': pid, 'port': port}));

  // A directory at the lock path makes opening the lock file fail even on
  // systems where a second lock from the same process would succeed.
  await Directory('${file.path}.lock').create();
  final client = _SecondInstance(file);
  expect(await client.isFirstInstance(), isFalse);
  return client;
}

TypeMatcher<GrpcError> _status(int code) =>
    isA<GrpcError>().having((e) => e.code, 'code', code);

void main() {
  setUp(() {
    final debugMode = FlutterSingleInstance.debugMode;
    FlutterSingleInstance.debugMode = false;
    addTearDown(() {
      FlutterSingleInstance.debugMode = debugMode;
      FlutterSingleInstance.onRequest = null;
      FlutterSingleInstance.onFocus = null;
    });
  });

  test('request requires a discovered peer', () async {
    await expectLater(
      FlutterSingleInstance().request({}),
      throwsA(_status(StatusCode.unavailable)),
    );
  });

  test('failed rediscovery discards the previous port', () async {
    final client = await _discover(FocusService());
    await client.pidFile.writeAsString('{');
    expect(await client.isFirstInstance(), isFalse);
    await expectLater(
      client.request({}),
      throwsA(_status(StatusCode.unavailable)),
    );
  });

  test('request awaits a structured reply without calling onFocus', () async {
    final client = await _discover(FocusService());
    var focused = false;
    FlutterSingleInstance.onFocus = (_) {
      focused = true;
    };
    FlutterSingleInstance.onRequest = (metadata) async {
      await Future<void>.delayed(Duration.zero);
      return {'received': metadata};
    };
    final payload = {
      'items': ['日本語', 42, null],
      'options': {'enabled': true},
    };

    expect(await client.request(payload), {'received': payload});
    expect(focused, isFalse);
  });

  test('request reports an absent handler', () async {
    final client = await _discover(FocusService());
    await expectLater(
      client.request({}),
      throwsA(_status(StatusCode.unimplemented)),
    );
  });

  test('request never falls back to Focus on a legacy peer', () async {
    final client = await _discover(_FocusOnlyService());
    final events = <Map<String, dynamic>>[];
    FlutterSingleInstance.onFocus = events.add;
    await expectLater(
      client.request({'action': 'request'}),
      throwsA(_status(StatusCode.unimplemented)),
    );
    expect(events, isEmpty);

    expect(await client.focus({'action': 'focus'}, false), isNull);
    expect(events, [
      {'action': 'focus'},
    ]);
  });

  test('handler exceptions do not expose private details', () async {
    final client = await _discover(FocusService());
    FlutterSingleInstance.onRequest = (_) async {
      throw StateError('private detail');
    };
    await expectLater(
      client.request({}),
      throwsA(
        _status(StatusCode.internal).having(
          (e) => e.message,
          'message',
          isNot(contains('private detail')),
        ),
      ),
    );
  });

  test(
    'invalid JSON and non-object metadata never reach the handler',
    () async {
      final port = await _serve(FocusService());
      final channel = ClientChannel(
        InternetAddress.loopbackIPv4.address,
        port: port,
        options: const ChannelOptions(
          credentials: ChannelCredentials.insecure(),
        ),
      );
      addTearDown(channel.shutdown);
      final client = FocusServiceClient(channel);
      var calls = 0;
      FlutterSingleInstance.onRequest = (_) => {'count': ++calls};

      for (final input in ['{', '[]']) {
        await expectLater(
          client.sendRequest(InstanceRequest(metadata: utf8.encode(input))),
          throwsA(_status(StatusCode.invalidArgument)),
        );
      }
      expect(calls, 0);
    },
  );

  test('a deadline does not replay an in-flight request', () async {
    final client = await _discover(FocusService());
    final release = Completer<void>();
    var calls = 0;
    FlutterSingleInstance.onRequest = (_) async {
      calls++;
      await release.future;
      return {'done': true};
    };
    try {
      await expectLater(
        client.request({}, timeout: const Duration(seconds: 1)),
        throwsA(_status(StatusCode.deadlineExceeded)),
      );
      expect(calls, 1);
    } finally {
      release.complete();
    }
  });
}
