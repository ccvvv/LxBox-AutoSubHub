import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../services/autohub_pipeline_coordinator.dart';

/// Runs AutoSubHub stages 1–5 against the currently selected LXBox group.
class AutoHubPipelineTab extends StatefulWidget {
  const AutoHubPipelineTab({super.key, required this.homeController});

  final HomeController homeController;

  @override
  State<AutoHubPipelineTab> createState() => _AutoHubPipelineTabState();
}

class _AutoHubPipelineTabState extends State<AutoHubPipelineTab> {
  late final AutoHubPipelineCoordinator _coordinator =
      AutoHubPipelineCoordinator(home: widget.homeController);
  List<Map<String, dynamic>> _results = [];
  bool _running = false;
  String _status = 'Ready';
  String _activeTag = '';
  String _activeStage = '';
  int _index = 0;
  int _total = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final saved = await _coordinator.loadSavedResults();
    if (mounted) setState(() => _results = saved);
  }

  Future<void> _run() async {
    final state = widget.homeController.state;
    final group = state.selectedGroup;
    if (!state.tunnelUp || group == null || state.nodes.isEmpty) {
      setState(() => _status = 'Connect VPN and select a group with nodes first.');
      return;
    }
    setState(() {
      _running = true;
      _status = 'Starting stages 1–5…';
      _results = [];
    });
    try {
      final results = await _coordinator.run(
        group: group,
        nodeTags: List<String>.of(state.nodes),
        onProgress: (tag, stage, index, total) {
          if (!mounted) return;
          setState(() {
            _activeTag = tag;
            _activeStage = stage;
            _index = index;
            _total = total;
            _status = '$_index/$_total · $stage · $tag';
          });
        },
      );
      if (mounted) {
        setState(() {
          _results = results;
          final passed = results.where((e) => e['passed_pre_tun'] == true).length;
          _status = 'Completed: $passed / ${results.length} passed stages 1–5.';
        });
      }
    } catch (error) {
      if (mounted) setState(() => _status = 'Stopped: $error');
    } finally {
      if (mounted) setState(() => _running = false);
    }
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
      padding: const EdgeInsets.all(16),
      children: [
        Text('AutoSubHub · stages 1–5',
            style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        const Text(
          'Sequential node screening: physical TCP preflight → sing-box outbound → '
          '3 of 9 application sites → 1 explicit streaming verdict → proxy download. '
          'Results stay on this phone. No receipt upload or subscription modification.',
        ),
        const SizedBox(height: 12),
        Text('VPN: ${state.tunnelUp ? "Connected" : "Disconnected"}'),
        Text('Group: ${state.selectedGroup ?? "—"}'),
        Text('Nodes in group: ${state.nodes.length}'),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _running ? null : _run,
          icon: const Icon(Icons.play_arrow),
          label: Text(_running ? 'Testing…' : 'Start stages 1–5'),
        ),
        if (_running) ...[
          const SizedBox(height: 10),
          LinearProgressIndicator(
            value: _total == 0 ? null : _index / _total,
          ),
          Text('$_activeStage · $_activeTag'),
        ],
        const SizedBox(height: 8),
        Text(_status),
        if (_results.isNotEmpty) ...[
          const Divider(height: 24),
          Text('Local results: $passed / ${_results.length} passed',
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
