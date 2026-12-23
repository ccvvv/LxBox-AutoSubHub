import '../../widgets/safe_bottom.dart';
import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../controllers/subscription_controller.dart';
import '../../services/autohub_pipeline_coordinator.dart';
import '../../services/autohub_subscription_source_repository.dart';
import '../../services/autohub_candidate_runtime.dart';
import '../../services/autohub_probe_handoff.dart';
import '../../services/autohub_tun_stage_runner.dart';
import '../../services/autohub_phone_receipt_service.dart';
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
  final Map<String, Map<String, int>> _stageStats = {};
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
  final AutoHubPhoneReceiptService _receiptService = AutoHubPhoneReceiptService();
  final TextEditingController _receiptToken = TextEditingController();
  bool _receiptPending = false;
  bool _receiptUploading = false;
  String _receiptStatus = '';

  @override
  void initState() {
    super.initState();
    _load();
    _loadSources();
    _loadPendingReceipt();
  }

  @override
  void dispose() {
    _sourceUrl.dispose();
    _receiptToken.dispose();
    super.dispose();
  }

  Future<void> _loadPendingReceipt() async {
    final pending = await _receiptService.hasPendingReceipt();
    if (!mounted) return;
    setState(() {
      _receiptPending = pending;
      _receiptStatus = pending
          ? getLocalText.s("A complete receipt is saved locally and ready for manual upload.")
          : '';
    });
  }

  Future<void> _uploadReceipt() async {
    if (_receiptUploading) return;
    final token = _receiptToken.text.trim();
    if (token.isEmpty) {
      setState(() => _receiptStatus = getLocalText.s("Enter a GitHub fine-grained token with Contents read/write access to ccvvv/AutoSubHub."));
      return;
    }
    setState(() {
      _receiptUploading = true;
      _receiptStatus = getLocalText.s("Uploading and verifying the complete receipt bundle…");
    });
    try {
      await _receiptService.uploadPendingReceipt(token);
      if (mounted) {
        _receiptToken.clear();
        setState(() {
          _receiptPending = false;
          _receiptStatus = getLocalText.s("Remote receipt files verified. Backend finalization has been triggered.");
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _receiptStatus = getLocalText.s("Receipt upload failed; the local bundle was retained for retry: %s", error));
      }
    } finally {
      if (mounted) setState(() => _receiptUploading = false);
    }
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
    // Stages 1–5 use the isolated probe core. Stage 6 temporarily installs
    // the same candidate snapshot into the real Android VPNService/TUN core.
    final group = initialState.selectedGroup ?? 'autohub-candidate-pool';

    setState(() {
      _running = true;
      _status = getLocalText.s("Starting stages 1–6…");
      _results = [];
      _tunResults = [];
      _stageStats.clear();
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
                "Group %d/%d: no node passed the first five stages; skipping Stage 6.",
                batchIndex,
                batchTotal,
              ));
            }
            return AutoHubCandidateRuntime.instance.activeProbeRunId;
          }

          final currentProbeRunId =
              AutoHubCandidateRuntime.instance.activeProbeRunId;
          if (currentProbeRunId == null) {
            throw StateError('The isolated candidate probe was not restarted for this batch.');
          }
          final handoffRunId = AutoHubProbeHandoff.instance.runId;
          final stage6Results = await _tunRunner.run(
            home: widget.homeController,
            probeRunId: currentProbeRunId,
            handoffRunId: handoffRunId,
            candidateTags: probe.tags,
            onProgress: (tag, index, total) {
              if (!mounted) return;
              setState(() {
                _activeStage = 'tun';
                _activeTag = tag;
                _index = index;
                _total = total;
                _status = getLocalText.s(
                  "Group %d/%d · Stage 6 %d/%d · %s",
                  batchIndex,
                  batchTotal,
                  index,
                  total,
                  tag,
                );
              });
            },
            onStageProgress: (completed, passed, failed, total) {
              if (!mounted) return;
              setState(() {
                _stageStats['tun'] = {
                  'completed': completed,
                  'passed': passed,
                  'failed': failed,
                  'total': total,
                };
              });
            },
            onNodeCompleted: (result) {
              if (!mounted) return;
              setState(() => _tunResults.add(result));
            },
            onNodeProgress: (worker, tag, bytes, elapsedMs, speedBps) {
              if (!mounted) return;
              setState(() {
                _activeTag = tag;
                _status = getLocalText.s(
                  "Stage 6 · TUN worker %d · %s · %d / %d bytes · %s",
                  worker + 1,
                  tag,
                  bytes,
                  5242880,
                  _speed(speedBps),
                );
              });
            },
          );
          final stage6Passed =
              stage6Results.where((result) => result['passed_tun'] == true).length;
          if (mounted) {
            setState(() => _status = getLocalText.s(
              "Group %d/%d completed Stage 6: %d / %d passed the full 5 MiB download.",
              batchIndex,
              batchTotal,
              stage6Passed,
              stage6Results.length,
            ));
          }

          // Stage 6 restores the original VPN, then restarts the same
          // immutable candidate snapshot for the next 1000-node batch.
          return AutoHubCandidateRuntime.instance.activeProbeRunId;
        },
        onStageProgress: (stage, completed, stagePassed, failed, total) {
          if (!mounted) return;
          setState(() {
            _stageStats[stage] = {
              'completed': completed,
              'passed': stagePassed,
              'failed': failed,
              'total': total,
            };
          });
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
      final selectedSources = _sources
          .where((source) => _selectedSourceIds.contains(source.id))
          .toList(growable: false);
      if (selectedSources.length == 1 &&
          selectedSources.single.url == AutoHubPhoneReceiptService.candidateUrl) {
        try {
          final exactCandidateYaml = await _sourceRepository.readCachedBody(selectedSources.single.id);
          await _receiptService.buildPendingReceipt(
            sourceUrl: selectedSources.single.url,
            sourceBody: exactCandidateYaml,
            preTunResults: results,
            tunResults: _tunResults,
          );
          if (mounted) {
            setState(() {
              _receiptPending = true;
              _receiptStatus = getLocalText.s("Complete receipt validated and saved locally. Enter your GitHub token below to upload it.");
            });
          }
        } catch (error) {
          if (mounted) {
            setState(() => _receiptStatus = getLocalText.s("Receipt was not created because candidate snapshot validation failed: %s", error));
          }
        }
      } else if (mounted) {
        setState(() => _receiptStatus = getLocalText.s("Receipt upload requires exactly one selected source: the official AutoSubHub candidate snapshot. Other source results cannot be consumed by the backend."));
      }
      if (mounted) {
        final preTunPassed = results.where((result) => result['passed_pre_tun'] == true).length;
        final tunPassed = _tunResults.where((result) => result['passed_tun'] == true).length;
        setState(() {
          _results = results;
          _status = getLocalText.s(
            "All 1000-node groups completed. Pre-TUN passed: %d / %d · Stage 6 passed: %d / %d.",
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
    const labels = <String>['TCP', 'Sing-box', 'Apps', 'Streaming', 'Download', 'Stage 6'];
    final active = stages.indexOf(_activeStage);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (var i = 0; i < stages.length; i++)
            Chip(
              avatar: Icon(i < active ? Icons.check_circle : i == active ? Icons.play_circle : Icons.circle_outlined, size: 16),
              label: Text(labels[i]),
              visualDensity: VisualDensity.compact,
            ),
        ]),
        const SizedBox(height: 8),
        for (var i = 0; i < stages.length; i++)
          Builder(builder: (context) {
            final stats = _stageStats[stages[i]] ?? const <String, int>{};
            final completed = stats['completed'] ?? 0;
            final total = stats['total'] ?? 0;
            final passed = stats['passed'] ?? 0;
            final failed = stats['failed'] ?? 0;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(getLocalText.s(
                "Stage %s: %d/%d complete · %d passed · %d failed · %d pending",
                labels[i],
                completed,
                total,
                passed,
                failed,
                total - completed,
              )),
            );
          }),
      ],
    );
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
          getLocalText.s("Automatic six-stage screening: TCP → Sing-box → applications → streaming → proxy download → real VPN/TUN download. Stage 6 uses one Android VPNService/TUN and one sing-box core with up to 10 concurrent workers. Each worker has an independent selector and source-port range, so its TCP traffic is routed to its own candidate without switching the visible VPN node. Each result verifies egress before and after a complete 5 MiB download, with a 10-second hard deadline and a 512 KiB/s minimum. The original VPN config and selected node are restored after each 1000-node batch. Results are saved locally first; a complete validated receipt can be manually uploaded to AutoSubHub. Upload does not directly modify subscriptions."),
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
        const SizedBox(height: 12),
        Text(getLocalText.s("Phone receipt upload"), style: Theme.of(context).textTheme.titleSmall),
        Text(getLocalText.s("The app saves both the Stage 1–5 checkpoint receipt and the complete Stage 1–6 final receipt locally. They are uploaded together manually; the GitHub token is used only for this upload and is not saved.")),
        Text(getLocalText.s("To create a backend-consumable receipt, add and select only this official candidate source:")),
        SelectableText(AutoHubPhoneReceiptService.candidateUrl),
        if (_receiptPending) ...[
          const SizedBox(height: 8),
          TextField(
            controller: _receiptToken,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: getLocalText.s("GitHub fine-grained token"),
              hintText: getLocalText.s("Contents: read and write"),
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _running || _receiptUploading ? null : _uploadReceipt,
            icon: const Icon(Icons.cloud_upload_outlined),
            label: Text(_receiptUploading ? getLocalText.s("Uploading…") : getLocalText.s("Upload complete receipt")),
          ),
        ],
        if (_receiptStatus.isNotEmpty) Text(_receiptStatus),
        if (_tunResults.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(getLocalText.s("Stage 6 real VPN/TUN results: %d / %d passed", _tunResults.where((e) => e['passed_tun'] == true).length, _tunResults.length), style: Theme.of(context).textTheme.titleSmall),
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
