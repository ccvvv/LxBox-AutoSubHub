import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:yaml/yaml.dart';

/// Fetches one immutable AutoSubHub candidate snapshot from a single
/// published-subscriptions commit and verifies its canonical node identities.
///
/// The LxBox sing-box document is only the import representation. Receipt
/// identity always comes from the original Clash candidate and its manifest.
class AutoHubCanonicalCandidateRepository {
  AutoHubCanonicalCandidateRepository({http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  static const _apiRoot = 'https://api.github.com/repos/ccvvv/AutoSubHub';
  static const _rawRoot =
      'https://raw.githubusercontent.com/ccvvv/AutoSubHub';
  static const _branch = 'published-subscriptions';
  static const _requestTimeout = Duration(seconds: 45);

  final http.Client _client;
  final bool _ownsClient;

  Future<AutoHubCanonicalCandidateSnapshot> fetchLatest() async {
    try {
      // The published branch also receives phone-receipt commits. Its HEAD is
      // therefore not necessarily the commit that generated the candidate
      // snapshot. Resolve the last-change commit for all four candidate files
      // and require them to have been published atomically together.
      final branchHeadResponse = await _getJson(
        Uri.parse('$_apiRoot/commits/$_branch'),
      );
      final branchHead = branchHeadResponse['sha'];
      if (branchHead is! String || !_isHex(branchHead, 40)) {
        throw const FormatException('AutoSubHub returned an invalid branch HEAD.');
      }
      final histories = await Future.wait([
        _getJsonList(_historyUri('candidate/subscription.yaml')),
        _getJsonList(_historyUri('candidate/manifest.json')),
        _getJsonList(_historyUri('candidate/subscription-lxbox.json')),
        _getJsonList(_historyUri('candidate/lxbox-identity.json')),
      ]);
      final commits = histories.map((items) {
        final sha = items.isEmpty ? '' : items.first['sha'];
        return sha is String ? sha : '';
      }).toList(growable: false);
      if (commits.any((sha) => !_isHex(sha, 40)) ||
          commits[0] != commits[1] ||
          commits[2] != commits[3]) {
        throw const FormatException(
          'Canonical YAML/manifest or LxBox feed/identity sidecar were not updated as matching bundles.',
        );
      }
      // Receipt identity points to the commit that generated the canonical
      // candidate YAML and manifest. Later receipt commits and a separate
      // migration of the LxBox conversion bundle do not change that identity.
      final candidateCommit = commits[0];
      final root = '$_rawRoot/$branchHead/candidate';
      final files = await Future.wait([
        _getBytes(Uri.parse('$root/subscription.yaml')),
        _getBytes(Uri.parse('$root/manifest.json')),
        _getBytes(Uri.parse('$root/subscription-lxbox.json')),
        _getBytes(Uri.parse('$root/lxbox-identity.json')),
      ]);
      return _validate(
        candidateCommit: candidateCommit,
        candidateYamlBytes: files[0],
        manifestBytes: files[1],
        lxboxFeedBytes: files[2],
        identityBytes: files[3],
      );
    } finally {
      if (_ownsClient) _client.close();
    }
  }

  Uri _historyUri(String path) => Uri.https(
        'api.github.com',
        '/repos/ccvvv/AutoSubHub/commits',
        {
          'path': path,
          'sha': _branch,
          'per_page': '1',
        },
      );

  Future<List<Map<String, dynamic>>> _getJsonList(Uri uri) async {
    final bytes = await _getBytes(uri);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! List) {
      throw FormatException('Expected a JSON list from $uri.');
    }
    return decoded
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList(growable: false);
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final bytes = await _getBytes(uri);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw FormatException('Expected a JSON object from $uri.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  Future<List<int>> _getBytes(Uri uri) async {
    final response = await _client
        .get(
          uri,
          headers: const {
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'LxBox-AutoSubHub',
            'Cache-Control': 'no-cache',
          },
        )
        .timeout(_requestTimeout);
    if (response.statusCode != 200) {
      throw StateError(
        'AutoSubHub candidate fetch failed: HTTP ${response.statusCode} for ${uri.path}.',
      );
    }
    return response.bodyBytes;
  }

  AutoHubCanonicalCandidateSnapshot _validate({
    required String candidateCommit,
    required List<int> candidateYamlBytes,
    required List<int> manifestBytes,
    required List<int> lxboxFeedBytes,
    required List<int> identityBytes,
  }) {
    final candidateYamlText = utf8.decode(candidateYamlBytes);
    final yamlRoot = _normalizeYaml(loadYaml(candidateYamlText));
    if (yamlRoot is! Map<String, dynamic> || yamlRoot['proxies'] is! List) {
      throw const FormatException(
        'Canonical candidate YAML has no proxies list.',
      );
    }
    final proxies = (yamlRoot['proxies'] as List)
        .map((value) {
          if (value is! Map<String, dynamic>) {
            throw const FormatException('Malformed canonical candidate proxy.');
          }
          return value;
        })
        .toList(growable: false);

    final manifest = _decodeObject(manifestBytes, 'candidate manifest');
    final identity = _decodeObject(identityBytes, 'LxBox identity sidecar');
    final lxboxDocument = _decodeObject(lxboxFeedBytes, 'LxBox sing-box feed');
    final manifestNodes = manifest['nodes'];
    final identityNodes = identity['nodes'];
    final outbounds = lxboxDocument['outbounds'];
    if (manifestNodes is! List ||
        identityNodes is! List ||
        outbounds is! List) {
      throw const FormatException('Candidate identity bundle is incomplete.');
    }

    final candidateSha256 = _sha256(candidateYamlBytes);
    if (manifest['candidate_sha256'] != candidateSha256 ||
        identity['candidate_sha256'] != candidateSha256) {
      throw const FormatException(
        'Candidate YAML SHA-256 does not match its manifest bundle.',
      );
    }
    if (identity['schema_version'] != 1 ||
        identity['candidate_node_count'] != manifestNodes.length ||
        manifestNodes.length != proxies.length ||
        identityNodes.length != manifestNodes.length) {
      throw const FormatException(
        'Candidate manifest and LxBox identity counts do not match.',
      );
    }
    if (identity['lxbox_feed_sha256'] != _sha256(lxboxFeedBytes)) {
      throw const FormatException(
        'LxBox sing-box feed SHA-256 does not match its identity sidecar.',
      );
    }

    final manifestById = <String, Map<String, dynamic>>{};
    final seenNames = <String>{};
    for (final raw in manifestNodes) {
      if (raw is! Map) {
        throw const FormatException('Malformed candidate manifest node.');
      }
      final node = Map<String, dynamic>.from(raw);
      final id = node['node_id'];
      final fingerprint = node['fingerprint'];
      final name = node['name'];
      if (id is! String ||
          !_isHex(id, 64) ||
          fingerprint != id ||
          name is! String ||
          name.isEmpty ||
          manifestById.containsKey(id) ||
          !seenNames.add(name)) {
        throw const FormatException(
          'Manifest contains an invalid or duplicate canonical node identity.',
        );
      }
      manifestById[id] = node;
    }

    // Recompute the backend's canonical fingerprint from each exact YAML
    // proxy object. Display names are excluded; all other fields participate.
    final proxyIds = <String>{};
    for (final proxy in proxies) {
      final name = proxy['name'];
      if (name is! String || name.isEmpty) {
        throw const FormatException('Canonical proxy has no name.');
      }
      final identityObject = Map<String, dynamic>.from(proxy)..remove('name');
      final fingerprint = sha256
          .convert(utf8.encode(jsonEncode(_sortJson(identityObject))))
          .toString();
      final manifestNode = manifestById[fingerprint];
      if (manifestNode == null || manifestNode['name'] != name) {
        throw const FormatException(
          'Canonical proxy fingerprint does not match the manifest.',
        );
      }
      if (!proxyIds.add(fingerprint)) {
        throw const FormatException('Duplicate canonical proxy fingerprint.');
      }
    }
    if (proxyIds.length != manifestById.length ||
        !proxyIds.containsAll(manifestById.keys)) {
      throw const FormatException(
        'Canonical YAML does not cover the complete candidate manifest.',
      );
    }

    final outboundByTag = <String, Map<String, dynamic>>{};
    for (final raw in outbounds) {
      if (raw is! Map) {
        throw const FormatException('Malformed LxBox outbound.');
      }
      final outbound = Map<String, dynamic>.from(raw);
      final tag = outbound['tag'];
      if (tag is! String || tag.isEmpty || outboundByTag.containsKey(tag)) {
        throw const FormatException('LxBox feed has a missing or duplicate tag.');
      }
      outboundByTag[tag] = outbound;
    }

    final nodeIdsByOutboundTag = <String, String>{};
    final nodeIdsByOutboundSha256 = <String, String>{};
    final unsupportedNodeIds = <String, String>{};
    final seenIdentityIds = <String>{};
    for (final raw in identityNodes) {
      if (raw is! Map) {
        throw const FormatException('Malformed LxBox identity row.');
      }
      final row = Map<String, dynamic>.from(raw);
      final id = row['node_id'];
      final fingerprint = row['fingerprint'];
      final name = row['source_name'];
      final manifestNode = id is String ? manifestById[id] : null;
      if (id is! String ||
          manifestNode == null ||
          fingerprint != id ||
          manifestNode['name'] != name ||
          !seenIdentityIds.add(id)) {
        throw const FormatException(
          'LxBox identity sidecar does not match the canonical manifest.',
        );
      }

      final status = row['status'];
      if (status == 'exported') {
        final tag = row['outbound_tag'];
        final outbound = tag is String ? outboundByTag[tag] : null;
        final expectedHash = row['outbound_sha256'];
        if (tag is! String ||
            outbound == null ||
            expectedHash is! String ||
            !_isHex(expectedHash, 64) ||
            expectedHash != _canonicalObjectSha256(outbound)) {
          throw const FormatException(
            'LxBox outbound does not match its canonical identity mapping.',
          );
        }
        if (nodeIdsByOutboundTag.containsKey(tag)) {
          throw const FormatException('Duplicate LxBox identity outbound tag.');
        }
        nodeIdsByOutboundTag[tag] = id;
        if (nodeIdsByOutboundSha256.containsKey(expectedHash)) {
          throw const FormatException('Duplicate canonical LxBox outbound hash.');
        }
        nodeIdsByOutboundSha256[expectedHash] = id;
      } else if (status == 'unsupported') {
        final reason = row['reason'];
        if (reason is! String || reason.isEmpty) {
          throw const FormatException(
            'Unsupported candidate is missing its conversion reason.',
          );
        }
        unsupportedNodeIds[id] = reason;
      } else {
        throw const FormatException('Unknown LxBox candidate export status.');
      }
    }

    if (seenIdentityIds.length != manifestById.length ||
        !seenIdentityIds.containsAll(manifestById.keys) ||
        outboundByTag.length != nodeIdsByOutboundTag.length ||
        identity['exported_node_count'] != nodeIdsByOutboundTag.length ||
        identity['unsupported_node_count'] != unsupportedNodeIds.length) {
      throw const FormatException(
        'LxBox identity sidecar is incomplete or contains unbound outbounds.',
      );
    }

    return AutoHubCanonicalCandidateSnapshot._(
      candidateCommit: candidateCommit,
      candidateSha256: candidateSha256,
      candidateYamlBytes: List.unmodifiable(candidateYamlBytes),
      manifestBytes: List.unmodifiable(manifestBytes),
      lxboxFeedBytes: List.unmodifiable(lxboxFeedBytes),
      identityBytes: List.unmodifiable(identityBytes),
      manifest: Map.unmodifiable(manifest),
      lxboxDocument: Map.unmodifiable(lxboxDocument),
      nodeIdsByOutboundTag: Map.unmodifiable(nodeIdsByOutboundTag),
      nodeIdsByOutboundSha256: Map.unmodifiable(nodeIdsByOutboundSha256),
      unsupportedNodeIds: Map.unmodifiable(unsupportedNodeIds),
    );
  }

  Map<String, dynamic> _decodeObject(List<int> bytes, String label) {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) throw FormatException('$label is not a JSON object.');
    return Map<String, dynamic>.from(decoded);
  }

  Object? _normalizeYaml(Object? value) {
    if (value is Map) {
      final result = <String, dynamic>{};
      for (final entry in value.entries) {
        if (entry.key is! String) {
          throw const FormatException('Candidate YAML contains a non-string key.');
        }
        result[entry.key as String] = _normalizeYaml(entry.value);
      }
      return result;
    }
    if (value is List) {
      return value.map(_normalizeYaml).toList(growable: false);
    }
    if (value is DateTime) return value.toIso8601String();
    if (value == null || value is String || value is num || value is bool) {
      return value;
    }
    throw FormatException(
      'Candidate YAML contains a non-JSON value: ${value.runtimeType}.',
    );
  }

  Object? _sortJson(Object? value) {
    if (value is Map<String, dynamic>) {
      final keys = value.keys.toList()..sort();
      return {
        for (final key in keys) key: _sortJson(value[key]),
      };
    }
    if (value is List) {
      return value.map(_sortJson).toList(growable: false);
    }
    return value;
  }

  String _canonicalObjectSha256(Map<String, dynamic> value) =>
      sha256
          .convert(utf8.encode(jsonEncode(_sortJson(value))))
          .toString();

  String _sha256(List<int> bytes) => sha256.convert(bytes).toString();

  bool _isHex(String value, int length) =>
      value.length == length && RegExp(r'^[0-9a-f]+$').hasMatch(value);
}

class AutoHubCanonicalCandidateSnapshot {
  const AutoHubCanonicalCandidateSnapshot._({
    required this.candidateCommit,
    required this.candidateSha256,
    required this.candidateYamlBytes,
    required this.manifestBytes,
    required this.lxboxFeedBytes,
    required this.identityBytes,
    required this.manifest,
    required this.lxboxDocument,
    required this.nodeIdsByOutboundTag,
    required this.nodeIdsByOutboundSha256,
    required this.unsupportedNodeIds,
  });

  final String candidateCommit;
  final String candidateSha256;
  final List<int> candidateYamlBytes;
  final List<int> manifestBytes;
  final List<int> lxboxFeedBytes;
  final List<int> identityBytes;
  final Map<String, dynamic> manifest;
  final Map<String, dynamic> lxboxDocument;

  /// Outbound tags are lookup keys only. Values are canonical full node IDs
  /// already verified against the original YAML and manifest fingerprints.
  final Map<String, String> nodeIdsByOutboundTag;
  final Map<String, String> nodeIdsByOutboundSha256;

  /// Full canonical IDs excluded by the backend's LxBox protocol converter.
  final Map<String, String> unsupportedNodeIds;

  int get candidateNodeCount => (manifest['nodes'] as List).length;
  int get exportedNodeCount => nodeIdsByOutboundTag.length;
  int get unsupportedNodeCount => unsupportedNodeIds.length;
}
