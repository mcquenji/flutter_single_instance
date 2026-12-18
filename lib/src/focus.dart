import 'dart:convert';

import 'package:flutter_single_instance/flutter_single_instance.dart';
import 'package:flutter_single_instance/src/generated/focus.pbgrpc.dart';
import 'package:grpc/grpc.dart';
import 'package:window_manager/window_manager.dart';

/// Handles focus and data requests from other instances.
class FocusService extends FocusServiceBase {
  @override
  Future<InstanceResponse> sendRequest(
    ServiceCall call,
    InstanceRequest request,
  ) async {
    final handler = FlutterSingleInstance.onRequest;
    if (handler == null) {
      throw GrpcError.unimplemented('No request handler registered');
    }

    final Object? metadata;
    try {
      metadata = jsonDecode(utf8.decode(request.metadata));
    } on FormatException {
      throw GrpcError.invalidArgument('Invalid JSON metadata');
    }
    if (metadata is! Map<String, dynamic>) {
      throw GrpcError.invalidArgument('Expected a JSON object');
    }

    try {
      final reply = await handler(metadata);
      return InstanceResponse(data: utf8.encode(jsonEncode(reply)));
    } catch (_) {
      // Handler errors may contain private application data.
      throw GrpcError.internal('Request handler failed');
    }
  }

  @override
  Future<FocusResponse> focus(ServiceCall call, FocusRequest request) async {
    // whe're still in the same package and should log with the same logger
    // ignore: invalid_use_of_protected_member
    final logger = FlutterSingleInstance().logger;

    logger.finest('Received focus request from another instance');

    if (FlutterSingleInstance.onFocus != null) {
      try {
        final metadata =
            jsonDecode(utf8.decode(request.metadata)) as Map<String, dynamic>;

        await FlutterSingleInstance.onFocus!(metadata);

        logger.finest('onFocus hook executed with $metadata');
      } catch (e, s) {
        logger.finest('Failed to run onFocus hook', e, s);
      }
    }

    if (request.bringToFront) {
      try {
        WindowManager.instance.getCurrent()?.focus();

        logger.finest('Window focused');
      } catch (e) {
        logger.finest('Failed to focus window', e);

        return FocusResponse(success: false, error: e.toString());
      }
    }

    return FocusResponse(success: true);
  }
}
