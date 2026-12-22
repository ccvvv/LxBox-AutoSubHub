import '../../widgets/safe_bottom.dart';
import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../controllers/subscription_controller.dart';
import '../../services/autohub_pipeline_coordinator.dart';
import '../../services/autohub_subscription_source_repository.dart';
import '../../services/autohub_candidate_runtime.dart';
import '../../services/autohub_probe_handoff.dart';
import '../../services/autohub_tun_stage_runner.dart';
import '../../services/l10n/locale_controller.dart';

/// Runs AutoSubHub stages 1–6 against the selected candidate subscriptions.
class AutoHubPipelineTab extends StatefulWidget {
  const AutoHubPipelineTab({
    super.key,
    required this.homeController,
    required this.subscriptionController,
  });

  final HomeController homeController;
  final SubscriptionController subscriptionController;

  @override
  State<AutoHubPipelineTab> createState() => _AutoHubPipelineTabState();
}

class _AutoHubPipelineTabState extends State<AutoHubPipelineTab> {
  late final AutoHubPipelineCoordinator _coordinator =
      AutoHubPipelineCoordinator(home: widget.homeController);
  List<Map<String, dynamic>> _results = [];
  final List<Map<String, dynamic>> _liveResults = [];
  List<Map<String, dynamic>> _tunResults = [];
  final AutoHubTunStageRunner _tunRunner = AutoHubTunStageRunner();
  bool _running = false;
  String _status = getLocalText.s("Ready");
  String _activeTag = '';
  String _activeStage = '';
  int _index = 0;
  int _total = 0;
  final AutoHubSubscriptionSourceRepository _sourceRepository =
      AutoHubSubscriptionSourceRepository();
  final TextEditingController _sourceUrl = TextEditingController();
  List<AutoHubSubscriptionSource> _sources = [];
  final Set<String> _selectedSourceIds = {};

  @override
  void initState() {
    super.initState();
    _load();
    _loadSources();
  }

  @override
  void dispose() {
    _sourceUrl.dispose();
    super.dispose();
  }

  Future<void> _loadSources() async {
    final sources = await _sourceRepository.listSources();
    if (!mounted) return;
    setState(() {
      _sources = sources;
      _selectedSourceIds
        ..clear()
        ..addAll(sources.map((source) => source.id));
    });
  }

  Future<void> _addSource() async {
    final url = _sourceUrl.text.trim();
    if (url.isEmpty) return;
    try {
      final source = await _sourceRepository.addSource(url: url);
      _sourceUrl.clear();
      await _loadSources();
      if (mounted) setState(() => _status = getLocalText.s("Added: %s", source.name));
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Stopped: %s", error));
    }
  }

  Future<void> _removeSource(AutoHubSubscriptionSource source) async {
    await _sourceRepository.removeSource(source.id);
    await _loadSources();
  }


  Future<void> _runTunStage() async {
    final handoff = AutoHubProbeHandoff.instance;
    if (!handoff.preTunCompleted || handoff.passedNodeTags.isEmpty) {
      if (mounted) setState(() => _status = getLocalText.s("No nodes passed stages 1–5."));
      return;
    }
    if (!widget.homeController.state.tunnelUp) {
      if (mounted) setState(() => _status = getLocalText.s("Connect VPN to start the final TUN stage."));
      return;
    }
    setState(() {
      _running = true;
      _activeStage = 'tun';
      _index = 0;
      _total = handoff.passedNodeTags.length;
      _batchIndex = 1;
      _batchTotal = 1;
      _tunResults = [];
      _status = getLocalText.s("Activating candidate config for real VPN/TUN testing…");
    });
    try {
      final candidates = await AutoHubCandidateRuntime.instance.activateForTun(
        home: widget.homeController,
      );
      final group = widget.homeController.state.selectedGroup;
      if (group == null || group.isEmpty) {
        throw StateError('The candidate VPN config did not expose a selected group.');
      }
      handoff.rebindGroup(group);
      final results = await _tunRunner.run(
        home: widget.homeController,
        group: group,
        handoffRunId: handoff.runId,
        candidateTags: candidates,
        onProgress: (tag, index, total) {
          if (!mounted) return;
          setState(() {
            _activeTag = tag;
            _index = index;
            _total = total;
            _status = getLocalText.s("VPN/TUN %d/%d · %s", index, total, tag);
          });
        },
        onNodeCompleted: (result) {
          if (!mounted) return;
          setState(() => _tunResults.add(result));
        },
      );
      final passed = results.where((e) => e['passed_tun'] == true).length;
      if (mounted) {
        setState(() => _status = getLocalText.s(
          "All six stages completed. VPN/TUN passed: %d / %d.",
          passed,
          results.length,
        ));
      }
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Stage 6 stopped: %s", error));
    } finally {
      if (AutoHubCandidateRuntime.instance.hasActiveSession) {
        try {
          await AutoHubCandidateRuntime.instance.restore();
        } catch (error) {
          if (mounted) setState(() => _status = getLocalText.s("Restore failed: %s", error));
        }
      }
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _restoreCandidateConfig() async {
    try {
      await AutoHubCandidateRuntime.instance.restore();
      if (mounted) setState(() => _status = getLocalText.s("Original VPN config restored."));
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Restore failed: %s", error));
    }
  }

  Future<void> _load() async {
    final saved = await _coordinator.loadSavedResults();
    if (mounted) setState(() => _results = saved);
  }

  Future<void> _run() async {
    final initialState = widget.homeController.state;
    final group = initialState.selectedGroup;
    if (!initialState.tunnelUp) {
      setState(() => _status = getLocalText.s("Connect LXBox VPN before starting the automatic six-stage test."));
      return;
    }
    if (group == null || group.isEmpty) {
      setState(() => _status = getLocalText.s("Select a VPN group before starting the test."));
      return;
    }

    setState(() {
      _running = true;
      _status = getLocalText.s("Starting stages 1–6…");
      _results = [];
      _tunResults = [];
      _liveResults.clear();
      _index = 0;
      _total = 0;
      _activeTag = '';
      _activeStage = 'tcp';
    });
    try {
      if (_selectedSourceIds.isEmpty) {
        throw StateError('Add and select at least one external subscription source.');
      }
      final probe = await AutoHubCandidateRuntime.instance.startProbe(
        subscriptions: widget.subscriptionController,
        sourceIds: _selectedSourceIds.toList(growable: false),
      );
      final results = await _coordinator.run(
        group: group,
        nodeTags: probe.tags,
        probeRunId: probe.runId,
        configJson: probe.configJson,
        onBatchCompleted: (batchIndex, batchTotal, batchResults) async {
          final batchPassed = batchResults
              .where((result) => result['passed_pre_tun'] == true)
              .length;
          if (batchPassed == 0) {
            if (mounted) {
              setState(() => _status = getLocalText.s(
                "Group %d/%d: no node passed the first five stages; skipping VPN/TUN.",
                batchIndex,
                batchTotal,
              ));
            }
            return null;
          }

          await AutoHubCandidateRuntime.instance.stopProbe();
          try {
            final tunCandidates = await AutoHubCandidateRuntime.instance.activateForTun(
              home: widget.homeController,
            );
            final tunGroup = widget.homeController.state.selectedGroup;
            if (tunGroup == null || tunGroup.isEmpty) {
              throw StateError('The candidate VPN config did not expose a selected group.');
            }
            AutoHubProbeHandoff.instance.rebindGroup(tunGroup);
            final handoffRunId = AutoHubProbeHandoff.instance.runId;
            final tunResults = await _tunRunner.run(
              home: widget.homeController,
              group: tunGroup,
              handoffRunId: handoffRunId,
              candidateTags: tunCandidates,
              onProgress: (tag, index, total) {
                if (!mounted) return;
                setState(() {
                  _activeStage = 'tun';
                  _activeTag = tag;
                  _index = index;
                  _total = total;
                  _status = getLocalText.s(
                    "Group %d/%d · VPN/TUN %d/%d · %s",
                    batchIndex,
                    batchTotal,
                    index,
                    total,
                    tag,
                  );
                });
              },
              onNodeCompleted: (result) {
                if (!mounted) return;
                setState(() => _tunResults.add(result));
              },
            );
            final tunPassed = tunResults.where((result) => result['passed_tun'] == true).length;
            if (mounted) {
              setState(() => _status = getLocalText.s(
                "Group %d/%d completed all six stages: VPN/TUN passed %d / %d.",
                batchIndex,
                batchTotal,
                tunPassed,
                tunResults.length,
              ));
            }
          } finally {
            if (AutoHubCandidateRuntime.instance.hasActiveSession) {
              await AutoHubCandidateRuntime.instance.restore();
            }
          }

          // Restart the same immutable candidate snapshot only when another
          // 1000-node group remains. The final group leaves the probe stopped.
          if (batchIndex < batchTotal) {
            return await AutoHubCandidateRuntime.instance.restartProbe();
          }
          return null;
        },
        onNodeCompleted: (result) {
          if (!mounted) return;
          setState(() => _liveResults.insert(0, result));
        },
        onProgress: (tag, stage, index, total, batchIndex, batchCount) {
          if (!mounted) return;
          setState(() {
            _activeTag = tag;
            _activeStage = stage;
            _index = index;
            _total = total;
            _status = getLocalText.s(
              "Group %d/%d · %d/%d · %s · %s",
              batchIndex,
              batchCount,
              index,
              total,
              stage,
              tag,
            );
          });
        },
      );
      await AutoHubCandidateRuntime.instance.stopProbe();
      if (mounted) {
        final preTunPassed = results.where((result) => result['passed_pre_tun'] == true).length;
        final tunPassed = _tunResults.where((result) => result['passed_tun'] == true).length;
        setState(() {
          _results = results;
          _status = getLocalText.s(
            "All 1000-node groups completed. Pre-TUN passed: %d / %d · VPN/TUN passed: %d / %d.",
            preTunPassed,
            results.length,
            tunPassed,
            _tunResults.length,
          );
        });
      }
    } catch (error) {
      await AutoHubCandidateRuntime.instance.stopProbe();
      if (mounted) setState(() => _status = getLocalText.s("Stopped: %s", error));
    } finally {
      if (AutoHubCandidateRuntime.instance.hasActiveSession) {
        try {
          await AutoHubCandidateRuntime.instance.restore();
        } catch (error) {
          if (mounted) setState(() => _status = getLocalText.s("Restore failed: %s", error));
        }
      }
      if (mounted) setState(() => _running = false);
    }
  }

  Widget _buildStageProgress() {
    const stages = <String>['tcp', 'singbox_proxy', 'applications', 'streaming', 'proxy_download', 'tun'];
    const labels = <String>['TCP', 'Sing-box', 'Apps', 'Streaming', 'Download', 'VPN/TUN'];
    final active = stages.indexOf(_activeStage);
    return Wrap(spacing: 6, runSpacing: 6, children: [
      for (var i = 0; i < stages.length; i++)
        Chip(
          avatar: Icon(i < active ? Icons.check_circle : i == active ? Icons.play_circle : Icons.circle_outlined, size: 16),
          label: Text(labels[i]),
          visualDensity: VisualDensity.compact,
        ),
    ]);
  }
  String _speed(Object? value) {
    final bps = value is num ? value.toDouble() : 0.0;
    return bps <= 0 ? '—' : '${(bps / 1000).toStringAsFixed(1)} KB/s';
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.homeController.state;
    final passed = _results.where((e) => e['passed_pre_tun'] == true).length;
    return ListView(
      padding: const EdgeInsets.all(16).withSafeBottom(context),
      children: [
        Text(getLocalText.s("AutoSubHub · stages 1–6"),
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          getLocalText.s("Automatic six-stage screening: TCP → Sing-box → applications → streaming → proxy download → real Android VPN/TUN download. Connect LXBox VPN first. Results stay on this phone; no receipt upload or subscription modification."),
        ),
        const SizedBox(height: 12),
        Text(getLocalText.s("VPN: %s", getLocalText.s(state.tunnelUp ? "Connected" : "Disconnected"))),
        Text(getLocalText.s("Group: %s", state.selectedGroup ?? "—")),
        Text(getLocalText.s("Current group nodes: %d (independent candidates are loaded from selected sources)", state.nodes.length)),
        const SizedBox(height: 16),
        Text(getLocalText.s("External test sources"),
            style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        TextField(
          controller: _sourceUrl,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(
            labelText: getLocalText.s("URL"),
            hintText: getLocalText.s("https://…"),
            border: const OutlineInputBorder(),
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _running ? null : _addSource,
            icon: const Icon(Icons.add),
            label: Text(getLocalText.s("Add")),
          ),
        ),
        if (_sources.isEmpty)
          Text(getLocalText.s("No external test sources yet."))
        else
          for (final source in _sources)
            CheckboxListTile(
              dense: true,
              value: _selectedSourceIds.contains(source.id),
              onChanged: _running
                  ? null
                  : (checked) => setState(() {
                        if (checked == true) {
                          _selectedSourceIds.add(source.id);
                        } else {
                          _selectedSourceIds.remove(source.id);
                        }
                      }),
              title: Text(source.name),
              subtitle: Text(
                source.lastFetchedAt == null
                    ? source.url
                    : getLocalText.s("%d nodes · %s", source.lastNodeCount, source.url),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              secondary: IconButton(
                tooltip: getLocalText.s("Remove"),
                onPressed: _running ? null : () => _removeSource(source),
                icon: const Icon(Icons.delete_outline),
              ),
            ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _running ? null : _run,
          icon: const Icon(Icons.play_arrow),
          label: Text(_running ? getLocalText.s("Testing…") : getLocalText.s("Start automatic stages 1–6")),
        ),
        if (AutoHubProbeHandoff.instance.preTunCompleted &&
            AutoHubProbeHandoff.instance.passedNodeTags.isNotEmpty) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _running ? null : _runTunStage,
            icon: const Icon(Icons.vpn_key),
            label: Text(getLocalText.s("Run final VPN/TUN stage")),
          ),
        ],
        if (_tunResults.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(getLocalText.s("VPN/TUN results: %d / %d passed", _tunResults.where((e) => e['passed_tun'] == true).length, _tunResults.length), style: Theme.of(context).textTheme.titleSmall),
          for (final result in _tunResults)
            ListTile(
              dense: true,
              leading: Icon(result['passed_tun'] == true ? Icons.check_circle_outline : Icons.error_outline),
              title: Text('${result['tag'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text('${result['error'] ?? ''}', maxLines: 2, overflow: TextOverflow.ellipsis),
              trailing: Text(_speed(result['speed_bps'])),
            ),
        ],
        if (AutoHubCandidateRuntime.instance.hasActiveSession) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _running ? null : _restoreCandidateConfig,
            icon: const Icon(Icons.restore),
            label: Text(getLocalText.s("Restore original VPN config")),
          ),
        ],
        if (_running) ...[
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: Text(getLocalText.s("Node %d / %d", _index, _total))),
            Text(getLocalText.s("%d%%", _total == 0 ? 0 : (_index * 100 ~/ _total))),
          ]),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: _total == 0 ? null : _index / _total),
          const SizedBox(height: 8),
          _buildStageProgress(),
          const SizedBox(height: 8),
          Text(getLocalText.s("Currently testing: %s · %s", _activeStage, _activeTag)),
          if (_liveResults.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(getLocalText.s("Completed nodes: %d", _liveResults.length), style: Theme.of(context).textTheme.titleSmall),
            for (final result in _liveResults.take(8))
              ListTile(dense: true, visualDensity: VisualDensity.compact,
                leading: Icon(result['passed_pre_tun'] == true ? Icons.check_circle_outline : Icons.error_outline),
                title: Text('${result['tag'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${result['stage'] ?? ''} · ${result['detail'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: Text(_speed(result['speed_bps'])),
              ),
          ],
        ],
        const SizedBox(height: 8),
        Text(_status),
        if (_results.isNotEmpty) ...[
          const Divider(height: 24),
          Text(getLocalText.s("Local results: %d / %d passed", passed, _results.length),
              style: Theme.of(context).textTheme.titleSmall),
          for (final result in _results)
            Card(
              child: ListTile(
                leading: Icon(
                  result['passed_pre_tun'] == true
                      ? Icons.check_circle_outline
                      : Icons.cancel_outlined,
                ),
                title: Text('${result['tag'] ?? ''}'),
                subtitle: Text(
                  '${result['stage'] ?? ''} · ${result['detail'] ?? ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Text(_speed(result['speed_bps'])),
              ),
            ),
        ],
      ],
    );
  }
}
