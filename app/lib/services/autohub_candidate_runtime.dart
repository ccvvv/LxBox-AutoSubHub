import '../controllers/home_controller.dart';
import '../vpn/cc_channel.dart';
import '../controllers/subscription_controller.dart';
import 'autohub_candidate_config_builder.dart';
import 'autohub_temporary_config_session.dart';

/// Process-wide owner for the immutable candidate snapshot and isolated probe
/// core used by stages 1–5. Stage 6 temporarily installs a single-TUN config
/// with independent worker selectors and source-port routing, then restores
/// the user's original VPN config and selected node.
class AutoHubCandidateRuntime {
  AutoHubCandidateRuntime._();

  static final AutoHubCandidateRuntime instance = AutoHubCandidateRuntime._();

  final AutoHubTemporaryConfigSession _session = AutoHubTemporaryConfigSession();
  HomeController? _home;
  String? _originalGroup;
  String? _originalNode;
  bool _originalTunnelWasUp = false;
  AutoHubCandidateConfig? _built;
  int? _probeRunId;
  final CcChannel _probeChannel = CcChannel.instance;

  bool get hasActiveSession => _session.hasSession || _home != null;
  bool get hasActiveProbe => _probeRunId != null;
  int? get activeProbeRunId => _probeRunId;
  List<int> get stage6WorkerPorts => _built?.workerPorts ?? const [];
  List<String> get stage6WorkerSelectorTags =>
      _built?.tunWorkerSelectorTags ?? const [];
  List<String> get stage6WorkerSourcePortRanges =>
      _built?.workerSourcePortRanges ?? const [];

  /// Build candidates and start the isolated libbox probe core. No VPN
  /// selector is read or modified and no TUN is created by this path.
  Future<({List<String> tags, int runId, String configJson, List<int> workerPorts, List<String> workerSelectorTags})> startProbe({
    required SubscriptionController subscriptions,
    required List<String> sourceIds,
  }) async {
    if (_probeRunId != null || _session.hasSession) {
      throw StateError('An AutoHub diagnostic session is already active.');
    }
    final built = await AutoHubCandidateConfigBuilder(
      subscriptions: subscriptions,
    ).build(sourceIds: sourceIds);
    final started = await _probeChannel.probeStart(built.probeConfigJson);
    if (!started.ok || started.runId <= 0) {
      throw StateError(started.error.isEmpty
          ? 'Independent sing-box probe core did not start.'
          : started.error);
    }
    _built = built;
    _probeRunId = started.runId;
    return (
      tags: built.candidateTags,
      runId: started.runId,
      configJson: built.configJson,
      workerPorts: built.workerPorts,
      workerSelectorTags: built.workerSelectorTags,
    );
  }

  Future<void> stopProbe() async {
    final runId = _probeRunId;
    if (runId == null) return;
    try {
      await _probeChannel.probeStop(runId);
    } finally {
      _probeRunId = null;
    }
  }

  /// Restart the same isolated candidate core after a temporary VPN/TUN
  /// stage has restored the user's original VPN config. Reuses the exact
  /// candidate snapshot so the next 1000-node batch cannot drift.
  Future<int> restartProbe() async {
    final built = _built;
    if (built == null || _probeRunId != null || _session.hasSession) {
      throw StateError('The candidate probe cannot be restarted in its current state.');
    }
    final started = await _probeChannel.probeStart(built.probeConfigJson);
    if (!started.ok || started.runId <= 0) {
      throw StateError(started.error.isEmpty
          ? 'Independent sing-box probe core did not restart.'
          : started.error);
    }
    _probeRunId = started.runId;
    return started.runId;
  }

  /// Install one live Android VPNService/TUN config for Stage 6. Every
  /// worker selector is an independent sing-box group; its TCP source-port
  /// range is routed to that selector by the single TUN inbound.
  Future<List<String>> activateForTun({required HomeController home}) async {
    final built = _built;
    if (built == null || _probeRunId != null) {
      throw StateError('Complete and stop the independent probe before Stage 6.');
    }
    if (built.tunStage6ConfigJson.isEmpty ||
        built.tunWorkerSelectorTags.isEmpty ||
        built.tunWorkerSelectorTags.length != built.workerSourcePortRanges.length) {
      throw StateError('The single-TUN worker routing config is incomplete.');
    }
    final tunnelWasUp = home.state.tunnelUp;
    final selectedGroup = home.state.selectedGroup;
    final group = selectedGroup == null || selectedGroup.isEmpty
        ? null
        : selectedGroup;
    final originalNode = group != null ? home.state.activeInGroup : null;
    final sessionId = 'autohub-tun-${DateTime.now().microsecondsSinceEpoch}';
    await _session.install(
      sessionId: sessionId,
      config: built.tunStage6ConfigJson,
      liveMarker: built.configMarker,
      tunnelWasUp: tunnelWasUp,
    );
    _home = home;
    _originalGroup = group;
    _originalNode = originalNode;
    _originalTunnelWasUp = tunnelWasUp;

    final deadline = DateTime.now().add(const Duration(seconds: 25));
    Set<String> availableGroups = {};
    while (DateTime.now().isBefore(deadline)) {
      final groups = await _probeChannel.getGroups();
      availableGroups = groups?.map((entry) => entry.tag).toSet() ?? {};
      if (home.state.tunnelUp &&
          built.tunWorkerSelectorTags.every(availableGroups.contains)) {
        // Reloading the live config must not leave the visible VPN selector on
        // a different member. Worker selectors are hidden groups; restore the
        // user's original group/member once, before any worker starts.
        if (group != null) {
          if (!availableGroups.contains(group)) {
            await restore();
            throw StateError('The candidate config did not retain the original VPN group.');
          }
          final groupStateDeadline =
              DateTime.now().add(const Duration(seconds: 5));
          while (DateTime.now().isBefore(groupStateDeadline) &&
              home.state.selectedGroup != group) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          if (home.state.selectedGroup != group) {
            await restore();
            throw StateError('The original VPN direction could not be preserved in the UI.');
          }
          if (originalNode != null) {
            var originalGroupState = await _probeChannel.getGroup(group);
            if (originalGroupState?.selected != originalNode) {
              final restored = await _probeChannel.selectOutbound(group, originalNode);
              if (!restored) {
                await restore();
                throw StateError('Could not preserve the original visible VPN node.');
              }
              originalGroupState = await _probeChannel.getGroup(group);
              if (originalGroupState?.selected != originalNode) {
                await restore();
                throw StateError('The original VPN node selection was not confirmed after reload.');
              }
            }
            final nodeStateDeadline =
                DateTime.now().add(const Duration(seconds: 5));
            while (DateTime.now().isBefore(nodeStateDeadline) &&
                home.state.activeInGroup != originalNode) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
            if (home.state.activeInGroup != originalNode) {
              final synced = await home.selectInGroup(group, originalNode);
              if (!synced || home.state.activeInGroup != originalNode) {
                await restore();
                throw StateError('The original VPN node could not be synchronized back to the visible selector.');
              }
            }
          }
        }
        return built.candidateTags;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await restore();
    throw StateError(
      'The live TUN started, but not all independent Stage 6 worker selectors became available.',
    );
  }

  /// Change only this worker's selector in the active VPN core. This is not
  /// HomeController.switchNode(): it never changes the user's visible group.
  Future<bool> selectStage6TunWorkerNode({
    required String selectorTag,
    required String nodeTag,
  }) async {
    if (!_session.hasSession) {
      throw StateError('The live Stage 6 TUN session is not active.');
    }
    return _probeChannel.selectOutbound(selectorTag, nodeTag);
  }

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
    final originalNode = home.state.activeInGroup;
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
        tunnelWasUp: true,
      );

      _home = home;
      _originalGroup = group;
      _originalNode = originalNode;

      // The final TUN stage switches members of the currently selected live
      // group. Wait for the command-client group snapshot to catch up with the
      // reloaded config before deciding which candidate tags are selectable.
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline) &&
          !built.candidateTags.any(home.state.nodes.contains)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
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
    if (_session.hasSession) {
      await _session.restore();
    }
    final home = _home;
    final group = _originalGroup;
    final node = _originalNode;
    if (home != null && _originalTunnelWasUp && group != null) {
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline) &&
          (home.state.selectedGroup != group ||
              (node != null && !home.state.nodes.contains(node)))) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (!home.state.tunnelUp || home.state.selectedGroup != group) {
        throw StateError('Saved VPN config returned, but the original selector group was not restored.');
      }
      if (node != null) {
        if (!home.state.nodes.contains(node)) {
          throw StateError('Saved VPN config returned, but the original node is missing from its group.');
        }
        if (home.state.activeInGroup != node) {
          final restored = await home.switchNode(node);
          if (!restored || home.state.activeInGroup != node) {
            throw StateError('Original node could not be reselected after restoring the saved VPN config.');
          }
        }
      }
    }
    _home = null;
    _originalGroup = null;
    _originalNode = null;
    _originalTunnelWasUp = false;
  }
}
