import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../controllers/home_controller.dart';
import 'autohub_outbound_gate_tester.dart';
import 'autohub_probe_handoff.dart';
import 'autohub_proxy_download_tester.dart';
import 'autohub_tcp_gate.dart';
import 'autohub_stage_result_merge.dart';

/// Batch-gated local-only AutoSubHub stages 1–6.
///
/// Every node completes TCP preflight before any survivor enters Sing-box;
/// each later stage receives only the nodes that passed the previous stage.
/// Each 1000-node batch also awaits its real VPN/TUN stage before the next batch.
class AutoHubPipelineCoordinator {
  AutoHubPipelineCoordinator({required HomeController home});

  final AutoHubTcpGate _tcp = AutoHubTcpGate();
  final AutoHubOutboundGateTester _outbound = AutoHubOutboundGateTester();
  final AutoHubProxyDownloadTester _download = AutoHubProxyDownloadTester();
  final AutoHubProbeHandoff _handoff = AutoHubProbeHandoff.instance;

  static const String _storageKey = 'autohub_local_probe_results_v1';
  static const int _tcpConcurrency = 300;
  static const int _stageConcurrency = 20;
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


  /// Persist one complete per-candidate record after Stage 6 has finished.
  /// Stage 6 failures and nodes skipped by earlier gates remain explicit.
  Future<List<Map<String, dynamic>>> mergeAndSaveStage6Results({
    required List<Map<String, dynamic>> preTunResults,
    required List<Map<String, dynamic>> stage6Results,
  }) async {
    final merged = mergeAutoHubStage6Results(
      preTunResults: preTunResults,
      stage6Results: stage6Results,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(merged));
    return merged;
  }

  Future<void> _save(List<_AutoHubNodeRun> nodes) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _storageKey,
      jsonEncode(nodes.map((node) => node.toResult()).toList()),
    );
  }

  Future<List<Map<String, dynamic>>> run({
    required String group,
    required List<String> nodeTags,
    required int probeRunId,
    required String configJson,
    void Function(String tag, String stage, int index, int total, int batchIndex, int batchCount)? onProgress,
    void Function(String stage, int completed, int passed, int failed, int total)? onStageProgress,
    void Function(int batchIndex, int batchTotal)? onBatchProgress,
    Future<int?> Function(int batchIndex, int batchTotal, List<Map<String, dynamic>> batchResults)? onBatchCompleted,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
  }) async {
    if (_running) throw StateError('AutoHub pipeline is already running');

    final uniqueTags = <String>[];
    final seen = <String>{};
    for (final tag in nodeTags) {
      if (tag.trim().isNotEmpty && seen.add(tag)) uniqueTags.add(tag);
    }
    if (uniqueTags.isEmpty) {
      throw StateError('Selected group has no testable nodes');
    }

    _running = true;
    final runId = ++_nextRunId;
    _handoff.beginRun(runId);
    var activeProbeRunId = probeRunId;
    try {
      final decodedConfig = jsonDecode(configJson);
      final outboundByTag = <String, Map<String, dynamic>>{};
      if (decodedConfig is Map && decodedConfig['outbounds'] is List) {
        for (final raw in decodedConfig['outbounds'] as List) {
          if (raw is Map && raw['tag'] != null) {
            outboundByTag[raw['tag'].toString()] =
                Map<String, dynamic>.from(raw);
          }
        }
      }

      final nodes = uniqueTags
          .map((tag) => _AutoHubNodeRun(
                tag: tag,
                outbound: outboundByTag[tag],
              ))
          .toList(growable: false);

      // Process candidates in groups of at most 1000. Each group completes
      // all five pre-TUN gates and awaited VPN/TUN stage before the next group begins. The final group
      // may contain any positive number of nodes below 1000.
      const batchSize = 1000;
      final batchTotal = (nodes.length + batchSize - 1) ~/ batchSize;
      for (var batchOffset = 0;
          batchOffset < nodes.length;
          batchOffset += batchSize) {
        final batchIndex = batchOffset ~/ batchSize + 1;
        final batchEnd =
            (batchOffset + batchSize).clamp(0, nodes.length).toInt();
        final batchNodes = nodes.sublist(batchOffset, batchEnd);
        onBatchProgress?.call(batchOffset ~/ batchSize + 1, batchTotal);

        // Stage 1: finish TCP preflight for the entire batch first.
        await _runStage(
          nodes,
          stage: 'tcp',
          eligible: batchNodes,
          concurrency: _tcpConcurrency,
          onProgress: onProgress,
          onStageProgress: onStageProgress,
          batchIndex: batchIndex,
          batchCount: batchTotal,
          test: (node) async {
            final result = await _tcp.test(
              node.tag,
              candidateOutbound: node.outbound,
            );
            node.tcpStatus = result.status;
            node.tcpPassed = result.passed;
            if (!result.passed) {
              node.fail('tcp', result.error.isEmpty ? result.status : result.error);
            }
          },
        );
  
        // Stage 2: only TCP-pass / not-applicable / inconclusive nodes proceed.
        final tcpSurvivors = batchNodes.where((node) => node.tcpPassed).toList();
        await _runStage(
          nodes,
          stage: 'singbox_proxy',
          eligible: tcpSurvivors,
          concurrency: _stageConcurrency,
          onProgress: onProgress,
          onStageProgress: onStageProgress,
          batchIndex: batchIndex,
          batchCount: batchTotal,
          test: (node) async {
            final result = await _outbound.testSingBoxProxy(
              node.tag,
              runId: activeProbeRunId,
            );
            node.proxyPassed = result.passed;
            if (!result.passed) node.fail('singbox_proxy', 'singbox_proxy_failed');
          },
        );
  
        // Stage 3: application sites run only after the Sing-box gate passes.
        final proxySurvivors =
            tcpSurvivors.where((node) => node.proxyPassed).toList();
        await _runStage(
          nodes,
          stage: 'applications',
          eligible: proxySurvivors,
          concurrency: _stageConcurrency,
          onProgress: onProgress,
          onStageProgress: onStageProgress,
          batchIndex: batchIndex,
          batchCount: batchTotal,
          test: (node) async {
            final result = await _outbound.testApplications(
              node.tag,
              runId: activeProbeRunId,
            );
            node.appPassed = result.passed;
            if (!result.passed) {
              node.fail('applications', 'application_gate_failed');
            }
          },
        );
  
        // Stage 4: streaming checks receive application-pass nodes only.
        final appSurvivors =
            proxySurvivors.where((node) => node.appPassed).toList();
        await _runStage(
          nodes,
          stage: 'streaming',
          eligible: appSurvivors,
          concurrency: _stageConcurrency,
          onProgress: onProgress,
          onStageProgress: onStageProgress,
          batchIndex: batchIndex,
          batchCount: batchTotal,
          test: (node) async {
            final result = await _outbound.testStreaming(
              node.tag,
              runId: activeProbeRunId,
            );
            node.streamPassed = result.passed;
            if (!result.passed) {
              node.fail('streaming', 'streaming_gate_failed');
            }
          },
        );
  
        // Stage 5: download is strictly last and receives streaming-pass nodes.
        final streamSurvivors =
            appSurvivors.where((node) => node.streamPassed).toList();
        await _runStage(
          nodes,
          stage: 'proxy_download',
          eligible: streamSurvivors,
          concurrency: _stageConcurrency,
          onProgress: onProgress,
          onStageProgress: onStageProgress,
          batchIndex: batchIndex,
          batchCount: batchTotal,
          test: (node) async {
            final result = await _download.test(
              node.tag,
              runId: activeProbeRunId,
            );
            node.speedBps = result.speedBps;
            node.bytes = result.bytes;
            node.elapsedMs = result.elapsedMs;
            node.downloadSource = result.source;
            node.downloadPassed = result.passed;
            if (!result.passed) {
              node.fail(
                'proxy_download',
                result.reason.isEmpty ? 'proxy_download_failed' : result.reason,
              );
            }
          },
        );
        // Publish this batch temporarily so the real VPN/TUN runner can
        // consume only its own pre-TUN survivors. The callback is awaited:
        // the next 1000-node batch cannot start until Stage 6 has finished.
        _handoff.publishCompletedResults(
          runId: runId,
          group: group,
          completed: true,
          verdicts: batchNodes.map((node) => node.toVerdict()).toList(),
        );
        final nextProbeRunId = await onBatchCompleted?.call(
          batchIndex,
          batchTotal,
          batchNodes.map((node) => node.toResult()).toList(growable: false),
        );
        if (nextProbeRunId != null) activeProbeRunId = nextProbeRunId;
  
  
      }

      final results = <Map<String, dynamic>>[];
      final verdicts = <AutoHubPreTunVerdict>[];
      for (final node in nodes) {
        final result = node.toResult();
        results.add(result);
        verdicts.add(node.toVerdict());
        onNodeCompleted?.call(Map<String, dynamic>.unmodifiable(result));
      }
      await _save(nodes);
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

  Future<void> _runStage(
    List<_AutoHubNodeRun> allNodes, {
    required String stage,
    required List<_AutoHubNodeRun> eligible,
    required int concurrency,
    required void Function(String, String, int, int, int, int)? onProgress,
    required void Function(String, int, int, int, int)? onStageProgress,
    required int batchIndex,
    required int batchCount,
    required Future<void> Function(_AutoHubNodeRun node) test,
  }) async {
    // Empty stages are valid: if the previous gate passed no nodes, skip this
    // stage without creating an empty Future.wait or reporting fake progress.
    if (eligible.isEmpty) {
      onStageProgress?.call(stage, 0, 0, 0, 0);
      return;
    }
    if (concurrency <= 0) {
      throw ArgumentError.value(concurrency, 'concurrency', 'Must be greater than zero');
    }

    var completed = 0;
    var passed = 0;
    var failed = 0;
    onStageProgress?.call(stage, 0, 0, 0, eligible.length);

    // Concurrency is a ceiling, not a required batch size. The final batch may
    // contain fewer nodes, and each batch completes before the next one starts.
    // This preserves the hard stage barrier even for 1..(concurrency - 1) nodes.
    for (var offset = 0; offset < eligible.length; offset += concurrency) {
      final end = (offset + concurrency).clamp(0, eligible.length).toInt();
      final batch = eligible.sublist(offset, end);
      await Future.wait([
        for (var i = 0; i < batch.length; i++)
          () async {
            final node = batch[i];
            node.stage = stage;
            onProgress?.call(node.tag, stage, offset + i + 1, eligible.length, batchIndex, batchCount);
            try {
              await test(node);
            } catch (error) {
              // A node-level failure must not prevent the rest of this stage.
              node.fail(
                stage,
                'exception:${error.runtimeType}: $error',
              );
            }
            completed++;
            if (node.stagePassed(stage)) {
              passed++;
            } else {
              failed++;
            }
            onStageProgress?.call(stage, completed, passed, failed, eligible.length);
          }(),
      ]);
      await _save(allNodes);
    }
  }
}

class _AutoHubNodeRun {
  _AutoHubNodeRun({required this.tag, required this.outbound});

  final String tag;
  final Map<String, dynamic>? outbound;

  String stage = 'tcp';
  String detail = '';
  String tcpStatus = 'not_run';
  bool tcpPassed = false;
  bool proxyPassed = false;
  bool appPassed = false;
  bool streamPassed = false;
  bool downloadPassed = false;
  int speedBps = 0;
  int bytes = 0;
  int elapsedMs = 0;
  String downloadSource = '';

  void fail(String failedStage, String reason) {
    stage = failedStage;
    detail = reason;
  }

  bool get passed =>
      tcpPassed && proxyPassed && appPassed && streamPassed && downloadPassed;

  bool stagePassed(String value) => switch (value) {
        'tcp' => tcpPassed,
        'singbox_proxy' => proxyPassed,
        'applications' => appPassed,
        'streaming' => streamPassed,
        'proxy_download' => downloadPassed,
        _ => false,
      };


  Map<String, dynamic> toResult() => {
        'tag': tag,
        'stage': stage,
        'tcp_status': tcpStatus,
        'tcp_passed': tcpPassed,
        'proxy_passed': proxyPassed,
        'applications_passed': appPassed,
        'streaming_passed': streamPassed,
        'download_passed': downloadPassed,
        'speed_bps': speedBps,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'download_source': downloadSource,
        'passed_pre_tun': passed,
        'detail': passed ? '' : (detail.isEmpty ? '${stage}_failed' : detail),
        'tested_at': DateTime.now().toIso8601String(),
      };

  AutoHubPreTunVerdict toVerdict() => AutoHubPreTunVerdict(
        nodeTag: tag,
        tcpPassedOrNotApplicable: tcpPassed,
        singBoxProxyPassed: proxyPassed,
        applicationGatePassed: appPassed,
        streamingGatePassed: streamPassed,
        proxyDownloadGatePassed: downloadPassed,
      );
}
