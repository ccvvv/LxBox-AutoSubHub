import 'dart:convert';

import '../controllers/subscription_controller.dart';
import '../models/server_list.dart';
import '../models/tls_policy.dart';
import 'autohub_subscription_source_repository.dart';

/// Builds a diagnostic-only sing-box config from selected external sources.
///
/// The normal SubscriptionController builder is reused, but candidate
/// UserServer containers are passed only to buildProbeConfig(). They are
/// never inserted into the user's persisted subscription entries.
class AutoHubCandidateConfigBuilder {
  AutoHubCandidateConfigBuilder({
    required SubscriptionController subscriptions,
    AutoHubSubscriptionSourceRepository? repository,
  })  : _subscriptions = subscriptions,
        _repository = repository ?? AutoHubSubscriptionSourceRepository();

  final SubscriptionController _subscriptions;
  final AutoHubSubscriptionSourceRepository _repository;

  Future<AutoHubCandidateConfig> build({
    required List<String> sourceIds,
    bool refresh = true,
  }) async {
    final selected = sourceIds.map((id) => id.trim()).where((id) => id.isNotEmpty).toSet();
    if (selected.isEmpty) {
      throw ArgumentError('Select at least one external subscription source.');
    }
    if (_subscriptions.stale) {
      throw StateError('The subscription workspace changed; reopen Diagnostics.');
    }

    final known = await _repository.listSources();
    final byId = {for (final source in known) source.id: source};
    final missing = selected.where((id) => !byId.containsKey(id));
    if (missing.isNotEmpty) {
      throw StateError('A selected external subscription source no longer exists.');
    }

    final candidateLists = <ServerList>[];
    final sourceNodeCounts = <String, int>{};
    final prefixes = <String>[];

    for (final sourceId in selected) {
      final source = byId[sourceId]!;
      final snapshot = refresh
          ? await _repository.refreshSource(sourceId)
          : await _repository.loadCached(sourceId);
      final nodes = snapshot.nodes.where((node) => !node.isGroup && !node.isAddressless).toList(growable: false);
      if (nodes.isEmpty) {
        sourceNodeCounts[sourceId] = 0;
        continue;
      }

      // A per-source prefix prevents same-named nodes from different sources
      // collapsing into one outbound tag during the temporary build.
      final prefix = 'ah_${sourceId.substring(0, sourceId.length < 12 ? sourceId.length : 12)}_';
      prefixes.add(prefix);
      sourceNodeCounts[sourceId] = nodes.length;
      candidateLists.add(
        UserServer(
          id: 'autohub_probe_${sourceId.substring(0, sourceId.length < 24 ? sourceId.length : 24)}',
          name: 'AutoHub probe · ${source.name}',
          enabled: true,
          tagPrefix: prefix,
          detourPolicy: DetourPolicy.defaults,
          tls: TlsPolicy.none,
          rawBody: '',
          nodes: nodes,
        ),
      );
    }

    if (candidateLists.isEmpty) {
      throw StateError('The selected sources contain no directly testable nodes.');
    }
    if (_subscriptions.stale) {
      throw StateError('The subscription workspace changed during candidate refresh.');
    }

    final built = await _subscriptions.buildProbeConfig(candidateLists: candidateLists);
    final candidateTags = built.nodeByEmittedTag.keys
        .where((tag) => prefixes.any(tag.startsWith))
        .toList(growable: false);
    if (candidateTags.isEmpty) {
      throw StateError('The temporary config builder emitted no candidate outbounds.');
    }

    final decoded = jsonDecode(built.configJson);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Probe config is not a JSON object.');
    }
    // The independent ProbeSession deliberately has no TUN platform. Remove
    // all inbound listeners so libbox cannot request an Android VPN interface.
    decoded.remove('inbounds');
    final probeConfigJson = jsonEncode(decoded);

    return AutoHubCandidateConfig(
      configJson: built.configJson,
      probeConfigJson: probeConfigJson,
      candidateTags: candidateTags,
      sourceNodeCounts: Map.unmodifiable(sourceNodeCounts),
      configMarker: candidateTags.first,
    );
  }
}

class AutoHubCandidateConfig {
  const AutoHubCandidateConfig({
    required this.configJson,
    required this.probeConfigJson,
    required this.candidateTags,
    required this.sourceNodeCounts,
    required this.configMarker,
  });

  final String configJson;
  final String probeConfigJson;
  final List<String> candidateTags;
  final Map<String, int> sourceNodeCounts;
  final String configMarker;
}
