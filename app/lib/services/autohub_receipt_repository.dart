import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'autohub_receipt_builder.dart';

/// Stores complete receipt bundles locally before any user-initiated upload.
/// Each bundle is immutable and kept under its own generated directory.
class AutoHubReceiptRepository {
  static const _directoryName = 'autohub_phone_receipts';
  static const _latestPointer = 'latest.json';

  Future<AutoHubSavedReceipt> savePending(
    AutoHubPhoneReceiptBundle bundle,
  ) async {
    final root = await _root();
    final id =
        '${bundle.candidateCommit}-${DateTime.now().microsecondsSinceEpoch}';
    final staging = Directory('${root.path}/.$id.tmp');
    final destination = Directory('${root.path}/$id');
    if (staging.existsSync()) await staging.delete(recursive: true);
    await staging.create(recursive: true);

    try {
      final receipts = Directory('${staging.path}/receipts');
      await receipts.create(recursive: true);
      await File('${receipts.path}/latest.json')
          .writeAsString(bundle.receiptJson, encoding: utf8, flush: true);
      await File('${receipts.path}/candidate.yaml')
          .writeAsString(bundle.candidateYaml, encoding: utf8, flush: true);
      await File('${receipts.path}/manifest.json')
          .writeAsString(bundle.manifestJson, encoding: utf8, flush: true);

      final state = <String, dynamic>{
        'id': id,
        'candidate_commit': bundle.candidateCommit,
        'candidate_sha256': bundle.candidateSha256,
        'candidate_count': bundle.candidateCount,
        'passed_count': bundle.passedCount,
        'failed_count': bundle.failedCount,
        'unsupported_count': bundle.unsupportedCount,
        'upload_status': 'pending_upload',
        'consumer_status': 'waiting_for_backend',
        'generated_at': DateTime.now().toUtc().toIso8601String(),
      };
      await File('${staging.path}/state.json').writeAsString(
        const JsonEncoder.withIndent('  ').convert(state),
        encoding: utf8,
        flush: true,
      );

      if (destination.existsSync()) {
        throw StateError('A local receipt with this identifier already exists.');
      }
      await staging.rename(destination.path);
      await _writeLatestPointer(id);
      return AutoHubSavedReceipt(
        id: id,
        directory: destination,
        state: Map.unmodifiable(state),
        receiptJson: bundle.receiptJson,
        candidateYaml: bundle.candidateYaml,
        manifestJson: bundle.manifestJson,
      );
    } catch (_) {
      if (staging.existsSync()) await staging.delete(recursive: true);
      rethrow;
    }
  }

  Future<AutoHubSavedReceipt?> loadLatest() async {
    final root = await _root();
    final pointer = File('${root.path}/$_latestPointer');
    if (!pointer.existsSync()) return null;
    try {
      final pointerJson = jsonDecode(await pointer.readAsString());
      if (pointerJson is! Map || pointerJson['id'] is! String) return null;
      final id = pointerJson['id'] as String;
      if (id.contains('/') || id.contains('..') || id.isEmpty) return null;
      final directory = Directory('${root.path}/$id');
      final stateFile = File('${directory.path}/state.json');
      final receiptFile = File('${directory.path}/receipts/latest.json');
      final candidateFile = File('${directory.path}/receipts/candidate.yaml');
      final manifestFile = File('${directory.path}/receipts/manifest.json');
      if (!stateFile.existsSync() ||
          !receiptFile.existsSync() ||
          !candidateFile.existsSync() ||
          !manifestFile.existsSync()) {
        return null;
      }
      final decodedState = jsonDecode(await stateFile.readAsString());
      if (decodedState is! Map) return null;
      return AutoHubSavedReceipt(
        id: id,
        directory: directory,
        state: Map.unmodifiable(Map<String, dynamic>.from(decodedState)),
        receiptJson: await receiptFile.readAsString(),
        candidateYaml: await candidateFile.readAsString(),
        manifestJson: await manifestFile.readAsString(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> markUploadFailed(String id, String error) async {
    await _updateState(id, {
      'upload_status': 'pending_upload',
      'last_upload_error': error,
      'last_upload_attempt_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<void> markUploaded(
    String id, {
    required String remoteCommitSha,
  }) async {
    await _updateState(id, {
      'upload_status': 'uploaded',
      'remote_commit_sha': remoteCommitSha,
      'uploaded_at': DateTime.now().toUtc().toIso8601String(),
      // Upload acknowledgement is not backend consumption.
      'consumer_status': 'waiting_for_backend',
    });
  }

  Future<void> markConsumed(String id, {required String processedAt}) async {
    await _updateState(id, {
      'consumer_status': 'consumed',
      'consumed_at': processedAt,
    });
  }

  Future<void> _updateState(
    String id,
    Map<String, dynamic> updates,
  ) async {
    final root = await _root();
    if (id.contains('/') || id.contains('..') || id.isEmpty) {
      throw ArgumentError.value(id, 'id', 'Invalid local receipt identifier.');
    }
    final file = File('${root.path}/$id/state.json');
    if (!file.existsSync()) throw StateError('Local receipt was not found.');
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) throw const FormatException('Invalid local receipt state.');
    final state = <String, dynamic>{...decoded, ...updates};
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      const JsonEncoder.withIndent('  ').convert(state),
      encoding: utf8,
      flush: true,
    );
    await temporary.rename(file.path);
  }

  Future<void> _writeLatestPointer(String id) async {
    final root = await _root();
    final file = File('${root.path}/$_latestPointer');
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({'id': id}),
      encoding: utf8,
      flush: true,
    );
    if (file.existsSync()) await file.delete();
    await temporary.rename(file.path);
  }

  Future<Directory> _root() async {
    final support = await getApplicationSupportDirectory();
    final root = Directory('${support.path}/$_directoryName');
    if (!root.existsSync()) await root.create(recursive: true);
    return root;
  }
}

class AutoHubSavedReceipt {
  const AutoHubSavedReceipt({
    required this.id,
    required this.directory,
    required this.state,
    required this.receiptJson,
    required this.candidateYaml,
    required this.manifestJson,
  });

  final String id;
  final Directory directory;
  final Map<String, dynamic> state;
  final String receiptJson;
  final String candidateYaml;
  final String manifestJson;

  String get uploadStatus =>
      state['upload_status']?.toString() ?? 'pending_upload';
  String get consumerStatus =>
      state['consumer_status']?.toString() ?? 'waiting_for_backend';
}
