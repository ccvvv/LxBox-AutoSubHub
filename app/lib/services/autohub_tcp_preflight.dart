import 'package:flutter/services.dart';

import '../vpn/platform_channels.dart';

/// Direct TCP reachability check for a node endpoint. Native code resolves
/// and connects on Android's physical Network, protects the socket from
/// LXBox's VpnService, and binds it to that same physical Network.
class AutoHubTcpPreflightResult {
  const AutoHubTcpPreflightResult({
    required this.status,
    required this.elapsedMs,
    this.address = '',
    this.error = '',
  });

  final String status;
  final int elapsedMs;
  final String address;
  final String error;

  bool get passed => status == 'connected';
  bool get notApplicable => status == 'not_applicable';
}

class AutoHubTcpPreflight {
  const AutoHubTcpPreflight();

  static const MethodChannel _channel = MethodChannel(PlatformChannels.pathMtu);

  Future<AutoHubTcpPreflightResult> test({
    required String host,
    required int port,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (host.trim().isEmpty || port < 1 || port > 65535) {
      return const AutoHubTcpPreflightResult(
        status: 'invalid_args',
        elapsedMs: 0,
        error: 'Invalid endpoint',
      );
    }
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'tcpPreflight',
        {
          'host': host,
          'port': port,
          'timeoutMs': timeout.inMilliseconds,
        },
      );
      return AutoHubTcpPreflightResult(
        status: result?['status'] as String? ?? 'unknown',
        elapsedMs: (result?['elapsed_ms'] as num?)?.toInt() ?? 0,
        address: result?['address'] as String? ?? '',
        error: result?['error'] as String? ?? '',
      );
    } on PlatformException catch (error) {
      return AutoHubTcpPreflightResult(
        status: 'native_error',
        elapsedMs: 0,
        error: error.message ?? error.code,
      );
    }
  }
}
