import 'package:flutter/foundation.dart';

/// Per-node verdicts from the five pre-TUN gates.
///
/// TCP may be explicitly not applicable (for example, UDP/QUIC or a chained
/// outbound) and still proceed, matching the original AutoSubHub policy.
/// Unknown, skipped, incomplete, or infrastructure-error states must be
/// represented as false and therefore cannot enter the TUN candidate list.
class AutoHubPreTunVerdict {
  const AutoHubPreTunVerdict({
    required this.nodeTag,
    required this.tcpPassedOrNotApplicable,
    required this.singBoxProxyPassed,
    required this.applicationGatePassed,
    required this.streamingGatePassed,
    required this.proxyDownloadGatePassed,
  });

  final String nodeTag;
  final bool tcpPassedOrNotApplicable;
  final bool singBoxProxyPassed;
  final bool applicationGatePassed;
  final bool streamingGatePassed;
  final bool proxyDownloadGatePassed;

  bool get passedAllPreTunGates =>
      nodeTag.isNotEmpty &&
      tcpPassedOrNotApplicable &&
      singBoxProxyPassed &&
      applicationGatePassed &&
      streamingGatePassed &&
      proxyDownloadGatePassed;
}

/// Shared boundary between AutoSubHub stages 1–5 and the final VPN/TUN stage.
///
/// Only a completed stage-1–5 run can publish candidates. Stage coordinators
/// must pass one verdict per tested node; this class applies the final gate
/// conjunction and preserves input order.
class AutoHubProbeHandoff extends ChangeNotifier {
  AutoHubProbeHandoff._();

  static final AutoHubProbeHandoff instance = AutoHubProbeHandoff._();

  String? _group;
  List<String> _passedNodeTags = const [];
  int _runId = 0;
  bool _preTunCompleted = false;

  String? get group => _group;
  List<String> get passedNodeTags => List.unmodifiable(_passedNodeTags);
  int get runId => _runId;
  bool get preTunCompleted => _preTunCompleted;

  /// Starts a fresh pipeline and invalidates candidates from the previous run.
  void beginRun(int runId) {
    _runId = runId;
    _group = null;
    _passedNodeTags = const [];
    _preTunCompleted = false;
    notifyListeners();
  }

  /// Publishes only nodes that passed all five pre-TUN gates.
  ///
  /// [completed] must be true only after every candidate has a terminal
  /// verdict. Partial batches must never be published as a final candidate
  /// list. Duplicate tags are removed while preserving their first position.
  void publishCompletedResults({
    required int runId,
    required String group,
    required bool completed,
    required List<AutoHubPreTunVerdict> verdicts,
  }) {
    if (runId != _runId || group.isEmpty || !completed) return;
    final seen = <String>{};
    _passedNodeTags = List.unmodifiable(
      verdicts
          .where((v) => v.passedAllPreTunGates && seen.add(v.nodeTag))
          .map((v) => v.nodeTag),
    );
    _group = group;
    _preTunCompleted = true;
    notifyListeners();
  }

  /// Rebinds completed candidates to the live VPN selector group used by Stage 6.
  void rebindGroup(String group) {
    if (!_preTunCompleted || group.isEmpty) return;
    _group = group;
    notifyListeners();
  }

  /// Clears a completed/aborted run so stale candidates cannot be reused.
  void clear({required int runId}) {
    if (runId != _runId) return;
    _group = null;
    _passedNodeTags = const [];
    _preTunCompleted = false;
    notifyListeners();
  }
}
