import 'dart:convert';
import 'dart:io';

import '../controllers/subscription_controller.dart';
import '../models/server_list.dart';
import '../models/tls_policy.dart';
import 'autohub_subscription_source_repository.dart';

/// Builds a diagnostic-only sing-box config from selected external sources.
///
/// Candidate nodes remain isolated from the user's persisted subscriptions.
/// The probe config retains its no-TUN loopback setup for stages 1–5. The
/// Stage 6 config keeps one real TUN inbound and adds one selector per worker;
/// source-port routing pins each worker's TCP sockets to its own selector.
class AutoHubCandidateConfigBuilder {
  AutoHubCandidateConfigBuilder({
    required SubscriptionController subscriptions,
    AutoHubSubscriptionSourceRepository? repository,
  })  : _subscriptions = subscriptions,
        _repository = repository ?? AutoHubSubscriptionSourceRepository();

  final SubscriptionController _subscriptions;
  final AutoHubSubscriptionSourceRepository _repository;

  static const int maxStage6Workers = 10;
  // Keep all worker ranges below Android/Linux's usual ephemeral range
  // (32768+) and above LxBox's common local proxy inbound ports.
  static const int stage6SourcePortBase = 2768;
  static const int stage6SourcePortsPerWorker = 3000;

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

    final workerCount = candidateTags.length.clamp(1, maxStage6Workers).toInt();
    final ports = await _allocateLoopbackPorts(workerCount);
    final outbounds = decoded['outbounds'];
    if (outbounds is! List) {
      throw const FormatException('Probe config has no outbound list.');
    }
    final existingOutboundTags = outbounds
        .whereType<Map>()
        .map((outbound) => outbound['tag']?.toString() ?? '')
        .where((tag) => tag.isNotEmpty)
        .toSet();
    final existingInboundTags = (decoded['inbounds'] is List
            ? decoded['inbounds'] as List
            : const <dynamic>[])
        .whereType<Map>()
        .map((inbound) => inbound['tag']?.toString() ?? '')
        .where((tag) => tag.isNotEmpty)
        .toSet();

    final selectorTags = <String>[];
    final inboundTags = <String>[];
    final workerInbounds = <Map<String, dynamic>>[];
    final workerRules = <Map<String, dynamic>>[];
    for (var worker = 0; worker < workerCount; worker++) {
      final selectorTag = _uniqueTag('ah_stage6_selector_$worker', existingOutboundTags);
      final inboundTag = _uniqueTag('ah_stage6_inbound_$worker', existingInboundTags);
      selectorTags.add(selectorTag);
      inboundTags.add(inboundTag);
      outbounds.add({
        'type': 'selector',
        'tag': selectorTag,
        'outbounds': candidateTags,
        'default': candidateTags.first,
      });
      workerInbounds.add({
        'type': 'mixed',
        'tag': inboundTag,
        'listen': '127.0.0.1',
        'listen_port': ports[worker],
      });
      workerRules.add({
        'inbound': [inboundTag],
        'action': 'route',
        'outbound': selectorTag,
      });
    }

    final route = decoded['route'];
    if (route is! Map<String, dynamic>) {
      throw const FormatException('Probe config has no route object.');
    }
    final rules = route['rules'];
    if (rules is! List) {
      throw const FormatException('Probe config has no route rules list.');
    }
    // Worker-specific rules must precede the subscription's catch-all/final
    // routing rules. Each probe inbound is pinned to its own selector.
    rules.insertAll(0, workerRules);
    decoded['inbounds'] = workerInbounds;

    // Build the live Stage 6 config separately: preserve the normal TUN
    // inbound(s), then route each worker's TCP source-port block to a private
    // selector. This is one VPNService/TUN, not one tunnel per worker.
    final tunDecoded = jsonDecode(built.configJson);
    if (tunDecoded is! Map<String, dynamic>) {
      throw const FormatException('Live candidate config is not a JSON object.');
    }
    final tunInbounds = tunDecoded['inbounds'];
    if (tunInbounds is! List) {
      throw const FormatException('Live candidate config has no inbounds list.');
    }
    final tunInboundTags = tunInbounds
        .whereType<Map>()
        .where((inbound) => inbound['type'] == 'tun')
        .map((inbound) => inbound['tag']?.toString() ?? '')
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    final tunSelectorTags = <String>[];
    final workerSourcePortRanges = <String>[];
    var tunStage6ConfigJson = '';
    if (tunInboundTags.isNotEmpty) {
      final tunOutbounds = tunDecoded['outbounds'];
      if (tunOutbounds is! List) {
        throw const FormatException('Live candidate config has no outbound list.');
      }
      final tunExistingTags = tunOutbounds
          .whereType<Map>()
          .map((outbound) => outbound['tag']?.toString() ?? '')
          .where((tag) => tag.isNotEmpty)
          .toSet();
      final tunWorkerRules = <Map<String, dynamic>>[];
      for (var worker = 0; worker < workerCount; worker++) {
        final selectorTag = _uniqueTag(
          'ah_stage6_tun_selector_$worker',
          tunExistingTags,
        );
        final start = stage6SourcePortBase +
            worker * stage6SourcePortsPerWorker;
        final end = start + stage6SourcePortsPerWorker - 1;
        final sourcePortRange = '$start:$end';
        tunSelectorTags.add(selectorTag);
        workerSourcePortRanges.add(sourcePortRange);
        tunOutbounds.add({
          'type': 'selector',
          'tag': selectorTag,
          'outbounds': candidateTags,
          'default': candidateTags.first,
        });
        tunWorkerRules.add({
          'inbound': tunInboundTags,
          'package_name': ['com.leadaxe.lxbox'],
          'network': ['tcp'],
          'source_port_range': [sourcePortRange],
          'action': 'route',
          'outbound': selectorTag,
        });
      }
      final tunRoute = tunDecoded['route'];
      if (tunRoute is! Map<String, dynamic>) {
        throw const FormatException('Live candidate config has no route object.');
      }
      final tunRules = tunRoute['rules'];
      if (tunRules is! List) {
        throw const FormatException('Live candidate config has no route rules list.');
      }
      tunRules.insertAll(0, tunWorkerRules);
      tunStage6ConfigJson = jsonEncode(tunDecoded);
    }

    return AutoHubCandidateConfig(
      configJson: built.configJson,
      probeConfigJson: jsonEncode(decoded),
      tunStage6ConfigJson: tunStage6ConfigJson,
      candidateTags: candidateTags,
      sourceNodeCounts: Map.unmodifiable(sourceNodeCounts),
      configMarker: candidateTags.first,
      workerPorts: List.unmodifiable(ports),
      workerSelectorTags: List.unmodifiable(selectorTags),
      workerInboundTags: List.unmodifiable(inboundTags),
      tunWorkerSelectorTags: List.unmodifiable(tunSelectorTags),
      workerSourcePortRanges: List.unmodifiable(workerSourcePortRanges),
    );
  }

  String _uniqueTag(String base, Set<String> occupied) {
    var tag = base;
    var suffix = 1;
    while (!occupied.add(tag)) {
      tag = '${base}_$suffix';
      suffix++;
    }
    return tag;
  }

  /// Bind all ephemeral ports at once so the selected values are distinct.
  /// They are released immediately before the probe core binds its inbounds.
  Future<List<int>> _allocateLoopbackPorts(int count) async {
    final reservations = <ServerSocket>[];
    try {
      for (var i = 0; i < count; i++) {
        reservations.add(
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        );
      }
      return reservations.map((socket) => socket.port).toList(growable: false);
    } finally {
      for (final socket in reservations) {
        await socket.close();
      }
    }
  }
}

class AutoHubCandidateConfig {
  const AutoHubCandidateConfig({
    required this.configJson,
    required this.probeConfigJson,
    required this.tunStage6ConfigJson,
    required this.candidateTags,
    required this.sourceNodeCounts,
    required this.configMarker,
    required this.workerPorts,
    required this.workerSelectorTags,
    required this.workerInboundTags,
    required this.tunWorkerSelectorTags,
    required this.workerSourcePortRanges,
  });

  final String configJson;
  final String probeConfigJson;
  final String tunStage6ConfigJson;
  final List<String> candidateTags;
  final Map<String, int> sourceNodeCounts;
  final String configMarker;
  final List<int> workerPorts;
  final List<String> workerSelectorTags;
  final List<String> workerInboundTags;
  final List<String> tunWorkerSelectorTags;
  final List<String> workerSourcePortRanges;
}
