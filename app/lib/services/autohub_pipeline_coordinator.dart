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
  AutoHubPipelineCoordinator({required HomeController home})
      : _home = home;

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

  Future<List<Map<String, dynamic>>> run({
    required String group,
    required List<String> nodeTags,
    void Function(String tag, String stage, int index, int total)? onProgress,
  }) async {
    if (_running) throw StateError('AutoHub pipeline is already running');
    if (!_home.state.tunnelUp) throw StateError('LXBox VPN must be connected');
    if (_home.state.selectedGroup != group) {
      throw StateError('Selected group changed');
    }
    _running = true;
    final runId = ++_nextRunId;
    _handoff.beginRun(runId);
    final verdicts = <AutoHubPreTunVerdict>[];
    final results = <Map<String, dynamic>>[];
    try {
      for (var index = 0; index < nodeTags.length; index++) {
        if (!_home.state.tunnelUp || _home.state.selectedGroup != group) {
          throw StateError('VPN or selected group changed; pipeline aborted');
        }
        final tag = nodeTags[index];
        var tcpPassed = false;
        var proxyPassed = false;
        var appPassed = false;
        var streamPassed = false;
        var downloadPassed = false;
        var terminalStage = 'tcp';
        var detail = '';

        onProgress?.call(tag, terminalStage, index + 1, nodeTags.length);
        final tcp = await _tcp.test(tag);
        tcpPassed = tcp.passed;
        detail = tcp.error;
        if (tcpPassed) {
          terminalStage = 'singbox_proxy';
          onProgress?.call(tag, terminalStage, index + 1, nodeTags.length);
          final proxy = await _outbound.testSingBoxProxy(tag);
          proxyPassed = proxy.passed;
          detail = proxyPassed ? '' : 'singbox_proxy_failed';
        }
        if (proxyPassed) {
          terminalStage = 'applications';
          onProgress?.call(tag, terminalStage, index + 1, nodeTags.length);
          final apps = await _outbound.testApplications(tag);
          appPassed = apps.passed;
          detail = appPassed ? '' : 'application_gate_failed';
        }
        if (appPassed) {
          terminalStage = 'streaming';
          onProgress?.call(tag, terminalStage, index + 1, nodeTags.length);
          final streaming = await _outbound.testStreaming(tag);
          streamPassed = streaming.passed;
          detail = streamPassed ? '' : 'streaming_gate_failed';
        }
        if (streamPassed) {
          terminalStage = 'proxy_download';
          onProgress?.call(tag, terminalStage, index + 1, nodeTags.length);
          final download = await _download.test(tag);
          downloadPassed = download.passed;
          detail = downloadPassed ? '' : download.reason;
          results.add({
            'tag': tag,
            'stage': terminalStage,
            'tcp_status': tcp.status,
            'proxy_passed': proxyPassed,
            'applications_passed': appPassed,
            'streaming_passed': streamPassed,
            'download_passed': downloadPassed,
            'speed_bps': download.speedBps,
            'bytes': download.bytes,
            'elapsed_ms': download.elapsedMs,
            'download_source': download.source,
            'passed_pre_tun': downloadPassed,
            'detail': detail,
            'tested_at': DateTime.now().toIso8601String(),
          });
        } else {
          results.add({
            'tag': tag,
            'stage': terminalStage,
            'tcp_status': tcp.status,
            'proxy_passed': proxyPassed,
            'applications_passed': appPassed,
            'streaming_passed': streamPassed,
            'download_passed': false,
            'speed_bps': 0,
            'bytes': 0,
            'elapsed_ms': 0,
            'passed_pre_tun': false,
            'detail': detail.isEmpty ? '${terminalStage}_failed' : detail,
            'tested_at': DateTime.now().toIso8601String(),
          });
        }
        verdicts.add(AutoHubPreTunVerdict(
          nodeTag: tag,
          tcpPassedOrNotApplicable: tcpPassed,
          singBoxProxyPassed: proxyPassed,
          applicationGatePassed: appPassed,
          streamingGatePassed: streamPassed,
          proxyDownloadGatePassed: downloadPassed,
        ));
        await _save(results);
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
