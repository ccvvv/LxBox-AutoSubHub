import '../../widgets/safe_bottom.dart';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../services/autohub_probe_handoff.dart';
import '../../services/autohub_candidate_runtime.dart';
import '../../services/autohub_tun_stage_runner.dart';
import '../../services/l10n/locale_controller.dart';

/// Stage 6 diagnostics view using the same isolated worker-proxy runner as the pipeline.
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
  static const String _storageKey = 'autohub_local_tun_results_v1';
  final AutoHubProbeHandoff _handoff = AutoHubProbeHandoff.instance;
  final AutoHubTunStageRunner _runner = AutoHubTunStageRunner();

  bool _running = false;
  int _currentIndex = 0;
  int _total = 0;
  String _status = getLocalText.s("Waiting for stages 1–5.");
  final List<_TunProbeResult> _results = [];

  @override
  void initState() {
    super.initState();
    _handoff.addListener(_onCandidatesChanged);
    _loadSavedResults();
  }

  Future<void> _loadSavedResults() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || !mounted) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      setState(() {
        _results
          ..clear()
          ..addAll([
            for (final item in decoded)
              if (item is Map)
                _TunProbeResult(
                  tag: item['tag']?.toString() ?? '',
                  bytes: (item['bytes'] as num?)?.toInt() ?? 0,
                  elapsedMs: (item['elapsed_ms'] as num?)?.toInt() ?? 0,
                  speedBps: (item['speed_bps'] as num?)?.toInt() ?? 0,
                  error: item['error']?.toString(),
                ),
          ]);
      });
    } catch (_) {
      // Ignore a corrupt local snapshot; the next completed run replaces it.
    }
  }

  @override
  void dispose() {
    _handoff.removeListener(_onCandidatesChanged);
    super.dispose();
  }

  Future<void> _persistResults() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode([
      for (final result in _results)
        {
          'tag': result.tag,
          'bytes': result.bytes,
          'elapsed_ms': result.elapsedMs,
          'speed_bps': result.speedBps,
          'error': result.error,
          'tested_at': DateTime.now().toIso8601String(),
        },
    ]));
  }

  void _onCandidatesChanged() {
    if (!mounted || _running) return;
    setState(() {
      _results.clear();
      _status = _handoff.passedNodeTags.isEmpty
          ? getLocalText.s("No nodes passed all pre-TUN stages.")
          : getLocalText.s("%d nodes received from stages 1–5.", _handoff.passedNodeTags.length);
    });
  }

  Future<void> _run() async {
    if (_running) return;

    final handoffRunId = _handoff.runId;
    final candidates = _handoff.passedNodeTags;
    final runtime = AutoHubCandidateRuntime.instance;
    final probeRunId = runtime.activeProbeRunId;

    if (!_handoff.preTunCompleted || candidates.isEmpty) {
      setState(() => _status = getLocalText.s(
        "Waiting: stages 1–5 have not completed or no node passed all five gates.",
      ));
      return;
    }
    if (probeRunId == null) {
      setState(() => _status = getLocalText.s(
        "The isolated probe core is not active. Start the six-stage pipeline to run Stage 6.",
      ));
      return;
    }
    if (runtime.stage6WorkerSourcePortRanges.isEmpty ||
        runtime.stage6WorkerSelectorTags.isEmpty) {
      setState(() => _status = getLocalText.s(
        "Stage 6 requires VPN mode with an Android TUN inbound. Switch from proxy-only mode and retry.",
      ));
      return;
    }

    setState(() {
      _running = true;
      _currentIndex = 0;
      _total = candidates.length;
      _status = getLocalText.s(
        "Starting Stage 6 through one VPN/TUN with up to 10 concurrent workers for %d passed nodes…",
        candidates.length,
      );
      _results.clear();
    });

    try {
      final results = await _runner.run(
        home: widget.homeController,
        probeRunId: probeRunId,
        handoffRunId: handoffRunId,
        candidateTags: candidates,
        onProgress: (tag, index, total) {
          if (!mounted) return;
          setState(() {
            _currentIndex = index;
            _total = total;
            _status = getLocalText.s("Stage 6 node %d/%d: %s", index, total, tag);
          });
        },
        onStageProgress: (completed, passed, failed, total) {
          if (!mounted) return;
          setState(() {
            _currentIndex = completed;
            _total = total;
            _status = getLocalText.s(
              "Stage 6: %d/%d complete · %d passed · %d failed",
              completed,
              total,
              passed,
              failed,
            );
          });
        },
        onNodeCompleted: (result) async {
          if (!mounted) return;
          setState(() {
            _results.add(_TunProbeResult(
              tag: result['tag']?.toString() ?? '',
              bytes: (result['bytes'] as num?)?.toInt() ?? 0,
              elapsedMs: (result['elapsed_ms'] as num?)?.toInt() ?? 0,
              speedBps: (result['speed_bps'] as num?)?.toInt() ?? 0,
              error: result['passed_tun'] == true
                  ? null
                  : result['error']?.toString() ?? 'Download failed',
            ));
          });
          await _persistResults();
        },
        onNodeProgress: (worker, tag, bytes, elapsedMs, speedBps) {
          if (!mounted) return;
          setState(() => _status = getLocalText.s(
            "Stage 6 · Worker %d · %s · %d / %d bytes · %s",
            worker + 1,
            tag,
            bytes,
            5 * 1024 * 1024,
            _formatSpeed(speedBps),
          ));
        },
      );
      final passed = results.where((result) => result['passed_tun'] == true).length;
      if (mounted) {
        setState(() => _status = getLocalText.s(
          "Stage 6 finished: %d / %d nodes downloaded the complete 5 MiB payload.",
          passed,
          results.length,
        ));
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = getLocalText.s("Stage 6 stopped: %s", error));
      }
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  String _formatSpeed(int bps) => '${(bps / 1000).toStringAsFixed(1)} KB/s';

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _handoff,
      builder: (context, _) {
        final nodes = _handoff.passedNodeTags;
        // Keep probe execution order intact, but present completed measurements
        // as a fastest-first ranking. Failed/empty measurements remain last.
        final rankedResults = List<_TunProbeResult>.of(_results)
          ..sort((a, b) {
            final aSpeed = a.passed ? a.speedBps : -1;
            final bSpeed = b.passed ? b.speedBps : -1;
            return bSpeed.compareTo(aSpeed);
          });
        return ListView(
          padding: const EdgeInsets.all(16).withSafeBottom(context),
          children: [
            Text(
              getLocalText.s("AutoSubHub · Stage 6 worker download"),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              getLocalText.s("This stage accepts only nodes that passed all five upstream gates. One Android VPNService/TUN and one sing-box core run up to 10 concurrent workers. Each worker uses its own selector and source-port range, so its TCP traffic is routed to its candidate without switching the visible VPN node."),
            ),
            const SizedBox(height: 12),
            Text(getLocalText.s("Isolated probe core: %s", getLocalText.s(AutoHubCandidateRuntime.instance.hasActiveProbe ? "Active" : "Stopped"))),
            Text(getLocalText.s("Handoff group: %s", _handoff.group ?? "—")),
            Text(getLocalText.s("Pre-TUN pipeline complete: %s", getLocalText.s(_handoff.preTunCompleted ? "Yes" : "No"))),
            Text(getLocalText.s("Passed all five pre-TUN gates: %d", nodes.length)),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _running || !_handoff.preTunCompleted || nodes.isEmpty ? null : _run,
              icon: const Icon(Icons.play_arrow),
              label: Text(_running
                  ? getLocalText.s("Testing…")
                  : getLocalText.s("Test %d passed nodes with Stage 6 workers", nodes.length)),
            ),
            const SizedBox(height: 12),
            if (_running) ...[
              Row(children: [
                Expanded(child: Text(getLocalText.s("Node %d / %d", _currentIndex, _total))),
                Text(getLocalText.s("%d%%", _total == 0 ? 0 : (_currentIndex * 100 ~/ _total))),
              ]),
              const SizedBox(height: 6),
              LinearProgressIndicator(value: _total == 0 ? null : _currentIndex / _total),
            ],
            Text(_status),
            const SizedBox(height: 12),
            for (var rank = 0; rank < rankedResults.length; rank++)
              Card(
                child: ListTile(
                  leading: Icon(
                    rankedResults[rank].passed
                        ? Icons.check_circle
                        : Icons.error_outline,
                    color: rankedResults[rank].passed
                        ? Colors.green
                        : Colors.orange,
                  ),
                  title: Text(
                    '${rank + 1}. ${rankedResults[rank].tag}',
                  ),
                  subtitle: Text(
                    rankedResults[rank].error ??
                        '${rankedResults[rank].bytes} bytes · ${rankedResults[rank].elapsedMs} ms',
                  ),
                  trailing: Text(
                    rankedResults[rank].passed
                        ? _formatSpeed(rankedResults[rank].speedBps)
                        : getLocalText.s("Failed"),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              getLocalText.s("Stage 6 uses only the completed Stage 1–5 handoff. Each worker keeps its own selector and source-port route until its current download finishes."),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    );
  }
}
