import 'package:flutter_test/flutter_test.dart';
import 'package:lxbox/services/autohub_stage_result_merge.dart';

void main() {
  group('mergeAutoHubStage6Results', () {
    test('keeps pre-TUN failures with Stage 6 not_run', () {
      final merged = mergeAutoHubStage6Results(
        preTunResults: [
          {'tag': 'a', 'passed_pre_tun': true},
          {'tag': 'b', 'passed_pre_tun': false, 'stage': 'tcp'},
        ],
        stage6Results: [
          {'tag': 'a', 'passed_tun': true, 'bytes': 5242880, 'elapsed_ms': 900},
        ],
      );
      expect(merged, hasLength(2));
      expect(merged[0]['stage6_status'], 'passed');
      expect(merged[0]['passed_all_stages'], isTrue);
      expect(merged[0]['stage6_bytes'], 5242880);
      expect(merged[1]['stage6_status'], 'not_run');
      expect(merged[1]['stage6_error'], 'pre_tun_gate_not_passed');
      expect(merged[1]['passed_all_stages'], isFalse);
    });

    test('marks Stage 6 failure without changing pre-TUN pass', () {
      final merged = mergeAutoHubStage6Results(
        preTunResults: [{'tag': 'a', 'passed_pre_tun': true}],
        stage6Results: [{'tag': 'a', 'passed_tun': false, 'error': 'timeout'}],
      );
      expect(merged.single['passed_pre_tun'], isTrue);
      expect(merged.single['stage6_status'], 'failed');
      expect(merged.single['stage6_error'], 'timeout');
      expect(merged.single['passed_all_stages'], isFalse);
    });

    test('rejects unknown or duplicate Stage 6 tags', () {
      expect(
        () => mergeAutoHubStage6Results(
          preTunResults: [{'tag': 'a', 'passed_pre_tun': true}],
          stage6Results: [{'tag': 'unknown', 'passed_tun': true}],
        ),
        throwsStateError,
      );
      expect(
        () => mergeAutoHubStage6Results(
          preTunResults: [{'tag': 'a', 'passed_pre_tun': true}],
          stage6Results: [
            {'tag': 'a', 'passed_tun': true},
            {'tag': 'a', 'passed_tun': true},
          ],
        ),
        throwsStateError,
      );
    });
  });
}
