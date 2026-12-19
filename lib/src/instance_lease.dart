import 'dart:async';
import 'dart:io';

/// Serializes discovery and publication without treating a stale PID as a host.
///
/// Byte 0 guards startup, shutdown and reading the endpoint. Byte 1 is locked
/// exclusively only while serving. Use one persistent handle: on POSIX closing
/// another descriptor for the same file can release all the process's locks.
/// Windows requires each unlock to match the exact range acquired.
class InstanceLease {
  InstanceLease._(this._file, this._handle, this.peer);

  final File _file;
  final RandomAccessFile _handle;

  /// A snapshot read under the discovery lock, or null for the local owner.
  final String? peer;

  /// Acquires exclusive startup rights or reads the published endpoint once.
  static Future<InstanceLease> acquire(
    File file,
    Duration timeout, {
    required bool allowTakeover,
  }) async {
    final handle = await File('${file.path}.lock').open(mode: FileMode.append);
    var retained = false;
    try {
      final waited = await _enter(handle, timeout);
      if (!await _tryLock(handle, FileLock.shared, 1)) {
        return InstanceLease._(file, handle, await file.readAsString());
      }
      await handle.unlock(1, 2);
      if (waited && !allowTakeover) {
        throw TimeoutException(
          'The previous instance did not publish an endpoint',
        );
      }
      retained = true;
      return InstanceLease._(file, handle, null);
    } finally {
      if (!retained) await handle.close();
    }
  }

  /// Publishes a fully initialized endpoint before allowing discovery.
  Future<void> publish(String endpoint) async {
    await _file.writeAsString(endpoint, flush: true);
    await _handle.lock(FileLock.exclusive, 1, 2);
    await _handle.unlock(0, 1);
  }

  /// Stops discovery but keeps ownership until process exit.
  Future<void> withdraw() async {
    await _enter(_handle, const Duration(seconds: 2));
    await _handle.unlock(1, 2);
  }

  static Future<bool> _enter(RandomAccessFile handle, Duration timeout) async {
    final elapsed = Stopwatch()..start();
    var waited = false;
    while (!await _tryLock(handle, FileLock.exclusive, 0)) {
      waited = true;
      final left = timeout - elapsed.elapsed;
      if (left <= Duration.zero) {
        throw TimeoutException('Instance is busy', timeout);
      }
      const interval = Duration(milliseconds: 50);
      await Future<void>.delayed(left < interval ? left : interval);
    }
    return waited;
  }

  static Future<bool> _tryLock(
    RandomAccessFile handle,
    FileLock mode,
    int start,
  ) async {
    try {
      await handle.lock(mode, start, start + 1);
      return true;
    } on FileSystemException catch (error) {
      // ERROR_LOCK_VIOLATION on Windows, EACCES/EAGAIN on POSIX.
      final code = error.osError?.errorCode;
      if (Platform.isWindows
          ? code == 33
          : code == 13 || code == (Platform.isMacOS ? 35 : 11)) {
        return false;
      }
      rethrow;
    }
  }
}
