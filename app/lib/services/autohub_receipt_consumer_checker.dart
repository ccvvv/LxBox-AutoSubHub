import 'dart:convert';

import 'package:http/http.dart' as http;

import 'autohub_receipt_repository.dart';

class AutoHubReceiptConsumptionResult {
  const AutoHubReceiptConsumptionResult({
    required this.consumed,
    this.processedAt,
    this.workflowRunId,
  });

  final bool consumed;
  final String? processedAt;
  final String? workflowRunId;
}

/// Checks the public processed marker independently of the upload read-back.
class AutoHubReceiptConsumerChecker {
  AutoHubReceiptConsumerChecker({http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  static final Uri _latest = Uri.parse(
    'https://raw.githubusercontent.com/ccvvv/AutoSubHub/published-subscriptions/receipts/processed/latest.json',
  );

  final http.Client _client;
  final bool _ownsClient;

  Future<AutoHubReceiptConsumptionResult> check(
    AutoHubSavedReceipt receipt,
  ) async {
    try {
      final response = await _client
          .get(_latest, headers: const {'Cache-Control': 'no-cache'})
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        return const AutoHubReceiptConsumptionResult(consumed: false);
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) {
        return const AutoHubReceiptConsumptionResult(consumed: false);
      }
      final marker = Map<String, dynamic>.from(decoded);
      final remoteReceiptCommit =
          receipt.state['remote_commit_sha']?.toString() ?? '';
      final candidateCommit =
          receipt.state['candidate_commit']?.toString() ?? '';
      final candidateCommits = marker['candidate_commits'];
      final containsCandidate = candidateCommits is List &&
          candidateCommits.contains(candidateCommit);
      final consumed = marker['status'] == 'processed' &&
          remoteReceiptCommit.isNotEmpty &&
          marker['receipt_commit'] == remoteReceiptCommit &&
          marker['candidate_commit'] == candidateCommit &&
          containsCandidate;
      return AutoHubReceiptConsumptionResult(
        consumed: consumed,
        processedAt: consumed ? marker['processed_at']?.toString() : null,
        workflowRunId:
            consumed ? marker['processed_workflow_run_id']?.toString() : null,
      );
    } finally {
      if (_ownsClient) _client.close();
    }
  }
}
