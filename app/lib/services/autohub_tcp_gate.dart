import '../vpn/cc_channel.dart';
import 'autohub_tcp_preflight.dart';

/// Resolves a running outbound's effective endpoint and applies the same
/// direct-TCP applicability policy as AutoSubHub's phone probe.
class AutoHubTcpGateResult {
  const AutoHubTcpGateResult({
    required this.status,
    this.elapsedMs = 0,
    this.address = '',
    this.error = '',
  });

  final String status;
  final int elapsedMs;
  final String address;
  final String error;

  // Match NewApp's gate semantics: only explicit timeout/refused outcomes
  // fail the node. Resolver, socket, or local-network errors are inconclusive
  // and must not be mistaken for proof that the proxy endpoint is dead.
  bool get passed =>
      status == 'connected' ||
      status == 'not_applicable' ||
      status == 'inconclusive';
  bool get notApplicable => status == 'not_applicable';
}

class AutoHubTcpGate {
  AutoHubTcpGate({
    CcChannel? channel,
    AutoHubTcpPreflight? preflight,
  })  : _channel = channel ?? CcChannel.instance,
        _preflight = preflight ?? const AutoHubTcpPreflight();

  final CcChannel _channel;
  final AutoHubTcpPreflight _preflight;

  static const Set<String> _udpOnlyTypes = {
    'hysteria',
    'hysteria2',
    'tuic',
    'wireguard',
    'tailscale',
    'snell-udp',
  };

  Future<AutoHubTcpGateResult> test(String tag, {Map<String, dynamic>? candidateOutbound}) async {
    if (tag.trim().isEmpty) {
      return const AutoHubTcpGateResult(
        status: 'invalid_tag',
        error: 'Outbound tag is empty',
      );
    }

    final config = candidateOutbound == null
        ? await _channel.getOutboundConfig(tag)
        : null;
    if (candidateOutbound == null && config == null) {
      return const AutoHubTcpGateResult(
        status: 'config_unavailable',
        error: 'Cannot read the running outbound effective config',
      );
    }

    final effective = candidateOutbound ?? config!.effective;
    final type = (effective['type'] ?? '').toString().toLowerCase();
    if (type.isEmpty) {
      return const AutoHubTcpGateResult(
        status: 'config_unknown',
        error: 'Effective outbound type is missing',
      );
    }

    // A chain hop must not be tested as though its peer endpoint were direct.
    final chained = (effective['detour']?.toString().trim().isNotEmpty ?? false) ||
        (config?.changes ?? const []).any((change) =>
            change.by.type == CcConfigChangeBy.typeChain ||
            change.by.type == CcConfigChangeBy.typeChainRewrite);
    if (chained || type == 'chain-hop') {
      return const AutoHubTcpGateResult(
        status: 'not_applicable',
        error: 'chained_proxy_endpoint_not_direct',
      );
    }

    final transport = effective['transport'];
    final transportType = transport is Map
        ? (transport['type'] ?? '').toString().toLowerCase()
        : '';
    final network = (effective['network'] ?? '').toString().toLowerCase();
    if (_udpOnlyTypes.contains(type) ||
        transportType == 'quic' ||
        network == 'quic') {
      return const AutoHubTcpGateResult(
        status: 'not_applicable',
        error: 'udp_or_quic_transport',
      );
    }

    final host = (effective['server'] ?? '').toString().trim();
    final rawPort = effective['server_port'];
    final port = rawPort is num ? rawPort.toInt() : int.tryParse('$rawPort') ?? 0;
    if (host.isEmpty || port < 1 || port > 65535) {
      return const AutoHubTcpGateResult(
        status: 'config_unknown',
        error: 'Effective outbound has no valid server/server_port',
      );
    }

    var result = await _preflight.test(
      host: host,
      port: port,
      timeout: const Duration(milliseconds: 2500),
    );
    var elapsedMs = result.elapsedMs;
    // Match AutoSubHub: only a connection timeout is retried once.
    if (result.status == 'timeout') {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      elapsedMs += 300;
      result = await _preflight.test(
        host: host,
        port: port,
        timeout: const Duration(milliseconds: 2500),
      );
      elapsedMs += result.elapsedMs;
    }
    final status = switch (result.status) {
      'connected' => 'connected',
      'timeout' || 'refused' => 'failed',
      'dns_error' ||
      'connect_error' ||
      'no_network' ||
      'protect_failed' ||
      'native_error' => 'inconclusive',
      _ => 'inconclusive',
    };
    return AutoHubTcpGateResult(
      status: status,
      elapsedMs: elapsedMs,
      address: result.address,
      error: result.error,
    );
  }
}
