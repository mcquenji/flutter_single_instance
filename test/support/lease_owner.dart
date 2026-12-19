import 'dart:convert';
import 'dart:io';

import '../../lib/src/instance_lease.dart';

Future<void> main(List<String> args) async {
  final lease = await InstanceLease.acquire(
    File(args.single),
    const Duration(seconds: 5),
    allowTakeover: true,
  );
  if (lease.peer != null) throw StateError('Unexpected peer');
  stdout.writeln('exclusive');
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line == 'exit') exit(0);
    if (line == 'publish') await lease.publish('endpoint');
    if (line == 'withdraw') await lease.withdraw();
    stdout.writeln(line);
  }
}
