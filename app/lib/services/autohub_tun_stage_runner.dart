import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'autohub_candidate_runtime.dart';
import '../vpn/cc_channel.dart';
import 'autohub_probe_handoff.dart';

/// Stage 6 downloads through independent worker-owned loopback proxy inbounds.
///
/// Each worker owns one selector and one inbound. The worker changes only its
/// own selector, verifies egress through its own proxy, then downloads the
/// complete payload before taking another node. No live VPN selector is used.
class AutoHubTunStageRunner {
  static bool _stage6Running = false;
  static const int _downloadBytes = 5 * 1024 * 1024;
  static const Duration _downloadDeadline = Duration(seconds: 10);
  static const Duration _egressDeadline = Duration(seconds: 5);
  static const String _downloadUrl =
      'https://speed.cloudflare.com/__down?bytes=$_downloadBytes';
  static const String _egressUrl = 'https://api64.ipify.org?format=json';

  Future<List<Map<String, dynamic>>> run({
    required int probeRunId,
    required int handoffRunId,
    required List<String> candidateTags,
    required List<int> workerPorts,
    required List<String> workerSelectorTags,
    void Function(String tag, int index, int total)? onProgress,
    void Function(int completed, int passed, int failed, int total)? onStageProgress,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
    void Function(int worker, String tag, int bytes, int elapsedMs, int speedBps)?
        onNodeProgress,
  }) async {
    if (_stage6Running) {
      throw StateError('A Stage 6 worker batch is already active.');
    }
    _stage6Running = true;
    try {
      final handoff = AutoHubProbeHandoff.instance;
      if (handoff.runId != handoffRunId || !handoff.preTunCompleted) {
        throw StateError('Stage 1–5 handoff changed before Stage 6.');
      }
      if (AutoHubCandidateRuntime.instance.activeProbeRunId != probeRunId) {
        throw StateError('The isolated sing-box probe core is not active for Stage 6.');
      }
  
      final eligible = handoff.passedNodeTags.toSet();
      final candidates = candidateTags
          .where((tag) => eligible.contains(tag))
          .toList(growable: false);
      if (candidates.isEmpty) {
        throw StateError('No nodes passed all five upstream stages.');
      }
  
      final workerCount = math.min(
        candidates.length,
        math.min(
          10,
          math.min(workerPorts.length, workerSelectorTags.length),
        ),
      );
      if (workerCount <= 0) {
        throw StateError('No Stage 6 worker proxy endpoints are configured.');
      }
  
      final results = List<Map<String, dynamic>?>.filled(candidates.length, null);
      var nextIndex = 0;
      var completed = 0;
      var passed = 0;
      var failed = 0;
      onStageProgress?.call(0, 0, 0, candidates.length);
  
      void record(int index, Map<String, dynamic> result) {
        results[index] = result;
        completed++;
        if (result['passed_tun'] == true) {
          passed++;
        } else {
          failed++;
        }
        onNodeCompleted?.call(result);
        onStageProgress?.call(completed, passed, failed, candidates.length);
      }
  
      Future<void> workerLoop(int worker) async {
        while (true) {
          final index = nextIndex++;
          if (index >= candidates.length) return;
          final tag = candidates[index];
          onProgress?.call(tag, index + 1, candidates.length);
  
          Map<String, dynamic> result;
          try {
            result = await _testOne(
              worker: worker,
              tag: tag,
              runId: probeRunId,
              selectorTag: workerSelectorTags[worker],
              port: workerPorts[worker],
              onProgress: (bytes, elapsedMs, speedBps) {
                onNodeProgress?.call(worker, tag, bytes, elapsedMs, speedBps);
              },
            );
          } catch (error) {
            result = _failure(tag, 'Worker error: $error');
          }
          record(index, result);
        }
      }
  
      await Future.wait([
        for (var worker = 0; worker < workerCount; worker++) workerLoop(worker),
      ]);
  
      if (AutoHubCandidateRuntime.instance.activeProbeRunId != probeRunId) {
        throw StateError('The Stage 6 probe core stopped during the worker batch.');
      }
      return [
        for (final result in results) ?result,
      ];
  
  
    } finally {
      _stage6Running = false;
    }
  }

  Future<Map<String, dynamic>> _testOne({
    required int worker,
    required String tag,
    required int runId,
    required String selectorTag,
    required int port,
    required void Function(int bytes, int elapsedMs, int speedBps) onProgress,
  }) async {
    final runtime = AutoHubCandidateRuntime.instance;
    final client = HttpClient()
      ..connectionTimeout = _downloadDeadline
      ..idleTimeout = _downloadDeadline
      ..findProxy = (_) => 'PROXY 127.0.0.1:$port';

    try {
      final selected = await runtime.selectStage6WorkerNode(
        runId: runId,
        selectorTag: selectorTag,
        nodeTag: tag,
      );
      if (!selected) return _failure(tag, 'Worker selector did not confirm node selection.');

      // Both checks use this worker's private inbound. Matching IPs before and
      // after the transfer prove that the worker's route did not drift.
      final expectedEgress = await _readOutboundEgressIp(tag, runId);
      final egressBefore = await _readEgressIp(client);
      if (egressBefore != expectedEgress) {
        return _failure(tag, 'Worker proxy egress does not match the selected outbound.');
      }
      final download = await _download(client, tag, onProgress);
      if (download['passed_tun'] != true) return download;
      final egressAfter = await _readEgressIp(client);
      if (egressAfter != expectedEgress || egressBefore != egressAfter) {
        return _failure(
          tag,
          'Worker egress changed during download; result discarded.',
          elapsedMs: download['elapsed_ms'] as int? ?? 0,
          bytes: download['bytes'] as int? ?? 0,
          speedBps: download['speed_bps'] as int? ?? 0,
        );
      }
      return download;
    } catch (error) {
      return _failure(tag, 'Egress/selection verification failed: $error');
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _readOutboundEgressIp(String tag, int runId) async {
    final result = await CcChannel.instance.probeGetUrl(
      tag,
      runId: runId,
      link: _egressUrl,
      timeoutMs: _egressDeadline.inMilliseconds,
      maxBytes: 1024,
      userAgent: 'LXBox-AutoSubHub-Worker-Attribution/1',
    );
    if (!result.ok || result.status != HttpStatus.ok || result.truncated) {
      throw StateError('Selected outbound egress lookup failed: HTTP ${result.status} ${result.error}');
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
    final request = await client.getUrl(Uri.parse(_egressUrl))
        .timeout(_egressDeadline);
    request.followRedirects = false;
    request.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Worker-Route/1');
    final response = await request.close().timeout(_egressDeadline);
    if (response.statusCode != HttpStatus.ok) {
      throw StateError('Worker egress check returned HTTP ${response.statusCode}.');
    }
    final body = await utf8.decoder.bind(response).join().timeout(_egressDeadline);
    return _parseEgressIp(body);
  }

  Future<Map<String, dynamic>> _download(
    HttpClient client,
    String tag,
    void Function(int bytes, int elapsedMs, int speedBps) onProgress,
  ) async {
    var bytes = 0;
    var firstByteSeen = false;
    var timedOut = false;
    final stopwatch = Stopwatch();
    Timer? hardTimer;

    final operation = () async {
      final request = await client.getUrl(Uri.parse(_downloadUrl));
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Stage6/1');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        return _failure(tag, 'HTTP ${response.statusCode}');
      }

      await for (final chunk in response) {
        if (chunk.isEmpty || timedOut) continue;
        if (!firstByteSeen) {
          firstByteSeen = true;
          stopwatch.start();
          // The 10-second transfer deadline starts with the first payload
          // byte, not DNS/connect/request setup time.
          hardTimer = Timer(_downloadDeadline, () {
            timedOut = true;
            client.close(force: true);
          });
        }
        final remaining = _downloadBytes - bytes;
        bytes += math.min(remaining, chunk.length).toInt();
        final elapsed = stopwatch.elapsedMilliseconds;
        final speed = elapsed <= 0 ? 0 : (bytes * 1000) ~/ elapsed;
        onProgress(bytes, elapsed, speed);
        if (bytes >= _downloadBytes) break;
      }

      if (firstByteSeen && stopwatch.isRunning) stopwatch.stop();
      final elapsed = firstByteSeen
          ? stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt()
          : 0;
      final speed = elapsed > 0 ? (bytes * 1000) ~/ elapsed : 0;
      if (timedOut) {
        return _failure(
          tag,
          '10-second hard timeout after the first payload byte; '
              'downloaded $bytes / $_downloadBytes bytes.',
          elapsedMs: elapsed,
          bytes: bytes,
          speedBps: speed,
        );
      }
      if (bytes != _downloadBytes) {
        return _failure(
          tag,
          'Incomplete download: $bytes / $_downloadBytes bytes.',
          elapsedMs: elapsed,
          bytes: bytes,
          speedBps: speed,
        );
      }
      return {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsed,
        'speed_bps': speed,
        'passed_tun': true,
        'error': '',
      };
    }();

    try {
      return await operation;
    } catch (error) {
      if (firstByteSeen && stopwatch.isRunning) stopwatch.stop();
      final elapsed = firstByteSeen
          ? stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt()
          : 0;
      final reason = timedOut
          ? '10-second hard timeout after the first payload byte'
          : 'Download stream error: $error';
      return _failure(
        tag,
        '$reason; downloaded $bytes / $_downloadBytes bytes.',
        elapsedMs: elapsed,
        bytes: bytes,
        speedBps: elapsed > 0 ? (bytes * 1000) ~/ elapsed : 0,
      );
    } finally {
      hardTimer?.cancel();
    }
  }

  Map<String, dynamic> _failure(
    String tag,
    String error, {
    int elapsedMs = 0,
    int bytes = 0,
    int speedBps = 0,
  }) => {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'speed_bps': speedBps,
        'passed_tun': false,
        'error': error,
      };
}
