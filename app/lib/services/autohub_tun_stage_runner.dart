import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../controllers/home_controller.dart';
import '../vpn/cc_channel.dart';
import 'autohub_candidate_runtime.dart';
import 'autohub_probe_handoff.dart';

/// Stage 6 exercises the real Android VPNService/TUN path.
///
/// Expected egress IPs are captured through the isolated probe core first.
/// The probe is stopped, the immutable candidate config is installed in the
/// live VPN core, and each candidate is selected through HomeController.
/// Ordinary HttpClient requests have no proxy override: Android VPNService/TUN
/// must capture them. The original VPN config and selector are restored before
/// the probe core is restarted for the next 1000-node batch.
class AutoHubTunStageRunner {
  static bool _stage6Running = false;
  static const int _downloadBytes = 5 * 1024 * 1024;
  static const Duration _downloadDeadline = Duration(seconds: 10);
  static const Duration _egressDeadline = Duration(seconds: 5);
  static const int _egressConcurrency = 20;
  static const String _downloadUrl =
      'https://speed.cloudflare.com/__down?bytes=$_downloadBytes';
  static const String _egressUrl = 'https://api64.ipify.org?format=json';

  Future<List<Map<String, dynamic>>> run({
    required HomeController home,
    required int probeRunId,
    required int handoffRunId,
    required List<String> candidateTags,
    void Function(String tag, int index, int total)? onProgress,
    void Function(int completed, int passed, int failed, int total)? onStageProgress,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
    void Function(String tag, int bytes, int elapsedMs, int speedBps)?
        onNodeProgress,
  }) async {
    if (_stage6Running) throw StateError('A real VPN/TUN Stage 6 batch is already active.');
    _stage6Running = true;
    final runtime = AutoHubCandidateRuntime.instance;
    try {
      final handoff = AutoHubProbeHandoff.instance;
      if (handoff.runId != handoffRunId || !handoff.preTunCompleted) {
        throw StateError('Stage 1–5 handoff changed before real VPN/TUN Stage 6.');
      }
      if (runtime.activeProbeRunId != probeRunId) {
        throw StateError('The isolated sing-box probe core is not active for Stage 6.');
      }
      final eligible = handoff.passedNodeTags.toSet();
      final candidates = candidateTags.where(eligible.contains).toList(growable: false);
      if (candidates.isEmpty) throw StateError('No nodes passed all five upstream stages.');

      // Attribute candidates before stopping the isolated probe core.
      final expectedEgress = <String, String>{};
      final attributionErrors = <String, String>{};
      for (var offset = 0; offset < candidates.length; offset += _egressConcurrency) {
        final end = (offset + _egressConcurrency).clamp(0, candidates.length).toInt();
        await Future.wait([
          for (final tag in candidates.sublist(offset, end))
            () async {
              try {
                expectedEgress[tag] = await _readOutboundEgressIp(tag, probeRunId);
              } catch (error) {
                attributionErrors[tag] = 'Could not establish expected outbound IP: $error';
              }
            }(),
        ]);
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

      // Never replace the user's VPN if no candidate can be attributed.
      if (expectedEgress.isEmpty) {
        for (var i = 0; i < candidates.length; i++) {
          final tag = candidates[i];
          onProgress?.call(tag, i + 1, candidates.length);
          record(_failure(tag, attributionErrors[tag] ?? 'Expected outbound IP is unavailable.'));
        }
        return results;
      }

      await runtime.stopProbe();
      try {
        final selectable = (await runtime.activateForTun(home: home)).toSet();
        for (var i = 0; i < candidates.length; i++) {
          final tag = candidates[i];
          onProgress?.call(tag, i + 1, candidates.length);
          final attributionError = attributionErrors[tag];
          if (attributionError != null) {
            record(_failure(tag, attributionError));
            continue;
          }
          if (!selectable.contains(tag)) {
            record(_failure(tag, 'Candidate is not selectable in the live VPN group.'));
            continue;
          }

          HttpClient? client;
          try {
            final switched = await home.switchNode(tag);
            if (!switched || !home.state.tunnelUp || home.state.activeInGroup != tag) {
              record(_failure(tag, 'The live VPN core did not confirm the selected candidate.'));
              continue;
            }
            // A fresh client prevents connection reuse across selector changes.
            // No findProxy is set: requests must traverse Android VPNService/TUN.
            client = HttpClient()
              ..connectionTimeout = _downloadDeadline
              ..idleTimeout = _downloadDeadline;
            final egressBefore = await _readEgressIp(client);
            final expected = expectedEgress[tag]!;
            if (egressBefore != expected) {
              record(_failure(tag, 'Traffic did not emerge through the selected VPN node (egress IP mismatch).'));
              continue;
            }

            final download = await _download(client, tag, onNodeProgress);
            if (download['passed_tun'] != true) {
              record(download);
              continue;
            }
            final egressAfter = await _readEgressIp(client);
            if (egressAfter != expected || egressBefore != egressAfter) {
              record(_failure(
                tag,
                'VPN/TUN egress changed during download; result discarded.',
                elapsedMs: download['elapsed_ms'] as int? ?? 0,
                bytes: download['bytes'] as int? ?? 0,
              ));
              continue;
            }
            record(download);
          } catch (error) {
            record(_failure(tag, 'Real VPN/TUN test failed: $error'));
          } finally {
            client?.close(force: true);
          }
        }
      } finally {
        // Do not restart the probe core unless the saved VPN config is restored.
        await runtime.restore();
        await runtime.restartProbe();
      }
      return results;
    } finally {
      _stage6Running = false;
    }
  }

  Future<String> _readOutboundEgressIp(String tag, int runId) async {
    final result = await CcChannel.instance.probeGetUrl(
      tag,
      runId: runId,
      link: _egressUrl,
      timeoutMs: _egressDeadline.inMilliseconds,
      maxBytes: 1024,
      userAgent: 'LXBox-AutoSubHub-TUN-Attribution/1',
    );
    if (!result.ok || result.status != HttpStatus.ok || result.truncated) {
      throw StateError('Probe egress lookup failed: HTTP ${result.status} ${result.error}');
    }
    return _parseEgressIp(result.content);
  }

  String _parseEgressIp(String body) {
    final decoded = jsonDecode(body);
    final rawIp = decoded is Map ? decoded['ip']?.toString() : null;
    final ip = rawIp == null ? null : InternetAddress.tryParse(rawIp.trim());
    if (ip == null || ip.isLoopback || ip.address == '0.0.0.0' || ip.address == '::') {
      throw StateError('Egress lookup returned an invalid IP.');
    }
    return ip.address;
  }

  Future<String> _readEgressIp(HttpClient client) async {
    final request = await client.getUrl(Uri.parse(_egressUrl)).timeout(_egressDeadline);
    request.followRedirects = false;
    request.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Real-TUN/1');
    final response = await request.close().timeout(_egressDeadline);
    if (response.statusCode != HttpStatus.ok) {
      throw StateError('TUN egress check returned HTTP ${response.statusCode}.');
    }
    final body = await utf8.decoder.bind(response).join().timeout(_egressDeadline);
    return _parseEgressIp(body);
  }

  Future<Map<String, dynamic>> _download(
    HttpClient client,
    String tag,
    void Function(String tag, int bytes, int elapsedMs, int speedBps)? onProgress,
  ) async {
    var bytes = 0;
    var firstByteSeen = false;
    var timedOut = false;
    final stopwatch = Stopwatch();
    final operation = () async {
      final request = await client.getUrl(Uri.parse(_downloadUrl));
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Real-TUN/1');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        return _failure(tag, 'HTTP ${response.statusCode}');
      }
      await for (final chunk in response) {
        if (chunk.isEmpty || timedOut) continue;
        if (!firstByteSeen) {
          firstByteSeen = true;
          stopwatch.start();
        }
        bytes += math.min(_downloadBytes - bytes, chunk.length).toInt();
        final elapsed = stopwatch.elapsedMilliseconds;
        final speed = elapsed <= 0 ? 0 : (bytes * 1000) ~/ elapsed;
        onProgress?.call(tag, bytes, elapsed, speed);
        if (bytes >= _downloadBytes) break;
      }
      if (firstByteSeen) stopwatch.stop();
      final elapsed = firstByteSeen
          ? stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt()
          : 0;
      if (bytes != _downloadBytes) {
        return _failure(tag, 'Incomplete download: $bytes / $_downloadBytes bytes.',
            elapsedMs: elapsed, bytes: bytes);
      }
      return {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsed,
        'speed_bps': (bytes * 1000) ~/ elapsed,
        'passed_tun': true,
        'error': '',
      };
    }();
    try {
      return await operation.timeout(_downloadDeadline);
    } on TimeoutException {
      timedOut = true;
      if (firstByteSeen) stopwatch.stop();
      return _failure(
        tag,
        '10-second hard timeout before the complete 5 MiB payload.',
        elapsedMs: firstByteSeen ? stopwatch.elapsedMilliseconds : 0,
        bytes: bytes,
      );
    }
  }

  Map<String, dynamic> _failure(String tag, String error,
      {int elapsedMs = 0, int bytes = 0}) => {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'speed_bps': 0,
        'passed_tun': false,
        'error': error,
      };
}
