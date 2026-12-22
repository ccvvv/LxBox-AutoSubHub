import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../services/l10n/locale_controller.dart';

/// AutoSubHub proof of concept: test up to two Shadowsocks outbounds through
/// the already-running Android VPN/TUN. No explicit HTTP proxy is configured.
class AutoHubTunProbeTab extends StatefulWidget {
  const AutoHubTunProbeTab({super.key, required this.homeController});

  final HomeController homeController;

  @override
  State<AutoHubTunProbeTab> createState() => _AutoHubTunProbeTabState();
}

class _TunProbeResult {
  const _TunProbeResult({
    required this.tag,
    required this.bytes,
    required this.elapsedMs,
    required this.speedBps,
    this.error,
  });

  final String tag;
  final int bytes;
  final int elapsedMs;
  final int speedBps;
  final String? error;

  bool get passed => error == null && bytes > 0;
}

class _AutoHubTunProbeTabState extends State<AutoHubTunProbeTab> {
  static const int _maxBytes = 1024 * 1024;
  static const Duration _timeout = Duration(seconds: 15);
  bool _running = false;
  String _status = 'Idle';
  final List<_TunProbeResult> _results = [];

  HomeController get _home => widget.homeController;

  List<String> get _shadowsocksNodes {
    final state = _home.state;
    return state.nodes.where((tag) {
      final type = state.activeModel[tag]?.type.toLowerCase();
      return type == 'shadowsocks' || type == 'ss';
    }).toList(growable: false);
  }

  Future<_TunProbeResult> _measure(String tag) async {
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..idleTimeout = const Duration(seconds: 5);
    final stopwatch = Stopwatch();
    var bytes = 0;
    try {
      final uri = Uri.parse(
        'https://speed.cloudflare.com/__down?bytes=$_maxBytes',
      );
      final request = await client.getUrl(uri).timeout(_timeout);
      request.followRedirects = true;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-TUN-Probe/1');
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        return _TunProbeResult(
          tag: tag,
          bytes: 0,
          elapsedMs: 0,
          speedBps: 0,
          error: 'HTTP ${response.statusCode}',
        );
      }
      stopwatch.start();
      await for (final chunk in response.timeout(_timeout)) {
        bytes += chunk.length;
        if (bytes >= _maxBytes) break;
      }
      stopwatch.stop();
      final elapsed = stopwatch.elapsedMilliseconds.clamp(1, 1 << 31);
      final speed = (bytes * 1000) ~/ elapsed;
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: elapsed,
        speedBps: speed,
        error: bytes == 0 ? 'Empty response' : null,
      );
    } on TimeoutException {
      stopwatch.stop();
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: stopwatch.elapsedMilliseconds,
        speedBps: 0,
        error: 'Timeout',
      );
    } catch (error) {
      stopwatch.stop();
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: stopwatch.elapsedMilliseconds,
        speedBps: 0,
        error: error.runtimeType.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _run() async {
    final state = _home.state;
    if (_running) return;
    if (!state.tunnelUp) {
      setState(() => _status = 'Start the LXBox VPN first.');
      return;
    }
    final group = state.selectedGroup;
    if (group == null || group.isEmpty) {
      setState(() => _status = 'Select a node group first.');
      return;
    }
    final candidates = _shadowsocksNodes.take(2).toList();
    if (candidates.isEmpty) {
      setState(() => _status = 'No Shadowsocks nodes in the selected group.');
      return;
    }

    final originalNode = state.activeInGroup;
    setState(() {
      _running = true;
      _status = 'Testing through the active VPN/TUN route…';
      _results.clear();
    });

    try {
      for (var i = 0; i < candidates.length; i++) {
        if (!_home.state.tunnelUp) {
          _status = 'VPN stopped; test aborted.';
          break;
        }
        final tag = candidates[i];
        if (_home.state.activeInGroup != tag) {
          final selected = await _home.switchNode(tag);
          if (!selected || _home.state.activeInGroup != tag) {
            setState(() {
              _results.add(_TunProbeResult(
                tag: tag,
                bytes: 0,
                elapsedMs: 0,
                speedBps: 0,
                error: 'Node selection not confirmed',
              ));
              _status = 'Could not activate node: $tag';
            });
            continue;
          }
        }
        if (mounted) {
          setState(() => _status = 'Testing ${i + 1}/${candidates.length}: $tag');
        }
        final result = await _measure(tag);
        if (mounted) setState(() => _results.add(result));
      }
    } finally {
      // Restore the user's original selection; never stop or restart their VPN.
      if (originalNode != null &&
          _home.state.tunnelUp &&
          _home.state.selectedGroup == group &&
          _home.state.activeInGroup != originalNode) {
        await _home.switchNode(originalNode);
      }
      if (mounted) {
        setState(() {
          _running = false;
          _status = 'Test finished. Original node restoration was attempted.';
        });
      }
    }
  }

  String _formatSpeed(int bps) => '${(bps / 1000).toStringAsFixed(1)} KB/s';

  @override
  Widget build(BuildContext context) {
    final nodes = _shadowsocksNodes;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'AutoSubHub · Real VPN/TUN test',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        const Text(
          'Proof of concept: tests up to two Shadowsocks nodes using normal '
          'HTTPS requests without an explicit proxy. LXBox keeps control of '
          'the VPN service. The currently selected node is restored afterward.',
        ),
        const SizedBox(height: 12),
        Text('Tunnel: ${_home.state.tunnelUp ? "Connected" : "Disconnected"}'),
        Text('Selected group: ${_home.state.selectedGroup ?? "—"}'),
        Text('Shadowsocks nodes in group: ${nodes.length}'),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _running ? null : _run,
          icon: const Icon(Icons.play_arrow),
          label: Text(_running ? 'Testing…' : 'Test first 2 SS nodes through TUN'),
        ),
        const SizedBox(height: 12),
        if (_running) const LinearProgressIndicator(),
        Text(_status),
        const SizedBox(height: 12),
        for (final result in _results)
          Card(
            child: ListTile(
              leading: Icon(
                result.passed ? Icons.check_circle : Icons.error_outline,
                color: result.passed ? Colors.green : Colors.orange,
              ),
              title: Text(result.tag),
              subtitle: Text(
                result.error ??
                    '${result.bytes} bytes · ${result.elapsedMs} ms',
              ),
              trailing: Text(
                result.passed ? _formatSpeed(result.speedBps) : 'Failed',
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          'This is a two-node diagnostic PoC only. It does not create or upload '
          'a receipt and does not change the existing AutoSubHub test stages.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
