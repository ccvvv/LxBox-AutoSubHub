import 'dart:convert';

import 'autohub_candidate_config_builder.dart';
import 'autohub_canonical_candidate_repository.dart';

/// Builds the backend's complete schema-v1 phone receipt from one immutable
/// official candidate snapshot and the completed six-stage local results.
class AutoHubPhoneReceiptBuilder {
  static const int downloadProbeBytes = 5 * 1024 * 1024;
  static const int downloadHardTimeoutMs = 10000;
  static const String downloadUrl =
      'https://speed.cloudflare.com/__down?bytes=$downloadProbeBytes';

  AutoHubPhoneReceiptBundle build({
    required AutoHubCanonicalCandidateSnapshot snapshot,
    required AutoHubCandidateConfig candidateConfig,
    required List<Map<String, dynamic>> stageResults,
  }) {
    if (!candidateConfig.isCanonicalAutoHubRun ||
        candidateConfig.canonicalSnapshot?.candidateCommit !=
            snapshot.candidateCommit ||
        candidateConfig.canonicalSnapshot?.candidateSha256 !=
            snapshot.candidateSha256) {
      throw StateError(
        'Receipt generation requires the exact canonical snapshot used by the test run.',
      );
    }

    final tagByNodeId = <String, String>{};
    for (final entry in candidateConfig.canonicalNodeIdsByEmittedTag.entries) {
      if (entry.key.isEmpty ||
          entry.value.isEmpty ||
          tagByNodeId.containsKey(entry.value)) {
        throw StateError('Canonical emitted-tag identity mapping is ambiguous.');
      }
      tagByNodeId[entry.value] = entry.key;
    }

    final resultByTag = <String, Map<String, dynamic>>{};
    for (final result in stageResults) {
      final tag = result['tag']?.toString() ?? '';
      if (tag.isEmpty || resultByTag.containsKey(tag)) {
        throw StateError('Local stage results contain an empty or duplicate tag.');
      }
      resultByTag[tag] = result;
    }
    final expectedTags = candidateConfig.canonicalNodeIdsByEmittedTag.keys.toSet();
    if (resultByTag.keys.toSet().difference(expectedTags).isNotEmpty ||
        expectedTags.difference(resultByTag.keys.toSet()).isNotEmpty) {
      throw StateError(
        'The completed local result set does not exactly cover emitted official candidates.',
      );
    }

    final manifestNodes = snapshot.manifest['nodes'];
    if (manifestNodes is! List || manifestNodes.isEmpty) {
      throw StateError('The canonical candidate manifest is empty.');
    }

    final results = <Map<String, dynamic>>[];
    var passedCount = 0;
    var failedCount = 0;
    var unsupportedCount = 0;

    for (final raw in manifestNodes) {
      if (raw is! Map) {
        throw StateError('The canonical candidate manifest is malformed.');
      }
      final node = Map<String, dynamic>.from(raw);
      final nodeId = node['node_id']?.toString() ?? '';
      if (nodeId.isEmpty) {
        throw StateError('A canonical candidate is missing its node_id.');
      }

      final tag = tagByNodeId[nodeId];
      if (tag == null) {
        final reason = candidateConfig.canonicalUnmappedNodeIds[nodeId];
        if (reason == null || reason.isEmpty) {
          throw StateError(
            'Canonical node $nodeId has neither a test result nor an explicit unsupported reason.',
          );
        }
        unsupportedCount++;
        failedCount++;
        results.add(_notTestedResult(nodeId, reason));
        continue;
      }

      final result = resultByTag[tag]!;
      final stage6Bytes = _int(result['stage6_bytes']);
      final stage6ElapsedMs = _int(result['stage6_elapsed_ms']);
      final stage6SpeedBps = _int(result['stage6_speed_bps']);
      final stage6Passed = result['stage6_status'] == 'passed' &&
          result['stage6_passed'] == true &&
          stage6Bytes == downloadProbeBytes &&
          stage6ElapsedMs > 0 &&
          stage6ElapsedMs <= downloadHardTimeoutMs &&
          stage6SpeedBps >= 500000;
      final preTunPassed = result['passed_pre_tun'] == true;
      final passed = preTunPassed && stage6Passed;

      if (passed) {
        passedCount++;
      } else {
        failedCount++;
      }

      results.add({
        'node_id': nodeId,
        'status': passed ? 'passed' : 'failed',
        'download_speed_bps': passed ? stage6SpeedBps : 0,
        'speed_category': passed ? 'high' : 'not_eligible',
        'stage_results': {
          'tcp': {
            'status': result['tcp_status'] ?? 'not_run',
            'passed': result['tcp_passed'] == true,
          },
          'singbox_proxy': {
            'status': _gateStatus(result, 'proxy_passed', 'singbox_proxy'),
            'passed': result['proxy_passed'] == true,
          },
          'applications': {
            'status': _gateStatus(result, 'applications_passed', 'applications'),
            'passed': result['applications_passed'] == true,
          },
          'streaming': {
            'status': _gateStatus(result, 'streaming_passed', 'streaming'),
            'passed': result['streaming_passed'] == true,
          },
          'proxy_download': {
            'status': _gateStatus(result, 'download_passed', 'proxy_download'),
            'passed': result['download_passed'] == true,
            'speed_bps': _int(result['speed_bps']),
            'downloaded_bytes': _int(result['bytes']),
            'elapsed_ms': _int(result['elapsed_ms']),
          },
          'stage6_tun_download': {
            'status': stage6Passed ? 'passed' : (result['stage6_status'] ?? 'not_run'),
            'passed': stage6Passed,
            'downloaded_bytes': stage6Bytes,
            'expected_download_bytes': downloadProbeBytes,
            'elapsed_ms': stage6ElapsedMs,
            'speed_bps': stage6SpeedBps,
            'error': result['stage6_error']?.toString() ?? '',
          },
        },
        'download_check': {
          'status': stage6Passed
              ? 'passed'
              : (result['stage6_status'] == 'not_run' ? 'not_run' : 'failed'),
          'endpoint': downloadUrl,
          'downloaded_bytes': stage6Bytes,
          'expected_download_bytes': downloadProbeBytes,
          'elapsed_ms': stage6ElapsedMs,
        },
        'tested_at': result['tested_at']?.toString() ??
            DateTime.now().toUtc().toIso8601String(),
        'detail': passed ? '' : (result['detail']?.toString() ?? 'stage_gate_failed'),
      });
    }

    if (results.length != manifestNodes.length ||
        passedCount + failedCount != manifestNodes.length) {
      throw StateError('Receipt results do not cover the complete candidate manifest.');
    }

    final receipt = <String, dynamic>{
      'schema_version': 1,
      'status': 'completed',
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'candidate_commit': snapshot.candidateCommit,
      'candidate_commits': [snapshot.candidateCommit],
      'candidate_sha256': snapshot.candidateSha256,
      'queue_candidate_count': manifestNodes.length,
      'receipt_candidate_count': results.length,
      'download_speed_gate_enabled': true,
      'download_probe_type': 'lxbox_stage6_full_5mib',
      'download_probe_bytes': downloadProbeBytes,
      'download_hard_timeout_ms': downloadHardTimeoutMs,
      'download_url': downloadUrl,
      'results': results,
      'summary': {
        'passed': passedCount,
        'failed': failedCount,
        'unsupported_or_unmapped': unsupportedCount,
      },
    };

    final encoder = const JsonEncoder.withIndent('  ');
    return AutoHubPhoneReceiptBundle(
      candidateCommit: snapshot.candidateCommit,
      candidateSha256: snapshot.candidateSha256,
      receiptJson: '${encoder.convert(receipt)}\n',
      candidateYaml: utf8.decode(snapshot.candidateYamlBytes),
      manifestJson: utf8.decode(snapshot.manifestBytes),
      candidateCount: manifestNodes.length,
      passedCount: passedCount,
      failedCount: failedCount,
      unsupportedCount: unsupportedCount,
    );
  }

  Map<String, dynamic> _notTestedResult(String nodeId, String reason) => {
        'node_id': nodeId,
        'status': 'test_error',
        'download_speed_bps': 0,
        'speed_category': 'not_eligible',
        'stage_results': {
          'tcp': {'status': 'not_run', 'passed': false},
          'singbox_proxy': {'status': 'not_run', 'passed': false},
          'applications': {'status': 'not_run', 'passed': false},
          'streaming': {'status': 'not_run', 'passed': false},
          'proxy_download': {'status': 'not_run', 'passed': false},
          'stage6_tun_download': {
            'status': 'not_run',
            'passed': false,
            'downloaded_bytes': 0,
            'expected_download_bytes': downloadProbeBytes,
            'elapsed_ms': 0,
            'speed_bps': 0,
            'error': reason,
          },
        },
        'download_check': {
          'status': 'not_run',
          'endpoint': downloadUrl,
          'downloaded_bytes': 0,
          'expected_download_bytes': downloadProbeBytes,
          'elapsed_ms': 0,
        },
        'detail': reason,
      };

  String _gateStatus(
    Map<String, dynamic> result,
    String passedKey,
    String stageName,
  ) {
    if (result[passedKey] == true) return 'passed';
    return result['stage'] == stageName ? 'failed' : 'not_run';
  }

  int _int(Object? value) => value is num ? value.toInt() : 0;
}

class AutoHubPhoneReceiptBundle {
  const AutoHubPhoneReceiptBundle({
    required this.candidateCommit,
    required this.candidateSha256,
    required this.receiptJson,
    required this.candidateYaml,
    required this.manifestJson,
    required this.candidateCount,
    required this.passedCount,
    required this.failedCount,
    required this.unsupportedCount,
  });

  final String candidateCommit;
  final String candidateSha256;
  final String receiptJson;
  final String candidateYaml;
  final String manifestJson;
  final int candidateCount;
  final int passedCount;
  final int failedCount;
  final int unsupportedCount;
}
