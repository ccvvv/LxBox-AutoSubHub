/// Combines the five pre-TUN gates with the independent Stage 6 worker results.
///
/// A node that failed an earlier gate remains in the complete result set with
/// Stage 6 explicitly marked as not_run. This prevents skipped nodes from
/// disappearing when a full candidate receipt is assembled later.
List<Map<String, dynamic>> mergeAutoHubStage6Results({
  required List<Map<String, dynamic>> preTunResults,
  required List<Map<String, dynamic>> stage6Results,
}) {
  final stage6ByTag = <String, Map<String, dynamic>>{};
  for (final result in stage6Results) {
    final tag = result['tag']?.toString() ?? '';
    if (tag.isEmpty || stage6ByTag.containsKey(tag)) {
      throw StateError('Stage 6 results contain an empty or duplicate node tag.');
    }
    stage6ByTag[tag] = result;
  }

  final preTunTags = <String>{};
  final merged = <Map<String, dynamic>>[];
  for (final result in preTunResults) {
    final tag = result['tag']?.toString() ?? '';
    if (tag.isEmpty || !preTunTags.add(tag)) {
      throw StateError('Pre-TUN results contain an empty or duplicate node tag.');
    }
    final stage6 = stage6ByTag.remove(tag);
    final stage6Passed = stage6?['passed_tun'] == true;
    final preTunPassed = result['passed_pre_tun'] == true;
    merged.add({
      ...result,
      'stage6_status': stage6 == null ? 'not_run' : (stage6Passed ? 'passed' : 'failed'),
      'stage6_passed': stage6Passed,
      'stage6_bytes': stage6?['bytes'] ?? 0,
      'stage6_elapsed_ms': stage6?['elapsed_ms'] ?? 0,
      'stage6_speed_bps': stage6?['speed_bps'] ?? 0,
      'stage6_error': stage6?['error'] ?? (stage6 == null ? 'pre_tun_gate_not_passed' : ''),
      'passed_all_stages': preTunPassed && stage6Passed,
    });
  }
  if (stage6ByTag.isNotEmpty) {
    throw StateError('Stage 6 returned nodes that were not in the candidate result set.');
  }
  return List<Map<String, dynamic>>.unmodifiable(merged);
}
