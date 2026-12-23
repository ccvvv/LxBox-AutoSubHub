import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/node_spec.dart';
import 'subscription/sources.dart';

/// Local-only subscription source store for AutoHub diagnostics.
///
/// The source list is stored in SharedPreferences; the last fetched raw body
/// for each source is stored under app support. No LXBox subscription entries,
/// config files, receipts, or remote services are modified.
class AutoHubSubscriptionSourceRepository {
  AutoHubSubscriptionSourceRepository({
    SharedPreferences? preferences,
  }) : _preferences = preferences;

  static const _indexKey = 'autohub_probe_sources_v1';
  static const _directoryName = 'autohub_probe_sources';

  SharedPreferences? _preferences;

  Future<SharedPreferences> get _prefs async =>
      _preferences ??= await SharedPreferences.getInstance();

  Future<Directory> get _directory async {
    final root = await getApplicationSupportDirectory();
    final directory = Directory('${root.path}/$_directoryName');
    if (!directory.existsSync()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  String _idFor(String url) =>
      sha256.convert(utf8.encode(url.trim())).toString();

  Future<List<AutoHubSubscriptionSource>> listSources() async {
    final raw = (await _prefs).getString(_indexKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map(AutoHubSubscriptionSource.fromMap)
          .where((source) => source.url.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<AutoHubSubscriptionSource> addSource({
    required String url,
    String? name,
  }) async {
    final normalized = url.trim();
    final uri = Uri.tryParse(normalized);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      throw ArgumentError.value(url, 'url', 'A valid HTTP(S) subscription URL is required.');
    }
    final sources = (await listSources()).toList();
    final existing = sources.where((source) => source.url == normalized);
    if (existing.isNotEmpty) return existing.first;

    final source = AutoHubSubscriptionSource(
      id: _idFor(normalized),
      url: normalized,
      name: (name ?? '').trim().isEmpty ? uri.host : name!.trim(),
      addedAt: DateTime.now(),
    );
    sources.add(source);
    await _saveIndex(sources);
    return source;
  }

  Future<void> removeSource(String sourceId) async {
    final sources = (await listSources())
        .where((source) => source.id != sourceId)
        .toList(growable: false);
    await _saveIndex(sources);
    final directory = await _directory;
    final file = File('${directory.path}/$sourceId.body');
    if (file.existsSync()) await file.delete();
  }

  Future<AutoHubSubscriptionSnapshot> refreshSource(
    String sourceId,
  ) async {
    final sources = (await listSources()).toList();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index < 0) throw StateError('Subscription source was not found.');

    final source = sources[index];
    final fetched = await fetchRaw(UrlSource(source.url));
    final parsed = parseFetched(fetched);
    final now = DateTime.now();
    final updated = source.copyWith(
      lastFetchedAt: now,
      lastNodeCount: parsed.nodes.length,
      lastError: null,
    );
    sources[index] = updated;

    final directory = await _directory;
    final file = File('${directory.path}/$sourceId.body');
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(fetched.body, encoding: utf8, flush: true);
    await temp.rename(file.path);
    await _saveIndex(sources);

    return AutoHubSubscriptionSnapshot(
      source: updated,
      nodes: List<NodeSpec>.unmodifiable(parsed.nodes),
      fetchedAt: now,
      fromCache: false,
    );
  }

  Future<AutoHubSubscriptionSnapshot> loadCached(
    String sourceId,
  ) async {
    final source = (await listSources()).where((s) => s.id == sourceId);
    if (source.isEmpty) throw StateError('Subscription source was not found.');
    final directory = await _directory;
    final file = File('${directory.path}/$sourceId.body');
    if (!file.existsSync()) {
      throw StateError('This source has no locally cached subscription yet.');
    }
    final body = await file.readAsString(encoding: utf8);
    final parsed = parseFetched(FetchResult(body));
    return AutoHubSubscriptionSnapshot(
      source: source.first,
      nodes: List<NodeSpec>.unmodifiable(parsed.nodes),
      fetchedAt: source.first.lastFetchedAt,
      fromCache: true,
    );
  }

  /// Return the exact cached HTTP response bytes as UTF-8 text. Receipt
  /// creation uses this to prove the tested source is byte-for-byte identical
  /// to the backend's published candidate snapshot.
  Future<String> readCachedBody(String sourceId) async {
    final directory = await _directory;
    final file = File('${directory.path}/$sourceId.body');
    if (!file.existsSync()) {
      throw StateError('This source has no locally cached subscription snapshot.');
    }
    return file.readAsString(encoding: utf8);
  }

  Future<void> _saveIndex(List<AutoHubSubscriptionSource> sources) async {
    final prefs = await _prefs;
    await prefs.setString(
      _indexKey,
      jsonEncode(sources.map((source) => source.toMap()).toList()),
    );
  }
}

class AutoHubSubscriptionSource {
  const AutoHubSubscriptionSource({
    required this.id,
    required this.url,
    required this.name,
    required this.addedAt,
    this.lastFetchedAt,
    this.lastNodeCount = 0,
    this.lastError,
  });

  final String id;
  final String url;
  final String name;
  final DateTime addedAt;
  final DateTime? lastFetchedAt;
  final int lastNodeCount;
  final String? lastError;

  AutoHubSubscriptionSource copyWith({
    DateTime? lastFetchedAt,
    int? lastNodeCount,
    String? lastError,
    bool clearError = false,
  }) =>
      AutoHubSubscriptionSource(
        id: id,
        url: url,
        name: name,
        addedAt: addedAt,
        lastFetchedAt: lastFetchedAt ?? this.lastFetchedAt,
        lastNodeCount: lastNodeCount ?? this.lastNodeCount,
        lastError: clearError ? null : (lastError ?? this.lastError),
      );

  Map<String, Object?> toMap() => {
        'id': id,
        'url': url,
        'name': name,
        'addedAt': addedAt.toIso8601String(),
        'lastFetchedAt': lastFetchedAt?.toIso8601String(),
        'lastNodeCount': lastNodeCount,
        'lastError': lastError,
      };

  factory AutoHubSubscriptionSource.fromMap(Map raw) =>
      AutoHubSubscriptionSource(
        id: raw['id']?.toString() ?? '',
        url: raw['url']?.toString() ?? '',
        name: raw['name']?.toString() ?? '',
        addedAt: DateTime.tryParse(raw['addedAt']?.toString() ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        lastFetchedAt: DateTime.tryParse(
          raw['lastFetchedAt']?.toString() ?? '',
        ),
        lastNodeCount: (raw['lastNodeCount'] as num?)?.toInt() ?? 0,
        lastError: raw['lastError']?.toString(),
      );
}

class AutoHubSubscriptionSnapshot {
  const AutoHubSubscriptionSnapshot({
    required this.source,
    required this.nodes,
    required this.fetchedAt,
    required this.fromCache,
  });

  final AutoHubSubscriptionSource source;
  final List<NodeSpec> nodes;
  final DateTime? fetchedAt;
  final bool fromCache;
}
