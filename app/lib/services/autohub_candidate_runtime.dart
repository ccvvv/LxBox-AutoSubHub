import '../controllers/home_controller.dart';
import '../controllers/subscription_controller.dart';
import 'autohub_candidate_config_builder.dart';
import 'autohub_temporary_config_session.dart';

/// Process-wide owner for the candidate config shared by the Stage 1–5 and
/// Stage 6 diagnostics tabs. The temporary config is restored after Stage 6
/// or by the explicit recovery action in the Stage 1–5 tab.
class AutoHubCandidateRuntime {
  AutoHubCandidateRuntime._();

  static final AutoHubCandidateRuntime instance = AutoHubCandidateRuntime._();

  final AutoHubTemporaryConfigSession _session = AutoHubTemporaryConfigSession();
  AutoHubCandidateConfig? _activeConfig;
  String? _activeSessionId;

  bool get hasActiveSession => _session.hasSession;

  Future<List<String>> install({
    required HomeController home,
    required SubscriptionController subscriptions,
    required List<String> sourceIds,
  }) async {
    if (_session.hasSession) {
      throw StateError('A candidate VPN config is already active. Restore it before starting another run.');
    }
    if (!home.state.tunnelUp) {
      throw StateError('Connect the LXBox VPN before testing candidate subscriptions.');
    }
    final group = home.state.selectedGroup;
    if (group == null || group.isEmpty) {
      throw StateError('Select a proxy group before testing candidate subscriptions.');
    }

    final built = await AutoHubCandidateConfigBuilder(
      subscriptions: subscriptions,
    ).build(sourceIds: sourceIds);
    final sessionId = 'autohub-${DateTime.now().microsecondsSinceEpoch}';
    try {
      await _session.install(
        sessionId: sessionId,
        config: built.configJson,
        liveMarker: built.configMarker,
      );
      _activeConfig = built;
      _activeSessionId = sessionId;

      // The final TUN stage switches members of the currently selected live
      // group. Do not hand off external nodes that the selected group cannot
      // actually select.
      final liveTags = home.state.nodes.toSet();
      final selectable = built.candidateTags
          .where(liveTags.contains)
          .toList(growable: false);
      if (selectable.isEmpty) {
        await restore();
        throw StateError(
          'The temporary config loaded, but the selected group exposes none of its candidate nodes. Select a group that contains the imported nodes and retry.',
        );
      }
      return selectable;
    } catch (_) {
      if (_session.hasSession) {
        try {
          await restore();
        } catch (_) {
          // Preserve the original failure. The explicit restore action remains
          // available if the background process still owns the probe config.
        }
      }
      rethrow;
    }
  }

  Future<void> restore() async {
    if (!_session.hasSession) {
      _activeConfig = null;
      _activeSessionId = null;
      return;
    }
    await _session.restore();
    _activeConfig = null;
    _activeSessionId = null;
  }
}
