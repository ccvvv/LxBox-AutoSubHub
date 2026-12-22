import 'package:flutter/foundation.dart';

/// Shared boundary between AutoSubHub stages 1–5 and the final VPN/TUN stage.
///
/// The stage coordinator must call [publishPassedCandidates] only after all
/// pre-TUN stages have finished. Failed, skipped and unfinished nodes must
/// never be included in that list.
class AutoHubProbeHandoff extends ChangeNotifier {
  AutoHubProbeHandoff._();

  static final AutoHubProbeHandoff instance = AutoHubProbeHandoff._();

  String? _group;
  List<String> _passedNodeTags = const [];
  int _runId = 0;

  String? get group => _group;
  List<String> get passedNodeTags => List.unmodifiable(_passedNodeTags);
  int get runId => _runId;

  /// Starts a fresh pipeline and invalidates candidates from the previous run.
  void beginRun(int runId) {
    _runId = runId;
    _group = null;
    _passedNodeTags = const [];
    notifyListeners();
  }

  /// Publishes the exact nodes that passed every stage before VPN/TUN.
  /// The caller owns the pass/fail decision; this method only de-duplicates
  /// tags while preserving order.
  void publishPassedCandidates({
    required int runId,
    required String group,
    required List<String> nodeTags,
  }) {
    if (runId != _runId || group.isEmpty) return;
    final seen = <String>{};
    _passedNodeTags = List.unmodifiable(
      nodeTags.where((tag) => tag.isNotEmpty && seen.add(tag)),
    );
    _group = group;
    notifyListeners();
  }

  /// Clears a completed/aborted run so stale candidates cannot be reused.
  void clear({required int runId}) {
    if (runId != _runId) return;
    _group = null;
    _passedNodeTags = const [];
    notifyListeners();
  }
}
