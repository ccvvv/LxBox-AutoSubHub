import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../controllers/home_controller.dart';
import '../vpn/platform_channels.dart';
import 'autohub_probe_handoff.dart';
import 'autohub_tun_egress_verifier.dart';

/// Runs the final stage against the live Android VPN route. Requests use an
/// ordinary HttpClient (no explicit proxy), and every measurement is checked
/// against the currently selected outbound before and after transfer.
class AutoHubTunStageRunner {
  AutoHubTunStageRunner({
    AutoHubTunEgressVerifier? egressVerifier,
  }) : _egressVerifier = egressVerifier ?? AutoHubTunEgressVerifier();

  static const int _maxBytes = 1024 * 1024;
  static const Duration _timeout = Duration(seconds: 15);

  final AutoHubTunEgressVerifier _egressVerifier;

  Future<List<Map<String, dynamic>>> run({
    required HomeController home,
    required String group,
    required int handoffRunId,
    required List<String> candidateTags,
    void Function(String tag, int index, int total)? onProgress,
    void Function(int completed, int passed, int failed, int total)? onStageProgress,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
  }) async {
    final handoff = AutoHubProbeHandoff.instance;
    if (!home.state.tunnelUp) {
      throw StateError('Connect LXBox VPN before the final TUN stage.');
    }
    if (home.state.selectedGroup != group || handoff.runId != handoffRunId) {
      throw StateError('VPN group or pipeline changed before the final TUN stage.');
    }

    final liveTags = home.state.nodes.toSet();
    final candidates = candidateTags
        .where((tag) => liveTags.contains(tag) && handoff.passedNodeTags.contains(tag))
        .toList(growable: false);
    if (candidates.isEmpty) {
      throw StateError('No pre-TUN-passed candidates are selectable in the active group.');
    }

    final results = <Map<String, dynamic>>[];
    var completed = 0;
    var passed = 0;
    var failed = 0;
    onStageProgress?.call(0, 0, 0, candidates.length);
    void record(Map<String, dynamic> result) {
      results.add(result);
      completed++;
      if (result['passed_tun'] == true) {
        passed++;
      } else {
        failed++;
      }
      onNodeCompleted?.call(result);
      onStageProgress?.call(completed, passed, failed, candidates.length);
    }
    for (var i = 0; i < candidates.length; i++) {
      final tag = candidates[i];
      onProgress?.call(tag, i + 1, candidates.length);
      if (!_sameRun(home, group, handoff, handoffRunId)) {
        throw StateError('VPN, selected group, or pipeline changed; TUN stage aborted.');
      }

      if (home.state.activeInGroup != tag) {
        final selected = await home.switchNode(tag);
        if (!selected || home.state.activeInGroup != tag) {
          final result = _failure(tag, 'Node selection not confirmed');
          record(result);
          continue;
        }
      }

      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (!_sameRun(home, group, handoff, handoffRunId) ||
          home.state.activeInGroup != tag) {
        throw StateError('VPN route or selected node changed before TUN probe.');
      }
      if (!await _isAndroidVpnRouteActive()) {
        throw StateError('Android VPN transport is not active; refusing an unverified TUN measurement.');
      }

      try {
        await _egressVerifier.verifySelectedEgress(tag);
      } catch (error) {
        final result = _failure(tag, 'TUN egress attribution failed: $error');
        record(result);
        continue;
      }

      var result = await _measure(tag);
      final sameNode = _sameRun(home, group, handoff, handoffRunId) &&
          home.state.activeInGroup == tag;
      final vpnActive = await _isAndroidVpnRouteActive();
      var egressVerified = sameNode && vpnActive;
      String? egressError;
      if (egressVerified) {
        try {
          await _egressVerifier.verifySelectedEgress(tag);
        } catch (error) {
          egressVerified = false;
          egressError = error.toString();
        }
      }
      if (!sameNode || !vpnActive) {
        throw StateError(!sameNode
            ? 'VPN or selected node changed during TUN download.'
            : 'Android VPN route was lost during TUN download.');
      }
      if (!egressVerified) {
        result = _failure(
          tag,
          'TUN egress attribution failed; measurement discarded: $egressError',
          elapsedMs: result['elapsed_ms'] as int? ?? 0,
        );
      }
      record(result);
    }
    return results;
  }

  bool _sameRun(
    HomeController home,
    String group,
    AutoHubProbeHandoff handoff,
    int runId,
  ) =>
      home.state.tunnelUp &&
      home.state.selectedGroup == group &&
      handoff.runId == runId &&
      handoff.preTunCompleted;

  Future<bool> _isAndroidVpnRouteActive() async {
    try {
      final status = await const MethodChannel(PlatformChannels.pathMtu)
          .invokeMapMethod<String, Object?>('vpnRoute');
      return status?['vpn_transport'] == true &&
          status?['vpn_service_live'] == true &&
          status?['active_network_present'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> _measure(String tag) async {
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..idleTimeout = const Duration(seconds: 5);
    final stopwatch = Stopwatch()..start();
    var bytes = 0;
    try {
      final uri = Uri.parse('https://speed.cloudflare.com/__down?bytes=$_maxBytes');
      final request = await client.getUrl(uri).timeout(_timeout);
      request.followRedirects = true;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-TUN-Probe/1');
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        return _failure(tag, 'HTTP ${response.statusCode}');
      }
      await for (final chunk in response.timeout(_timeout)) {
        bytes += chunk.length;
        if (bytes >= _maxBytes) break;
      }
      stopwatch.stop();
      final elapsed = stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt();
      return {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsed,
        'speed_bps': (bytes * 1000) ~/ elapsed,
        'passed_tun': bytes > 0,
        'error': bytes > 0 ? '' : 'Empty response',
      };
    } on TimeoutException {
      stopwatch.stop();
      return _failure(tag, 'Timeout', elapsedMs: stopwatch.elapsedMilliseconds, bytes: bytes);
    } catch (error) {
      stopwatch.stop();
      return _failure(tag, error.runtimeType.toString(),
          elapsedMs: stopwatch.elapsedMilliseconds, bytes: bytes);
    } finally {
      client.close(force: true);
    }
  }

  Map<String, dynamic> _failure(
    String tag,
    String error, {
    int elapsedMs = 0,
    int bytes = 0,
  }) => {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'speed_bps': 0,
        'passed_tun': false,
        'error': error,
      };
}
