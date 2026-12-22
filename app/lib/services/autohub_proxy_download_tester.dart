import '../vpn/cc_channel.dart';
import '../vpn/cc_channel.dart' show CcChannel;
import 'diagnostics/connection_test.dart';

/// Stage 5: measure a bounded HTTP download through one explicit sing-box
/// outbound tag. This uses LXBox's existing libbox CommandClient path; it does
/// not change the active selector and does not use Android VPN/TUN routing.
///
/// IMPORTANT: validate the core's effective maxBytes/bodyBytes behavior on a
/// real device before treating this as production-equivalent to NewApp's
/// streaming HttpURLConnection tester. ConnectionTest buffers its bounded
/// response body in memory, unlike NewApp's streaming implementation.
class AutoHubProxyDownloadTester {
  AutoHubProxyDownloadTester({
    CcChannel? channel,
  }) : _channel = channel ?? CcChannel.instance;

  final CcChannel _channel;

  static const int minSpeedBps = 200000;
  static const int maxBytes = 10 * 1024 * 1024;
  static const Duration timeout = Duration(seconds: 10);

  static const String primaryUrl =
      'https://speed.cloudflare.com/__down?bytes=10485760';
  static const String fallbackUrl =
      'https://cachefly.cachefly.net/100mb.test';

  Future<AutoHubProxyDownloadResult> test(String outboundTag) async {
    if (outboundTag.trim().isEmpty) {
      return const AutoHubProxyDownloadResult.failed(
        reason: 'empty_outbound_tag',
      );
    }

    final primary = await _measure(outboundTag, primaryUrl, 'cloudflare');
    // Match NewApp policy: fallback only if the primary transfer failed.
    // A completed transfer below the speed gate is a valid slow measurement.
    if (primary.transferCompleted) {
      return primary.withGate(minSpeedBps);
    }

    final fallback = await _measure(outboundTag, fallbackUrl, 'cachefly');
    return fallback.withGate(minSpeedBps, previousAttempt: primary);
  }

  Future<AutoHubProxyDownloadResult> _measure(
    String outboundTag,
    String url,
    String source,
  ) async {
    final trace = await _channel.connectionTestOnce(
      link: url,
      tag: outboundTag,
      depth: ConnectionTestDepth.http,
      userAgent: 'LXBox-AutoSubHub/1.0',
      maxBytes: maxBytes,
      timeout: timeout,
    );
    final result = trace.result;
    if (trace.transportError.isNotEmpty || result == null) {
      return AutoHubProxyDownloadResult.failed(
        source: source,
        reason: trace.transportError.isEmpty
            ? 'missing_connection_test_result'
            : trace.transportError,
      );
    }
    if (result.error.isNotEmpty || result.httpStatus != 200 ||
        result.bodyBytes <= 0 || result.elapsedMs <= 0) {
      return AutoHubProxyDownloadResult.failed(
        source: source,
        reason: result.error.isNotEmpty
            ? result.error
            : 'http_${result.httpStatus}_or_empty_body',
        httpStatus: result.httpStatus,
        bytes: result.bodyBytes,
        elapsedMs: result.elapsedMs,
        truncated: result.truncated,
      );
    }
    final speed = (result.bodyBytes * 1000) ~/ result.elapsedMs;
    return AutoHubProxyDownloadResult(
      source: source,
      status: 'measured',
      bytes: result.bodyBytes,
      elapsedMs: result.elapsedMs,
      speedBps: speed,
      httpStatus: result.httpStatus,
      truncated: result.truncated,
      reason: '',
    );
  }
}

/// Immutable Stage 5 result. A failed request and a completed-but-slow
/// measurement are deliberately distinct so fallback behavior stays correct.
class AutoHubProxyDownloadResult {
  const AutoHubProxyDownloadResult({
    required this.source,
    required this.status,
    required this.bytes,
    required this.elapsedMs,
    required this.speedBps,
    required this.httpStatus,
    required this.truncated,
    required this.reason,
    this.passed = false,
    this.attempts = const [],
  });

  const AutoHubProxyDownloadResult.failed({
    this.source = '',
    required this.reason,
    this.httpStatus = 0,
    this.bytes = 0,
    this.elapsedMs = 0,
    this.truncated = false,
  })  : status = 'failed',
        speedBps = 0,
        passed = false,
        attempts = const [];

  final String source;
  final String status;
  final int bytes;
  final int elapsedMs;
  final int speedBps;
  final int httpStatus;
  final bool truncated;
  final String reason;
  final bool passed;
  final List<AutoHubProxyDownloadResult> attempts;

  bool get transferCompleted =>
      status == 'measured' && bytes > 0 && elapsedMs > 0;

  AutoHubProxyDownloadResult withGate(
    int threshold, {
    AutoHubProxyDownloadResult? previousAttempt,
  }) {
    final passed = transferCompleted && speedBps >= threshold;
    return AutoHubProxyDownloadResult(
      source: source,
      status: status,
      bytes: bytes,
      elapsedMs: elapsedMs,
      speedBps: speedBps,
      httpStatus: httpStatus,
      truncated: truncated,
      reason: passed
          ? ''
          : transferCompleted
              ? 'speed_below_minimum'
              : reason,
      passed: passed,
      attempts: [
        if (previousAttempt != null) previousAttempt,
        this,
      ],
    );
  }
}
