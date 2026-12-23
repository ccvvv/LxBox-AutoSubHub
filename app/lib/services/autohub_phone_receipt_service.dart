import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// Builds and uploads the four-file receipt bundle consumed by
/// AutoSubHub's finalize-phone-receipt workflow.
///
/// A receipt is created only for the canonical published candidate snapshot.
/// Arbitrary subscription URLs are deliberately rejected because the backend
/// validates the original YAML hash and full SHA-256 node identities.
class AutoHubPhoneReceiptService {
  static const String candidateUrl =
      'https://raw.githubusercontent.com/ccvvv/AutoSubHub/published-subscriptions/candidate/subscription.yaml';
  static const String _apiRoot = 'https://api.github.com/repos/ccvvv/AutoSubHub';
  static const String _branch = 'probe-receipts';
  static const int _downloadBytes = 5 * 1024 * 1024;
  static const String _downloadUrl =
      'https://speed.cloudflare.com/__down?bytes=5242880';

  final http.Client _client;
  AutoHubPhoneReceiptService({http.Client? client})
      : _client = client ?? http.Client();

  Future<Directory> get _directory async {
    final root = await getApplicationSupportDirectory();
    final dir = Directory('${root.path}/autohub_phone_receipts');
    if (!dir.existsSync()) await dir.create(recursive: true);
    return dir;
  }

  Future<bool> hasPendingReceipt() async =>
      File('${(await _directory).path}/pending.json').exists();

  /// [sourceBody] is the exact cached response fetched by the source loader.
  /// The candidate tag prefix is the source URL's SHA-256-derived prefix.
  Future<void> buildPendingReceipt({
    required String sourceUrl,
    required String sourceBody,
    required List<Map<String, dynamic>> preTunResults,
    required List<Map<String, dynamic>> tunResults,
  }) async {
    if (sourceUrl.trim() != candidateUrl) {
      throw StateError(
        'Receipt upload requires the canonical AutoSubHub candidate snapshot URL.',
      );
    }

    final candidateBytes = utf8.encode(sourceBody);
    final candidateHash = sha256.convert(candidateBytes).toString();

    // Pin the manifest to the exact commit that last changed the candidate
    // YAML, preventing a moving-branch race between snapshot and manifest.
    final commitResponse = await _client.get(Uri.parse(
      '$_apiRoot/commits?path=candidate/subscription.yaml&sha=published-subscriptions&per_page=1',
    ), headers: const {'Accept': 'application/vnd.github+json'}).timeout(
      const Duration(seconds: 30),
    );
    if (commitResponse.statusCode != HttpStatus.ok) {
      throw StateError(
        'Could not identify the published candidate commit: HTTP ${commitResponse.statusCode}.',
      );
    }
    final commits = jsonDecode(commitResponse.body);
    if (commits is! List || commits.isEmpty ||
        commits.first is! Map ||
        (commits.first as Map)['sha'] is! String) {
      throw StateError('GitHub did not return a candidate snapshot commit.');
    }
    final candidateCommit = (commits.first as Map)['sha'] as String;
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(candidateCommit)) {
      throw StateError('Published candidate commit SHA is invalid.');
    }

    final manifestResponse = await _client
        .get(Uri.parse(
          'https://raw.githubusercontent.com/ccvvv/AutoSubHub/$candidateCommit/candidate/manifest.json',
        ))
        .timeout(const Duration(seconds: 30));
    if (manifestResponse.statusCode != HttpStatus.ok) {
      throw StateError(
        'Could not fetch the pinned candidate manifest: HTTP ${manifestResponse.statusCode}.',
      );
    }
    final manifestBody = utf8.decode(manifestResponse.bodyBytes);
    final manifest = jsonDecode(manifestBody);
    if (manifest is! Map<String, dynamic> ||
        manifest['candidate_sha256'] != candidateHash ||
        manifest['nodes'] is! List) {
      throw StateError(
        'Candidate YAML SHA-256 does not match the published manifest; receipt not created.',
      );
    }

    final sourceId = sha256.convert(utf8.encode(candidateUrl)).toString();
    // TagResolver.displayTag inserts one separator space after tagPrefix.
    final tagPrefix = 'ah_${sourceId.substring(0, 12)}_ ';
    final nodeIdsByName = <String, String>{};
    for (final raw in manifest['nodes'] as List) {
      if (raw is! Map) {
        throw StateError('Candidate manifest contains a malformed node.');
      }
      final name = raw['name']?.toString() ?? '';
      final nodeId = raw['node_id']?.toString() ?? '';
      if (name.isEmpty || !RegExp(r'^[0-9a-f]{64}$').hasMatch(nodeId) ||
          nodeIdsByName.containsKey(name)) {
        throw StateError('Candidate manifest contains an invalid or duplicate node identity.');
      }
      nodeIdsByName[name] = nodeId;
    }

    final tagsByName = <String, String>{};
    for (final item in preTunResults) {
      final tag = item['tag']?.toString() ?? '';
      if (!tag.startsWith(tagPrefix)) {
        throw StateError('A tested node does not belong to the canonical candidate source.');
      }
      final name = tag.substring(tagPrefix.length);
      if (name.isEmpty || tagsByName.containsKey(name)) {
        throw StateError('Candidate node tags are not uniquely mapped to manifest names.');
      }
      tagsByName[name] = tag;
    }
    if (tagsByName.length != nodeIdsByName.length ||
        !tagsByName.keys.toSet().containsAll(nodeIdsByName.keys)) {
      throw StateError(
        'LxBox did not import every node in the published snapshot. Upload is blocked to avoid pruning untested nodes.',
      );
    }

    final preByTag = <String, Map<String, dynamic>>{
      for (final item in preTunResults) item['tag'].toString(): item,
    };
    final tunByTag = <String, Map<String, dynamic>>{
      for (final item in tunResults) item['tag'].toString(): item,
    };
    final preTunPassedTags = preTunResults
        .where((item) => item['passed_pre_tun'] == true)
        .map((item) => item['tag'].toString())
        .toSet();
    if (!tunByTag.keys.toSet().containsAll(preTunPassedTags)) {
      throw StateError(
        'Stage 6 did not produce a terminal result for every pre-TUN survivor; receipt upload is blocked.',
      );
    }
    bool isStage6InfrastructureFailure(Map<String, dynamic> item) {
      final error = item['error']?.toString() ?? '';
      return const [
        'Stage 6 requires VPN mode with an Android TUN inbound',
        'Could not establish expected outbound IP',
        'Expected outbound IP is unavailable',
        'traffic did not emerge through its selected candidate',
        'TUN egress changed during download',
        'selector did not confirm candidate selection',
      ].any(error.contains);
    }
    final survivorTunResults = preTunPassedTags
        .map((tag) => tunByTag[tag]!)
        .toList(growable: false);
    if (survivorTunResults.isNotEmpty &&
        survivorTunResults.every(isStage6InfrastructureFailure)) {
      throw StateError(
        'Stage 6 failed at the VPN/TUN routing or attribution layer for every survivor. Receipt upload is blocked to avoid pruning untested nodes.',
      );
    }
    final receiptResults = <Map<String, dynamic>>[];
    for (final entry in nodeIdsByName.entries) {
      final tag = tagsByName[entry.key]!;
      final pre = preByTag[tag]!;
      final tun = tunByTag[tag];
      final prePassed = pre['passed_pre_tun'] == true;
      final tcpStatus = pre['tcp_status']?.toString() ?? 'not_run';
      final tcpPassed = const {'connected', 'not_applicable', 'inconclusive'}
          .contains(tcpStatus);
      final tunPassed = tun?['passed_tun'] == true;
      final bytes = (tun?['bytes'] as num?)?.toInt() ?? 0;
      final elapsed = (tun?['elapsed_ms'] as num?)?.toInt() ?? 0;
      final speed = (tun?['speed_bps'] as num?)?.toInt() ?? 0;
      final passed = prePassed && tunPassed && bytes == _downloadBytes &&
          elapsed > 0 && speed >= 512 * 1024;
      final status = passed
          ? 'passed'
          : (tun != null && bytes == _downloadBytes && speed < 512 * 1024
              ? 'speed_rejected'
              : 'failed');

      receiptResults.add({
        'node_id': entry.value,
        'status': status,
        'download_speed_bps': speed,
        'download_bytes': bytes,
        'download_elapsed_ms': elapsed,
        'passed_pre_tun': prePassed,
        'passed_tun': tunPassed,
        'failed_stage': pre['stage']?.toString() ??
            (tun == null ? 'pre_tun' : 'stage6'),
        'error': tun?['error']?.toString() ??
            pre['detail']?.toString() ?? '',
        'download_check': {
          'status': tunPassed ? 'passed' : 'failed',
          'downloaded_bytes': bytes,
          'expected_download_bytes': _downloadBytes,
          'elapsed_ms': elapsed,
          'speed_bps': speed,
          'endpoint': _downloadUrl,
        },
        'stages': {
          'tcp': {
            'status': tcpPassed ? 'passed' : 'failed',
            'tcp_status': tcpStatus,
          },
          'singbox_proxy': {
            'status': pre['proxy_passed'] == true ? 'passed' : 'failed',
          },
          'applications': {
            'status': pre['applications_passed'] == true ? 'passed' : 'failed',
          },
          'streaming': {
            'status': pre['streaming_passed'] == true ? 'passed' : 'failed',
          },
          'proxy_download': {
            'status': pre['download_passed'] == true ? 'passed' : 'failed',
            'downloaded_bytes': pre['bytes'] ?? 0,
            'elapsed_ms': pre['elapsed_ms'] ?? 0,
            'speed_bps': pre['speed_bps'] ?? 0,
          },
          'stage6_tun': {
            'status': tunPassed ? 'passed' : 'failed',
            'downloaded_bytes': bytes,
            'expected_download_bytes': _downloadBytes,
            'elapsed_ms': elapsed,
            'speed_bps': speed,
            'error': tun?['error']?.toString() ?? '',
          },
        },
        'tested_at': DateTime.now().toUtc().toIso8601String(),
      });
    }

    final preTunReceipt = <String, dynamic>{
      'schema_version': 1,
      'status': 'pre_tun_completed',
      'stage': 'stages_1_to_5',
      'candidate_commit': candidateCommit,
      'candidate_commits': [candidateCommit],
      'candidate_sha256': candidateHash,
      'queue_candidate_count': receiptResults.length,
      'receipt_candidate_count': receiptResults.length,
      'completed_at': DateTime.now().toUtc().toIso8601String(),
      'results': [
        for (final entry in nodeIdsByName.entries)
          () {
            final tag = tagsByName[entry.key]!;
            final pre = preByTag[tag]!;
            return {
              'node_id': entry.value,
              'status': pre['passed_pre_tun'] == true ? 'passed' : 'failed',
              'failed_stage': pre['stage']?.toString() ?? '',
              'error': pre['detail']?.toString() ?? '',
              'tcp_status': pre['tcp_status']?.toString() ?? 'not_run',
              'proxy_passed': pre['proxy_passed'] == true,
              'applications_passed': pre['applications_passed'] == true,
              'streaming_passed': pre['streaming_passed'] == true,
              'proxy_download_passed': pre['download_passed'] == true,
              'proxy_download_bytes': pre['bytes'] ?? 0,
              'proxy_download_elapsed_ms': pre['elapsed_ms'] ?? 0,
              'proxy_download_speed_bps': pre['speed_bps'] ?? 0,
              'tested_at': pre['tested_at']?.toString() ??
                  DateTime.now().toUtc().toIso8601String(),
            };
          }(),
      ],
    };

    final receipt = <String, dynamic>{
      'schema_version': 1,
      'status': 'completed',
      'candidate_commit': candidateCommit,
      'candidate_commits': [candidateCommit],
      'candidate_sha256': candidateHash,
      'queue_candidate_count': receiptResults.length,
      'receipt_candidate_count': receiptResults.length,
      'download_speed_gate_enabled': true,
      'download_probe_bytes': _downloadBytes,
      'download_url': _downloadUrl,
      'download_probe_type': 'full_5_mib_real_android_tun',
      'completed_at': DateTime.now().toUtc().toIso8601String(),
      'results': receiptResults,
    };

    final directory = await _directory;
    final pending = File('${directory.path}/pending.json');
    final temp = File('${pending.path}.tmp');
    await temp.writeAsString(jsonEncode({
      'candidate_yaml': sourceBody,
      'manifest_json': manifestBody,
      'pre_tun_receipt_json': jsonEncode(preTunReceipt),
      'receipt_json': jsonEncode(receipt),
      'candidate_commit': candidateCommit,
      'candidate_sha256': candidateHash,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'status': 'pending_upload',
    }), encoding: utf8, flush: true);
    await temp.rename(pending.path);
  }

  Future<Map<String, dynamic>?> loadPendingReceipt() async {
    final file = File('${(await _directory).path}/pending.json');
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString(encoding: utf8));
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  /// Upload both receipt records and their exact snapshot files in one Git commit. The pending local bundle is
  /// removed only after the remote branch and all four blob SHAs are verified.
  Future<void> uploadPendingReceipt(String token) async {
    final credential = token.trim();
    if (credential.isEmpty) throw ArgumentError('A GitHub token is required.');
    final pending = await loadPendingReceipt();
    if (pending == null) throw StateError('No locally saved receipt is waiting for upload.');

    final candidateYaml = pending['candidate_yaml']?.toString();
    final manifestJson = pending['manifest_json']?.toString();
    final preTunReceiptJson = pending['pre_tun_receipt_json']?.toString();
    final receiptJson = pending['receipt_json']?.toString();
    if (candidateYaml == null || manifestJson == null ||
        preTunReceiptJson == null || receiptJson == null) {
      throw StateError('The saved receipt bundle is incomplete.');
    }

    final headers = <String, String>{
      'Accept': 'application/vnd.github+json',
      'Authorization': 'Bearer $credential',
      'X-GitHub-Api-Version': '2022-11-28',
      'Content-Type': 'application/json',
    };

    Future<Map<String, dynamic>> requestJson(
      String method,
      String path, {
      Map<String, dynamic>? body,
    }) async {
      final uri = Uri.parse('$_apiRoot$path');
      final request = http.Request(method, uri)..headers.addAll(headers);
      if (body != null) request.body = jsonEncode(body);
      final streamed = await _client.send(request).timeout(
        const Duration(seconds: 30),
      );
      final response = await http.Response.fromStream(streamed);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError(
          'GitHub API HTTP ${response.statusCode}: ${response.body}',
        );
      }
      if (response.body.isEmpty) return <String, dynamic>{};
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) throw StateError('GitHub API returned an invalid response.');
      return Map<String, dynamic>.from(decoded);
    }

    Future<Map<String, dynamic>?> requestOptional(
      String method,
      String path,
    ) async {
      try {
        return await requestJson(method, path);
      } on StateError catch (error) {
        if (error.toString().contains('HTTP 404')) return null;
        rethrow;
      }
    }

    String? confirmedCommit;
    for (var attempt = 0; attempt < 3; attempt++) {
      final ref = await requestJson('GET', '/git/ref/heads/$_branch');
      // The backend consumes one latest receipt at a time. Never overwrite a
      // previous bundle until its SHA-256 processing ledger exists.
      final existingLatest = await requestOptional(
        'GET',
        '/contents/receipts/latest.json?ref=$_branch',
      );
      if (existingLatest != null) {
        final rawLatest = await _client.get(Uri.parse(
          'https://raw.githubusercontent.com/ccvvv/AutoSubHub/$_branch/receipts/latest.json',
        )).timeout(const Duration(seconds: 30));
        if (rawLatest.statusCode != HttpStatus.ok) {
          throw StateError('Could not verify the existing pending receipt before upload.');
        }
        final previousReceiptSha = sha256.convert(rawLatest.bodyBytes).toString();
        final processed = await requestOptional(
          'GET',
          '/contents/receipts/processed/$previousReceiptSha.json?ref=published-subscriptions',
        );
        if (processed == null) {
          throw StateError(
            'A previous phone receipt is still awaiting backend consumption. Wait for it to be processed before uploading another receipt.',
          );
        }
      }
      final head = (ref['object'] as Map?)?['sha']?.toString();
      if (head == null || !RegExp(r'^[0-9a-f]{40}$').hasMatch(head)) {
        throw StateError('The receipt branch does not have a valid Git head.');
      }
      final headCommit = await requestJson('GET', '/git/commits/$head');
      final baseTree = (headCommit['tree'] as Map?)?['sha']?.toString();
      if (baseTree == null) throw StateError('Could not read the receipt branch tree.');

      Future<String> createBlob(String content) async {
        final blob = await requestJson('POST', '/git/blobs', body: {
          'content': content,
          'encoding': 'utf-8',
        });
        final sha = blob['sha']?.toString();
        if (sha == null) throw StateError('GitHub did not create a receipt blob.');
        return sha;
      }

      final blobs = await Future.wait([
        createBlob(preTunReceiptJson),
        createBlob(receiptJson),
        createBlob(candidateYaml),
        createBlob(manifestJson),
      ]);
      final tree = await requestJson('POST', '/git/trees', body: {
        'base_tree': baseTree,
        'tree': [
          {'path': 'receipts/pre-tun.json', 'mode': '100644', 'type': 'blob', 'sha': blobs[0]},
          {'path': 'receipts/latest.json', 'mode': '100644', 'type': 'blob', 'sha': blobs[1]},
          {'path': 'receipts/candidate.yaml', 'mode': '100644', 'type': 'blob', 'sha': blobs[2]},
          {'path': 'receipts/manifest.json', 'mode': '100644', 'type': 'blob', 'sha': blobs[3]},
        ],
      });
      final treeSha = tree['sha']?.toString();
      if (treeSha == null) throw StateError('GitHub did not create the receipt tree.');
      final commit = await requestJson('POST', '/git/commits', body: {
        'message': 'Upload complete phone test receipt',
        'tree': treeSha,
        'parents': [head],
      });
      final commitSha = commit['sha']?.toString();
      if (commitSha == null) throw StateError('GitHub did not create the receipt commit.');

      try {
        await requestJson('PATCH', '/git/refs/heads/$_branch', body: {
          'sha': commitSha,
          'force': false,
        });
        final verifiedRef = await requestJson('GET', '/git/ref/heads/$_branch');
        if ((verifiedRef['object'] as Map?)?['sha']?.toString() != commitSha) {
          throw StateError('The remote receipt branch did not confirm the uploaded commit.');
        }
        final paths = [
          'receipts/pre-tun.json',
          'receipts/latest.json',
          'receipts/candidate.yaml',
          'receipts/manifest.json',
        ];
        for (var i = 0; i < paths.length; i++) {
          final file = await requestJson(
            'GET',
            '/contents/${paths[i]}?ref=$_branch',
          );
          if (file['sha']?.toString() != blobs[i]) {
            throw StateError('Remote verification failed for ${paths[i]}.');
          }
        }
        confirmedCommit = commitSha;
        break;
      } on StateError catch (error) {
        if (attempt == 2 || !error.toString().contains('HTTP 422')) rethrow;
      }
    }

    if (confirmedCommit == null) {
      throw StateError('Receipt upload could not update the remote branch after three attempts.');
    }

    final directory = await _directory;
    final pendingFile = File('${directory.path}/pending.json');
    if (pendingFile.existsSync()) {
      final uploadedFile = File('${directory.path}/uploaded-${DateTime.now().millisecondsSinceEpoch}.json');
      await pendingFile.rename(uploadedFile.path);
    }
  }
}
