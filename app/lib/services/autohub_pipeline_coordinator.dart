import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../controllers/home_controller.dart';
import 'autohub_outbound_gate_tester.dart';
import 'autohub_probe_handoff.dart';
import 'autohub_proxy_download_tester.dart';
import 'autohub_tcp_gate.dart';

/// Sequential local-only coordinator for AutoSubHub stages 1–5.
/// It never uploads receipts, edits subscriptions, or changes the active node.
class AutoHubPipelineCoordinator {
  AutoHubPipelineCoordinator({required HomeController home}) : _home = home;

  final HomeController _home;
  final AutoHubTcpGate _tcp = AutoHubTcpGate();
  final AutoHubOutboundGateTester _outbound = AutoHubOutboundGateTester();
  final AutoHubProxyDownloadTester _download = AutoHubProxyDownloadTester();
  final AutoHubProbeHandoff _handoff = AutoHubProbeHandoff.instance;

  static const String _storageKey = 'autohub_local_probe_results_v1';
  static int _nextRunId = DateTime.now().microsecondsSinceEpoch;

  bool _running = false;
  bool get running => _running;

  Future<List<Map<String, dynamic>>> loadSavedResults() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _save(List<Map<String, dynamic>> results) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(results));
  }

  Future<({Map<String, dynamic> result, AutoHubPreTunVerdict verdict})>
      _testNode(String tag, int index, int total, int probeRunId,
          Map<String, dynamic>? candidateOutbound,
          void Function(String, String, int, int)? onProgress) async {
    var stage = 'tcp';
    var detail = '';
    var tcpPassed = false;
    var proxyPassed = false;
    var appPassed = false;
    var streamPassed = false;
    var downloadPassed = false;
    var tcpStatus = 'not_run';
    var speedBps = 0;
    var bytes = 0;
    var elapsedMs = 0;
    var source = '';

    void progress(String value) => onProgress?.call(tag, value, index, total);

    try {
      progress(stage);
      final tcp = await _tcp.test(tag, candidateOutbound: candidateOutbound);
      tcpStatus = tcp.status;
      tcpPassed = tcp.passed;
      detail = tcp.error;
      if (!tcpPassed) {
        throw _GateStopped('tcp', detail.isEmpty ? tcp.status : detail);
      }

      stage = 'singbox_proxy';
      progress(stage);
      final proxy = await _outbound.testSingBoxProxy(tag, runId: probeRunId);
      proxyPassed = proxy.passed;
      if (!proxyPassed) throw const _GateStopped('singbox_proxy', 'singbox_proxy_failed');

      stage = 'applications';
      progress(stage);
      final apps = await _outbound.testApplications(tag, runId: probeRunId);
      appPassed = apps.passed;
      if (!appPassed) throw const _GateStopped('applications', 'application_gate_failed');

      stage = 'streaming';
      progress(stage);
      final streaming = await _outbound.testStreaming(tag, runId: probeRunId);
      streamPassed = streaming.passed;
      if (!streamPassed) throw const _GateStopped('streaming', 'streaming_gate_failed');

      stage = 'proxy_download';
      progress(stage);
      final download = await _download.test(tag, runId: probeRunId);
      speedBps = download.speedBps;
      bytes = download.bytes;
      elapsedMs = download.elapsedMs;
      source = download.source;
      downloadPassed = download.passed;
      if (!downloadPassed) {
        throw _GateStopped('proxy_download',
            download.reason.isEmpty ? 'proxy_download_failed' : download.reason);
      }
    } on _GateStopped catch (stop) {
      stage = stop.stage;
      detail = stop.reason;
    } catch (error) {
      // A transient error on one node must not discard the remaining batch.
      detail = 'exception:${error.runtimeType}: $error';
    }

    final passed = tcpPassed &&
        proxyPassed &&
        appPassed &&
        streamPassed &&
        downloadPassed;
    return (
      result: <String, dynamic>{
        'tag': tag,
        'stage': stage,
        'tcp_status': tcpStatus,
        'proxy_passed': proxyPassed,
        'applications_passed': appPassed,
        'streaming_passed': streamPassed,
        'download_passed': downloadPassed,
        'speed_bps': speedBps,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'download_source': source,
        'passed_pre_tun': passed,
        'detail': passed ? '' : (detail.isEmpty ? '${stage}_failed' : detail),
        'tested_at': DateTime.now().toIso8601String(),
      },
      verdict: AutoHubPreTunVerdict(
        nodeTag: tag,
        tcpPassedOrNotApplicable: tcpPassed,
        singBoxProxyPassed: proxyPassed,
        applicationGatePassed: appPassed,
        streamingGatePassed: streamPassed,
        proxyDownloadGatePassed: downloadPassed,
      ),
    );
  }

  Future<List<Map<String, dynamic>>> run({
    required String group,
    required List<String> nodeTags,
    required int probeRunId,
    required String configJson,
    void Function(String tag, String stage, int index, int total)? onProgress,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
  }) async {
    if (_running) throw StateError('AutoHub pipeline is already running');
    final uniqueTags = <String>[];
    final seen = <String>{};
    for (final tag in nodeTags) {
      if (tag.trim().isNotEmpty && seen.add(tag)) uniqueTags.add(tag);
    }
    if (uniqueTags.isEmpty) throw StateError('Selected group has no testable nodes');

    _running = true;
    final runId = ++_nextRunId;
    _handoff.beginRun(runId);
    final verdicts = <AutoHubPreTunVerdict>[];
    final results = <Map<String, dynamic>>[];
    try {
      final decodedConfig = jsonDecode(configJson);
      final outboundByTag = <String, Map<String, dynamic>>{};
      if (decodedConfig is Map && decodedConfig['outbounds'] is List) {
        for (final raw in decodedConfig['outbounds'] as List) {
          if (raw is Map && raw['tag'] != null) {
            outboundByTag[raw['tag'].toString()] = Map<String, dynamic>.from(raw);
          }
        }
      }
      for (var index = 0; index < uniqueTags.length; index++) {
        final tag = uniqueTags[index];
        final tested = await _testNode(
          tag, index + 1, uniqueTags.length, probeRunId,
          outboundByTag[tag], onProgress);
        results.add(tested.result);
        verdicts.add(tested.verdict);
        await _save(results);
        onNodeCompleted?.call(Map<String, dynamic>.unmodifiable(tested.result));
      }
      _handoff.publishCompletedResults(
        runId: runId,
        group: group,
        completed: true,
        verdicts: verdicts,
      );
      return results;
    } catch (_) {
      _handoff.clear(runId: runId);
      rethrow;
    } finally {
      _running = false;
    }
  }
}

class _GateStopped implements Exception {
  const _GateStopped(this.stage, this.reason);
  final String stage;
  final String reason;
}
