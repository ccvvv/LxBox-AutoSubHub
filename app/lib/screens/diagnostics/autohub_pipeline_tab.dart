import '../../widgets/safe_bottom.dart';
import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../controllers/subscription_controller.dart';
import '../../services/autohub_pipeline_coordinator.dart';
import '../../services/autohub_subscription_source_repository.dart';
import '../../services/autohub_candidate_runtime.dart';
import '../../services/autohub_canonical_candidate_repository.dart';
import '../../services/autohub_receipt_builder.dart';
import '../../services/autohub_receipt_repository.dart';
import '../../services/autohub_receipt_uploader.dart';
import '../../services/autohub_receipt_consumer_checker.dart';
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
  final Map<String, Map<String, int>> _stageStats = {};
  final AutoHubTunStageRunner _tunRunner = AutoHubTunStageRunner();
  final AutoHubPhoneReceiptBuilder _receiptBuilder = AutoHubPhoneReceiptBuilder();
  final AutoHubReceiptRepository _receiptRepository = AutoHubReceiptRepository();
  AutoHubSavedReceipt? _savedReceipt;
  bool _uploadingReceipt = false;
  bool _checkingConsumption = false;
  bool _running = false;
  bool _canonicalFeedLoading = false;
  AutoHubCanonicalCandidateSnapshot? _lastCanonicalSnapshot;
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
    final receipt = await _receiptRepository.loadLatest();
    if (mounted) {
      setState(() {
        _results = saved;
        _savedReceipt = receipt;
      });
    }
  }

  Future<void> _checkReceiptConsumption() async {
    if (_checkingConsumption) return;
    final receipt = _savedReceipt ?? await _receiptRepository.loadLatest();
    if (receipt == null || receipt.uploadStatus != 'uploaded') return;
    setState(() {
      _checkingConsumption = true;
      _status = getLocalText.s("Checking backend receipt consumption…");
    });
    try {
      final result = await AutoHubReceiptConsumerChecker().check(receipt);
      if (result.consumed) {
        await _receiptRepository.markConsumed(
          receipt.id,
          processedAt: result.processedAt ??
              DateTime.now().toUtc().toIso8601String(),
        );
      }
      final refreshed = await _receiptRepository.loadLatest();
      if (mounted) {
        setState(() {
          _savedReceipt = refreshed;
          _status = result.consumed
              ? getLocalText.s(
                  "Backend consumed this receipt. Workflow run: %s",
                  result.workflowRunId ?? "—",
                )
              : getLocalText.s(
                  "The upload is verified, but the backend has not confirmed consumption yet.",
                );
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = getLocalText.s(
          "Could not check backend consumption: %s",
          error,
        ));
      }
    } finally {
      if (mounted) setState(() => _checkingConsumption = false);
    }
  }

  Future<void> _uploadReceipt() async {
    if (_uploadingReceipt) return;
    final receipt = _savedReceipt ?? await _receiptRepository.loadLatest();
    if (receipt == null) {
      setState(() => _status = getLocalText.s("No local receipt is available to upload."));
      return;
    }
    setState(() {
      _uploadingReceipt = true;
      _status = getLocalText.s("Uploading receipt bundle to AutoSubHub…");
    });
    try {
      final token = await AutoHubGitHubTokenStore().read();
      if (token == null || token.isEmpty) {
        throw StateError('Configure a GitHub token in Settings → AutoSubHub first.');
      }
      final result = await AutoHubReceiptUploader().upload(
        token: token,
        receipt: receipt,
      );
      await _receiptRepository.markUploaded(
        receipt.id,
        remoteCommitSha: result.remoteCommitSha,
      );
      final refreshed = await _receiptRepository.loadLatest();
      if (mounted) {
        setState(() {
          _savedReceipt = refreshed;
          _status = getLocalText.s(
            "Upload verified: %d files read back from GitHub commit %s. Waiting for backend consumption.",
            result.verifiedFiles,
            result.remoteCommitSha.substring(0, 12),
          );
        });
      }
    } catch (error) {
      await _receiptRepository.markUploadFailed(receipt.id, error.toString());
      final refreshed = await _receiptRepository.loadLatest();
      if (mounted) {
        setState(() {
          _savedReceipt = refreshed;
          _status = getLocalText.s(
            "Upload failed; the complete local receipt is retained for retry: %s",
            error,
          );
        });
      }
    } finally {
      if (mounted) setState(() => _uploadingReceipt = false);
    }
  }

  Future<void> _generateReceipt() async {
    if (_running) return;
    final snapshot = _lastCanonicalSnapshot;
    final config = AutoHubCandidateRuntime.instance.builtConfig;
    if (snapshot == null ||
        config == null ||
        !config.isCanonicalAutoHubRun ||
        _results.isEmpty) {
      setState(() => _status = getLocalText.s(
        "A completed official AutoSubHub six-stage run is required before generating a receipt.",
      ));
      return;
    }
    try {
      final bundle = _receiptBuilder.build(
        snapshot: snapshot,
        candidateConfig: config,
        stageResults: _results,
      );
      final saved = await _receiptRepository.savePending(bundle);
      if (mounted) {
        setState(() {
          _savedReceipt = saved;
          _status = getLocalText.s(
            "Receipt saved locally: %d candidates · %d passed · %d failed · %d unsupported. Upload is still pending.",
            bundle.candidateCount,
            bundle.passedCount,
            bundle.failedCount,
            bundle.unsupportedCount,
          );
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = getLocalText.s("Receipt generation failed: %s", error));
      }
    }
  }

  Future<void> _runOfficial() async {
    if (_running || _canonicalFeedLoading) return;
    setState(() {
      _canonicalFeedLoading = true;
      _status = getLocalText.s("Fetching and verifying the official AutoSubHub candidate snapshot…");
    });
    try {
      final snapshot = await AutoHubCanonicalCandidateRepository().fetchLatest();
      if (!mounted) return;
      setState(() {
        _canonicalFeedLoading = false;
        _status = getLocalText.s(
          "Verified official snapshot: %d candidates · %d LxBox-compatible · %d unsupported.",
          snapshot.candidateNodeCount,
          snapshot.exportedNodeCount,
          snapshot.unsupportedNodeCount,
        );
      });
      await _run(canonicalSnapshot: snapshot);
    } catch (error) {
      if (mounted) {
        setState(() {
          _canonicalFeedLoading = false;
          _lastCanonicalSnapshot = null;
          _status = getLocalText.s("Official candidate fetch failed: %s", error);
        });
      }
    }
  }

  Future<void> _run({
    AutoHubCanonicalCandidateSnapshot? canonicalSnapshot,
  }) async {
    final initialState = widget.homeController.state;
    // Stages 1–6 all use the same isolated probe core. Stage 6 assigns each
    // worker a private selector and loopback proxy inbound; it never switches
    // the user's live VPN selector or starts another Android VPN.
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
      _lastCanonicalSnapshot = canonicalSnapshot;
    });
    try {
      if (canonicalSnapshot == null && _selectedSourceIds.isEmpty) {
        throw StateError('Add and select at least one external subscription source.');
      }
      final probe = await AutoHubCandidateRuntime.instance.startProbe(
        subscriptions: widget.subscriptionController,
        sourceIds: canonicalSnapshot == null
            ? _selectedSourceIds.toList(growable: false)
            : const <String>[],
        canonicalSnapshot: canonicalSnapshot,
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
            return probe.runId;
          }

          final handoffRunId = AutoHubProbeHandoff.instance.runId;
          final stage6Results = await _tunRunner.run(
            probeRunId: probe.runId,
            handoffRunId: handoffRunId,
            candidateTags: probe.tags,
            workerPorts: probe.workerPorts,
            workerSelectorTags: probe.workerSelectorTags,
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
                  "Stage 6 · Worker %d · %s · %d / %d bytes · %s",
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

          // The probe core and immutable candidate snapshot stay alive between
          // 1000-node batches. The next batch reuses the same worker selectors.
          return probe.runId;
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
      final mergedResults = await _coordinator.mergeAndSaveStage6Results(
        preTunResults: results,
        stage6Results: _tunResults,
      );
      if (mounted) {
        final preTunPassed = results.where((result) => result['passed_pre_tun'] == true).length;
        final tunPassed = _tunResults.where((result) => result['passed_tun'] == true).length;
        setState(() {
          _results = mergedResults;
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
          getLocalText.s("Automatic six-stage screening: TCP → Sing-box → applications → streaming → proxy download → Stage 6 worker download. Stage 6 uses up to 10 independent loopback proxy workers in the isolated sing-box core; it does not request VPN permission or switch the live VPN selector. Results stay on this phone; no receipt upload or subscription modification."),
        ),
        const SizedBox(height: 12),
        Text(getLocalText.s("VPN: %s", getLocalText.s(state.tunnelUp ? "Connected" : "Disconnected"))),
        Text(getLocalText.s("Group: %s", state.selectedGroup ?? "—")),
        Text(getLocalText.s("Current group nodes: %d (independent candidates are loaded from selected sources)", state.nodes.length)),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _running || _canonicalFeedLoading ? null : _runOfficial,
          icon: const Icon(Icons.verified_outlined),
          label: Text(_canonicalFeedLoading
              ? getLocalText.s("Verifying official candidate feed…")
              : getLocalText.s("Test official AutoSubHub candidate pool")),
        ),
        if (_lastCanonicalSnapshot != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(getLocalText.s(
              "Verified snapshot %s · %d candidates · %d exported · %d unsupported. Only this official run can generate an AutoSubHub receipt.",
              _lastCanonicalSnapshot!.candidateCommit.substring(0, 12),
              _lastCanonicalSnapshot!.candidateNodeCount,
              _lastCanonicalSnapshot!.exportedNodeCount,
              _lastCanonicalSnapshot!.unsupportedNodeCount,
            )),
          ),
        if (_lastCanonicalSnapshot != null && !_running && _results.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: FilledButton.icon(
              onPressed: _generateReceipt,
              icon: const Icon(Icons.receipt_long_outlined),
              label: Text(getLocalText.s("Generate local AutoSubHub receipt")),
            ),
          ),
        if (_savedReceipt != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(getLocalText.s(
              "Local receipt: %s · upload: %s · backend consumption: %s",
              _savedReceipt!.state['candidate_commit']?.toString().substring(0, 12) ?? "—",
              _savedReceipt!.uploadStatus,
              _savedReceipt!.consumerStatus,
            )),
          ),
        if (_savedReceipt != null && _savedReceipt!.uploadStatus != 'uploaded')
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              onPressed: _running || _uploadingReceipt ? null : _uploadReceipt,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: Text(_uploadingReceipt
                  ? getLocalText.s("Uploading receipt…")
                  : getLocalText.s("Upload saved receipt")),
            ),
          ),
        if (_savedReceipt != null &&
            _savedReceipt!.uploadStatus == 'uploaded' &&
            _savedReceipt!.consumerStatus != 'consumed')
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              onPressed: _checkingConsumption ? null : _checkReceiptConsumption,
              icon: const Icon(Icons.sync),
              label: Text(_checkingConsumption
                  ? getLocalText.s("Checking backend…")
                  : getLocalText.s("Check backend consumption")),
            ),
          ),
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
        if (_tunResults.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(getLocalText.s("Stage 6 worker results: %d / %d passed", _tunResults.where((e) => e['passed_tun'] == true).length, _tunResults.length), style: Theme.of(context).textTheme.titleSmall),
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
