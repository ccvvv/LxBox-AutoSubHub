import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import 'autohub_receipt_repository.dart';

/// Fine-grained GitHub token storage. The Android plugin encrypts values with
/// Android Keystore-backed key wrapping; the token is never put in preferences
/// or receipt files.
class AutoHubGitHubTokenStore {
  AutoHubGitHubTokenStore()
      : _storage = FlutterSecureStorage(aOptions: AndroidOptions());

  static const _key = 'autohub_github_receipt_token_v1';
  final FlutterSecureStorage _storage;

  Future<String?> read() => _storage.read(key: _key);

  Future<void> save(String token) async {
    final value = token.trim();
    if (!_looksLikeToken(value)) {
      throw ArgumentError('Enter a valid GitHub fine-grained token.');
    }
    await _storage.write(key: _key, value: value);
  }

  Future<void> clear() => _storage.delete(key: _key);

  bool _looksLikeToken(String value) =>
      value.startsWith('github_pat_') || value.startsWith('ghp_');
}

class AutoHubReceiptUploadResult {
  const AutoHubReceiptUploadResult({
    required this.remoteCommitSha,
    required this.verifiedFiles,
  });

  final String remoteCommitSha;
  final int verifiedFiles;
}

/// Uploads the three-file receipt bundle as one Git Data API commit, then
/// reads every file back from the exact commit before reporting success.
class AutoHubReceiptUploader {
  AutoHubReceiptUploader({http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  static const _apiRoot = 'https://api.github.com/repos/ccvvv/AutoSubHub';
  static const _rawRoot =
      'https://raw.githubusercontent.com/ccvvv/AutoSubHub';
  static const _branch = 'published-subscriptions';

  final http.Client _client;
  final bool _ownsClient;

  Future<AutoHubReceiptUploadResult> upload({
    required String token,
    required AutoHubSavedReceipt receipt,
  }) async {
    final authToken = token.trim();
    if (authToken.isEmpty) throw ArgumentError('GitHub token is missing.');
    try {
      final files = <String, List<int>>{
        'receipts/latest.json': utf8.encode(receipt.receiptJson),
        'receipts/candidate.yaml': utf8.encode(receipt.candidateYaml),
        'receipts/manifest.json': utf8.encode(receipt.manifestJson),
      };

      final ref = await _requestJson(
        'GET',
        Uri.parse('$_apiRoot/git/ref/heads/$_branch'),
        token: authToken,
      );
      final headSha = _string(ref['object'] is Map
          ? (ref['object'] as Map)['sha']
          : null);
      if (!_isSha(headSha)) {
        throw StateError('GitHub returned an invalid published-subscriptions ref.');
      }

      final parent = await _requestJson(
        'GET',
        Uri.parse('$_apiRoot/git/commits/$headSha'),
        token: authToken,
      );
      final treeSha = _string(parent['tree'] is Map
          ? (parent['tree'] as Map)['sha']
          : null);
      if (!_isSha(treeSha)) {
        throw StateError('GitHub returned an invalid base tree.');
      }

      final blobs = <String, String>{};
      for (final entry in files.entries) {
        final blob = await _requestJson(
          'POST',
          Uri.parse('$_apiRoot/git/blobs'),
          token: authToken,
          body: {
            'content': base64Encode(entry.value),
            'encoding': 'base64',
          },
        );
        final sha = _string(blob['sha']);
        if (!_isSha(sha)) throw StateError('GitHub did not create a receipt blob.');
        blobs[entry.key] = sha;
      }

      final tree = await _requestJson(
        'POST',
        Uri.parse('$_apiRoot/git/trees'),
        token: authToken,
        body: {
          'base_tree': treeSha,
          'tree': [
            for (final entry in blobs.entries)
              {
                'path': entry.key,
                'mode': '100644',
                'type': 'blob',
                'sha': entry.value,
              },
          ],
        },
      );
      final newTreeSha = _string(tree['sha']);
      if (!_isSha(newTreeSha)) throw StateError('GitHub did not create the receipt tree.');

      final commit = await _requestJson(
        'POST',
        Uri.parse('$_apiRoot/git/commits'),
        token: authToken,
        body: {
          'message':
              'Upload LxBox phone receipt for ${receipt.state['candidate_commit'] ?? receipt.id}',
          'tree': newTreeSha,
          'parents': [headSha],
        },
      );
      final newCommitSha = _string(commit['sha']);
      if (!_isSha(newCommitSha)) {
        throw StateError('GitHub did not create the receipt commit.');
      }

      await _requestJson(
        'PATCH',
        Uri.parse('$_apiRoot/git/refs/heads/$_branch'),
        token: authToken,
        body: {'sha': newCommitSha, 'force': false},
      );

      // Verify the branch ref and all three exact byte streams after the push.
      final updatedRef = await _requestJson(
        'GET',
        Uri.parse('$_apiRoot/git/ref/heads/$_branch'),
        token: authToken,
      );
      final updatedSha = _string(updatedRef['object'] is Map
          ? (updatedRef['object'] as Map)['sha']
          : null);
      if (updatedSha != newCommitSha) {
        throw StateError('The receipt commit is not the current remote branch head.');
      }

      var verified = 0;
      for (final entry in files.entries) {
        final response = await _client
            .get(
              Uri.parse('$_rawRoot/$newCommitSha/${entry.key}'),
              headers: const {'Cache-Control': 'no-cache'},
            )
            .timeout(const Duration(seconds: 45));
        if (response.statusCode != 200 ||
            !_sameBytes(response.bodyBytes, entry.value)) {
          throw StateError('Remote receipt read-back verification failed.');
        }
        verified++;
      }
      return AutoHubReceiptUploadResult(
        remoteCommitSha: newCommitSha,
        verifiedFiles: verified,
      );
    } finally {
      if (_ownsClient) _client.close();
    }
  }

  Future<Map<String, dynamic>> _requestJson(
    String method,
    Uri uri, {
    required String token,
    Map<String, dynamic>? body,
  }) async {
    final headers = <String, String>{
      'Accept': 'application/vnd.github+json',
      'Authorization': 'Bearer $token',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'LxBox-AutoSubHub',
      if (body != null) 'Content-Type': 'application/json',
    };
    final request = http.Request(method, uri)..headers.addAll(headers);
    if (body != null) request.body = jsonEncode(body);
    final streamed = await _client.send(request).timeout(
      const Duration(seconds: 45),
    );
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // Do not include request headers or token-bearing data in exceptions.
      throw StateError('GitHub API request failed with HTTP ${response.statusCode}.');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw const FormatException('GitHub API returned an invalid JSON object.');
    }
    return Map<String, dynamic>.from(decoded);
  }

  String _string(Object? value) => value is String ? value : '';

  bool _isSha(String value) =>
      value.length == 40 && RegExp(r'^[0-9a-f]{40}$').hasMatch(value);

  bool _sameBytes(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }
}
