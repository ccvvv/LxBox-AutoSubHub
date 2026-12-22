import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../controllers/subscription_controller.dart';
import '../models/server_list.dart';
import '../models/tls_policy.dart';
import 'autohub_subscription_source_repository.dart';
import 'autohub_canonical_candidate_repository.dart';
import 'subscription/sources.dart' show FetchResult, parseFetched;

/// Builds a diagnostic-only sing-box config from selected external sources.
///
/// Candidate nodes remain isolated from the user's persisted subscriptions.
/// The probe config adds one independent selector and loopback mixed inbound
/// per Stage 6 worker; inbound-specific route rules prevent cross-worker
/// selector interference.
class AutoHubCandidateConfigBuilder {
  AutoHubCandidateConfigBuilder({
    required SubscriptionController subscriptions,
    AutoHubSubscriptionSourceRepository? repository,
  })  : _subscriptions = subscriptions,
        _repository = repository ?? AutoHubSubscriptionSourceRepository();

  final SubscriptionController _subscriptions;
  final AutoHubSubscriptionSourceRepository _repository;

  static const int maxStage6Workers = 10;

  Future<AutoHubCandidateConfig> build({
    required List<String> sourceIds,
    AutoHubCanonicalCandidateSnapshot? canonicalSnapshot,
    bool refresh = true,
  }) async {
    final selected = sourceIds.map((id) => id.trim()).where((id) => id.isNotEmpty).toSet();
    if (selected.isEmpty && canonicalSnapshot == null) {
      throw ArgumentError('Select an external source or load the official candidate pool.');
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
    const canonicalPrefix = 'ah_official_';
    final canonicalNodeIdsByEmittedTag = <String, String>{};
    final canonicalUnmappedNodeIds = <String, String>{};

    if (canonicalSnapshot != null) {
      final feedText = utf8.decode(canonicalSnapshot.lxboxFeedBytes);
      final parsed = parseFetched(FetchResult(feedText));
      final canonicalNodes = parsed.nodes
          .where((node) => !node.isGroup && !node.isAddressless)
          .toList(growable: false);
      final parsedOutboundHashes = <String>{};
      for (final node in canonicalNodes) {
        final outboundHash = _outboundSha256(node.rawSource);
        if (!parsedOutboundHashes.add(outboundHash) ||
            !canonicalSnapshot.nodeIdsByOutboundSha256
                .containsKey(outboundHash)) {
          throw StateError(
            'The official LxBox feed contains a duplicate or unmapped outbound payload.',
          );
        }
      }
      prefixes.add(canonicalPrefix);
      sourceNodeCounts['autohub-official-candidate'] =
          canonicalSnapshot.candidateNodeCount;
      candidateLists.add(
        UserServer(
          id: 'autohub_official_candidate',
          name: 'AutoSubHub official candidate pool',
          enabled: true,
          tagPrefix: canonicalPrefix,
          detourPolicy: DetourPolicy.defaults,
          tls: TlsPolicy.none,
          rawBody: feedText,
          nodes: canonicalNodes,
        ),
      );
      canonicalUnmappedNodeIds.addAll(canonicalSnapshot.unsupportedNodeIds);
    }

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
    if (canonicalSnapshot != null) {
      final seenCanonicalOutboundHashes = <String>{};
      for (final entry in built.nodeByEmittedTag.entries) {
        if (!entry.key.startsWith(canonicalPrefix)) continue;
        final outboundHash = _outboundSha256(entry.value.rawSource);
        final nodeId =
            canonicalSnapshot.nodeIdsByOutboundSha256[outboundHash];
        if (nodeId == null ||
            !seenCanonicalOutboundHashes.add(outboundHash) ||
            canonicalNodeIdsByEmittedTag.containsKey(entry.key)) {
          throw StateError(
            'The official candidate outbound-content identity mapping is missing or ambiguous.',
          );
        }
        canonicalNodeIdsByEmittedTag[entry.key] = nodeId;
      }
      for (final entry in canonicalSnapshot.nodeIdsByOutboundSha256.entries) {
        if (!seenCanonicalOutboundHashes.contains(entry.key)) {
          canonicalUnmappedNodeIds[entry.value] =
              'verified_outbound_not_emitted_by_lxbox_builder';
        }
      }
      final mappedIds = canonicalNodeIdsByEmittedTag.values.toSet();
      final unmappedExportedIds = canonicalSnapshot.nodeIdsByOutboundSha256.values
          .where((id) => !mappedIds.contains(id))
          .toSet();
      if (mappedIds.length + unmappedExportedIds.length !=
          canonicalSnapshot.exportedNodeCount ||
          canonicalUnmappedNodeIds.length !=
              canonicalSnapshot.unsupportedNodeCount +
                  unmappedExportedIds.length) {
        throw StateError('Official candidate identity coverage is inconsistent.');
      }
    }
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
    // routing rules. Each inbound is pinned to exactly one worker selector.
    rules.insertAll(0, workerRules);
    decoded['inbounds'] = workerInbounds;

    return AutoHubCandidateConfig(
      configJson: built.configJson,
      probeConfigJson: jsonEncode(decoded),
      candidateTags: candidateTags,
      sourceNodeCounts: Map.unmodifiable(sourceNodeCounts),
      configMarker: candidateTags.first,
      workerPorts: List.unmodifiable(ports),
      workerSelectorTags: List.unmodifiable(selectorTags),
      workerInboundTags: List.unmodifiable(inboundTags),
      canonicalSnapshot: canonicalSnapshot,
      canonicalNodeIdsByEmittedTag:
          Map.unmodifiable(canonicalNodeIdsByEmittedTag),
      canonicalUnmappedNodeIds: Map.unmodifiable(canonicalUnmappedNodeIds),
    );
  }

  String _outboundSha256(String rawSource) {
    if (rawSource.trim().isEmpty) {
      throw StateError('An official LxBox node has no original outbound payload.');
    }
    final decoded = jsonDecode(rawSource);
    if (decoded is! Map) {
      throw const FormatException('Official LxBox outbound source is not a JSON object.');
    }
    final normalized = <String, dynamic>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String) {
        throw const FormatException('Official LxBox outbound contains a non-string key.');
      }
      normalized[entry.key as String] = entry.value;
    }
    return sha256
        .convert(utf8.encode(jsonEncode(_sortJson(normalized))))
        .toString();
  }

  Object? _sortJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return {
        for (final key in keys) key: _sortJson(value[key]),
      };
    }
    if (value is List) return value.map(_sortJson).toList(growable: false);
    return value;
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
    required this.candidateTags,
    required this.sourceNodeCounts,
    required this.configMarker,
    required this.workerPorts,
    required this.workerSelectorTags,
    required this.workerInboundTags,
    this.canonicalSnapshot,
    this.canonicalNodeIdsByEmittedTag = const {},
    this.canonicalUnmappedNodeIds = const {},
  });

  final String configJson;
  final String probeConfigJson;
  final List<String> candidateTags;
  final Map<String, int> sourceNodeCounts;
  final String configMarker;
  final List<int> workerPorts;
  final List<String> workerSelectorTags;
  final List<String> workerInboundTags;
  final AutoHubCanonicalCandidateSnapshot? canonicalSnapshot;
  final Map<String, String> canonicalNodeIdsByEmittedTag;
  final Map<String, String> canonicalUnmappedNodeIds;

  bool get isCanonicalAutoHubRun => canonicalSnapshot != null;
}
