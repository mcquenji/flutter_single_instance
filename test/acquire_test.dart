import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_single_instance/flutter_single_instance.dart';
import 'package:flutter_single_instance/src/instance_lease.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late File file;
  late Process child;
  late StreamIterator<String> output;

  Future<void> expectStep(String step) async {
    expect(
      await output.moveNext().timeout(const Duration(seconds: 10)),
      isTrue,
    );
    expect(output.current, step);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('instance-lease');
    file = File('${dir.path}/test.pid');
    await file.writeAsString('stale');
    final root = Platform.environment['FLUTTER_ROOT']!;
    child = await Process.start(
      '$root/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? ".exe" : ""}',
      ['test/support/lease_owner.dart', file.path],
    );
    addTearDown(() async {
      await child.stdin.close();
      await child.exitCode.timeout(const Duration(seconds: 10));
      await dir.delete(recursive: true);
    });
    child.stderr.transform(utf8.decoder).listen(stderr.write);
    output = StreamIterator(
      child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    await expectStep('exclusive');
  });

  Future<InstanceLease> discover() =>
      InstanceLease.acquire(file, const Duration(milliseconds: 150));

  test('acquire does not advertise a peer before publication', () async {
    final debug = FlutterSingleInstance.debugMode;
    addTearDown(() => FlutterSingleInstance.debugMode = debug);
    FlutterSingleInstance.debugMode = false;
    final client = _App(file);
    await expectLater(
      client.acquire(timeout: const Duration(milliseconds: 100)),
      throwsA(isA<TimeoutException>()),
    );
    expect(await client.focus(null, false), isNotNull);
    await expectLater(client.acquire(), throwsStateError);
  });

  test('both entry points discover a peer only after publication', () async {
    final debug = FlutterSingleInstance.debugMode;
    addTearDown(() => FlutterSingleInstance.debugMode = debug);
    FlutterSingleInstance.debugMode = false;
    final simple = _App(file);
    expect(await simple.isFirstInstance(), isFalse);
    expect(await simple.focus(null, false), 'No instance to focus');
    child.stdin.writeln('publish');
    await expectStep('publish');
    await file.writeAsString(jsonEncode({'pid': child.pid, 'port': 12345}));
    expect(await simple.isFirstInstance(), isFalse);
    final advanced = _App(file);
    expect(await advanced.acquire(), InstanceAcquisition.existing);
    await expectLater(advanced.listen(), throwsStateError);
    await expectLater(advanced.isFirstInstance(), throwsStateError);
  });

  test('a filesystem failure is not a peer', () async {
    await expectLater(
      InstanceLease.acquire(File('${dir.path}/missing/app.pid'), Duration.zero),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('stale records are ignored during startup and shutdown', () async {
    await expectLater(discover(), throwsA(isA<TimeoutException>()));
    child.stdin.writeln('publish');
    await expectStep('publish');
    expect((await discover()).peer, 'endpoint');
    child.stdin.writeln('withdraw');
    await expectStep('withdraw');
    await expectLater(discover(), throwsA(isA<TimeoutException>()));
  });

  test('a short-lived owner releases without publishing', () async {
    await expectLater(discover(), throwsA(isA<TimeoutException>()));
    child.stdin.writeln('exit');
    expect(await child.exitCode, 0);
    expect(await file.readAsString(), 'stale');
    // Use another process so the test runner never retains a file lock.
    final next = await Process.run(
      '${Platform.environment["FLUTTER_ROOT"]}/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? ".exe" : ""}',
      ['test/support/lease_owner.dart', file.path],
    );
    expect(next.exitCode, 0, reason: next.stderr.toString());
    expect(next.stdout.toString().trim(), 'exclusive');
  });
}

class _App extends FlutterSingleInstance {
  _App(this.file) : super.internal();

  final File file;

  @override
  Future<String> getProcessName(int pid) async => 'test';

  @override
  Future<File> getPidFile(String processName) async => file;
}
