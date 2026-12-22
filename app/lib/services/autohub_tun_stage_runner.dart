import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../controllers/home_controller.dart';
import '../vpn/cc_channel.dart';
import 'autohub_candidate_runtime.dart';
import 'autohub_probe_handoff.dart';

/// Stage 6 runs up to ten independent workers through one Android VPNService
/// and one sing-box TUN inbound. Each worker selects only its own selector and
/// binds every TCP socket to its private source-port range; sing-box routes
/// that range to the matching selector. No global VPN node switching occurs.
class AutoHubTunStageRunner {
  static bool _stage6Running = false;
  static const int _workerLimit = 10;
  static const int _downloadBytes = 5 * 1024 * 1024;
  static const int _minimumSpeedBps = 512 * 1024;
  static const Duration _downloadDeadline = Duration(seconds: 10);
  static const Duration _connectDeadline = Duration(seconds: 5);
  static const Duration _egressDeadline = Duration(seconds: 5);
  static const int _egressConcurrency = 20;
  static const String _downloadUrl =
      'https://speed.cloudflare.com/__down?bytes=$_downloadBytes';
  static const String _egressUrl = 'https://api64.ipify.org?format=json';

  Future<List<Map<String, dynamic>>> run({
    required HomeController home,
    required int probeRunId,
    required int handoffRunId,
    required List<String> candidateTags,
    void Function(String tag, int index, int total)? onProgress,
    void Function(int completed, int passed, int failed, int total)? onStageProgress,
    void Function(Map<String, dynamic> result)? onNodeCompleted,
    void Function(int worker, String tag, int bytes, int elapsedMs, int speedBps)?
        onNodeProgress,
  }) async {
    if (_stage6Running) {
      throw StateError('A single-TUN Stage 6 batch is already active.');
    }
    _stage6Running = true;
    final runtime = AutoHubCandidateRuntime.instance;
    try {
      final handoff = AutoHubProbeHandoff.instance;
      if (handoff.runId != handoffRunId || !handoff.preTunCompleted) {
        throw StateError('Stage 1–5 handoff changed before real VPN/TUN Stage 6.');
      }
      if (runtime.activeProbeRunId != probeRunId) {
        throw StateError('The isolated sing-box probe core is not active for Stage 6.');
      }
      final eligible = handoff.passedNodeTags.toSet();
      final candidates = candidateTags.where(eligible.contains).toList(growable: false);
      if (candidates.isEmpty) {
        throw StateError('No nodes passed all five upstream stages.');
      }

      // A proxy-only VPN mode has no Android TUN inbound. Keep stages 1–5
      // usable, but report Stage 6 as failed rather than silently testing
      // outside the VPN or aborting the remaining 1000-node batches.
      if (runtime.stage6WorkerSelectorTags.isEmpty ||
          runtime.stage6WorkerSourcePortRanges.isEmpty) {
        final unavailable = <Map<String, dynamic>>[];
        onStageProgress?.call(0, 0, 0, candidates.length);
        for (var index = 0; index < candidates.length; index++) {
          final tag = candidates[index];
          onProgress?.call(tag, index + 1, candidates.length);
          final result = _failure(
            tag,
            'Stage 6 requires VPN mode with an Android TUN inbound; the current config has none.',
          );
          unavailable.add(result);
          onNodeCompleted?.call(result);
          onStageProgress?.call(index + 1, 0, index + 1, candidates.length);
        }
        return unavailable;
      }

      // Resolve the two fixed test hosts before replacing the active VPN
      // config. The socket factory then connects to these IPs while
      // HttpClient retains the URI hostname for HTTP Host and TLS SNI.
      final resolvedAddresses = await _resolveTargetAddresses();

      // Attribute each candidate while the isolated probe core is still live.
      final expectedEgress = <String, _ExpectedEgress>{};
      final attributionErrors = <String, String>{};
      for (var offset = 0; offset < candidates.length; offset += _egressConcurrency) {
        final end = (offset + _egressConcurrency).clamp(0, candidates.length).toInt();
        await Future.wait([
          for (final tag in candidates.sublist(offset, end))
            () async {
              try {
                expectedEgress[tag] = await _readOutboundEgressIp(tag, probeRunId);
              } catch (error) {
                attributionErrors[tag] =
                    'Could not establish expected outbound IP: $error';
              }
            }(),
        ]);
      }

      final results = List<Map<String, dynamic>?>.filled(candidates.length, null);
      var completed = 0;
      var passed = 0;
      var failed = 0;
      onStageProgress?.call(0, 0, 0, candidates.length);
      void record(int index, Map<String, dynamic> result) {
        results[index] = result;
        completed++;
        if (result['passed_tun'] == true) {
          passed++;
        } else {
          failed++;
        }
        onNodeCompleted?.call(result);
        onStageProgress?.call(completed, passed, failed, candidates.length);
      }

      // Do not interrupt the user's VPN when no candidate has a trustworthy
      // reference egress IP.
      if (expectedEgress.isEmpty) {
        for (var i = 0; i < candidates.length; i++) {
          final tag = candidates[i];
          onProgress?.call(tag, i + 1, candidates.length);
          record(i, _failure(
            tag,
            attributionErrors[tag] ?? 'Expected outbound IP is unavailable.',
          ));
        }
        return [for (final result in results) ?result];
      }

      await runtime.stopProbe();
      try {
        final selectable = (await runtime.activateForTun(home: home)).toSet();
        final selectors = runtime.stage6WorkerSelectorTags;
        final ranges = runtime.stage6WorkerSourcePortRanges;
        final workerCount = math.min(
          candidates.length,
          math.min(_workerLimit, math.min(selectors.length, ranges.length)),
        );
        if (workerCount <= 0 || selectable.isEmpty) {
          throw StateError('No independent TUN worker routes were activated.');
        }

        final portFactories = <_WorkerSocketFactory>[
          for (var worker = 0; worker < workerCount; worker++)
            _WorkerSocketFactory(
              sourcePortRange: ranges[worker],
              resolvedAddresses: resolvedAddresses,
            ),
        ];
        var nextIndex = 0;

        Future<void> workerLoop(int worker) async {
          final selectorTag = selectors[worker];
          final socketFactory = portFactories[worker];
          while (true) {
            // This increment is synchronous on the Dart isolate, so every
            // candidate is claimed by exactly one worker.
            final index = nextIndex++;
            if (index >= candidates.length) return;
            final tag = candidates[index];
            onProgress?.call(tag, index + 1, candidates.length);

            final attributionError = attributionErrors[tag];
            if (attributionError != null) {
              record(index, _failure(tag, attributionError));
              continue;
            }

            HttpClient? client;
            try {
              final selected = await runtime.selectStage6TunWorkerNode(
                selectorTag: selectorTag,
                nodeTag: tag,
              );
              if (!selected) {
                record(index, _failure(
                  tag,
                  'Worker $worker selector did not confirm candidate selection.',
                ));
                continue;
              }

              // A new client is used for every candidate, but its worker-owned
              // allocator advances through a range to avoid TIME_WAIT reuse.
              // DIRECT plus connectionFactory prevents proxy fallback.
              client = HttpClient()
                ..connectionTimeout = _connectDeadline
                ..idleTimeout = _downloadDeadline
                ..connectionFactory = socketFactory.connect
                ..findProxy = (_) => 'DIRECT';

              final expected = expectedEgress[tag]!;
              socketFactory.addressType = expected.addressType;
              final egressBefore = await _readEgressIp(client);
              if (egressBefore != expected.ip) {
                record(index, _failure(
                  tag,
                  'Worker $worker traffic did not emerge through its selected candidate (egress IP mismatch).',
                ));
                continue;
              }

              final download = await _download(
                client,
                worker,
                tag,
                onNodeProgress,
              );
              if (download['passed_tun'] != true) {
                record(index, download);
                continue;
              }

              final egressAfter = await _readEgressIp(client);
              if (egressAfter != expected.ip || egressBefore != egressAfter) {
                record(index, _failure(
                  tag,
                  'Worker $worker TUN egress changed during download; result discarded.',
                  elapsedMs: download['elapsed_ms'] as int? ?? 0,
                  bytes: download['bytes'] as int? ?? 0,
                  speedBps: download['speed_bps'] as int? ?? 0,
                ));
                continue;
              }
              record(index, download);
            } catch (error) {
              record(index, _failure(tag, 'Worker $worker TUN test failed: $error'));
            } finally {
              client?.close(force: true);
            }
          }
        }

        // All worker loops are live together. Each owns a selector and a
        // non-overlapping source-port range inside the same TUN.
        await Future.wait([
          for (var worker = 0; worker < workerCount; worker++)
            workerLoop(worker),
        ]);
      } finally {
        // Restore the saved config before bringing the no-TUN probe core back.
        await runtime.restore();
        await runtime.restartProbe();
      }
      return [for (final result in results) ?result];
    } finally {
      _stage6Running = false;
    }
  }

  Future<Map<String, List<InternetAddress>>> _resolveTargetAddresses() async {
    final hosts = {
      Uri.parse(_egressUrl).host,
      Uri.parse(_downloadUrl).host,
    };
    final resolved = <String, List<InternetAddress>>{};
    for (final host in hosts) {
      final addresses = await InternetAddress.lookup(host)
          .timeout(_egressDeadline);
      final unique = <String, InternetAddress>{
        for (final address in addresses) address.address: address,
      }.values.toList(growable: false);
      if (unique.isEmpty) {
        throw SocketException('No IP addresses resolved for $host.');
      }
      resolved[host.toLowerCase()] = unique;
    }
    return Map.unmodifiable(resolved);
  }

  Future<_ExpectedEgress> _readOutboundEgressIp(String tag, int runId) async {
    final result = await CcChannel.instance.probeGetUrl(
      tag,
      runId: runId,
      link: _egressUrl,
      timeoutMs: _egressDeadline.inMilliseconds,
      maxBytes: 1024,
      userAgent: 'LXBox-AutoSubHub-TUN-Attribution/2',
    );
    if (!result.ok || result.status != HttpStatus.ok || result.truncated) {
      throw StateError(
        'Probe egress lookup failed: HTTP ${result.status} ${result.error}',
      );
    }
    return _ExpectedEgress(
      ip: _parseEgressIp(result.content),
      addressType: _parseRemoteAddress(result.remoteAddr)?.type,
    );
  }

  InternetAddress? _parseRemoteAddress(String raw) {
    var host = raw.trim();
    if (host.startsWith('[')) {
      final close = host.indexOf(']');
      if (close > 0) host = host.substring(1, close);
    } else {
      final lastColon = host.lastIndexOf(':');
      if (lastColon > 0 && host.indexOf(':') == lastColon &&
          int.tryParse(host.substring(lastColon + 1)) != null) {
        host = host.substring(0, lastColon);
      }
    }
    return InternetAddress.tryParse(host);
  }

  String _parseEgressIp(String body) {
    final decoded = jsonDecode(body);
    final rawIp = decoded is Map ? decoded['ip']?.toString() : null;
    final ip = rawIp == null ? null : InternetAddress.tryParse(rawIp.trim());
    if (ip == null ||
        ip.isLoopback ||
        ip.address == '0.0.0.0' ||
        ip.address == '::') {
      throw StateError('Egress lookup returned an invalid IP.');
    }
    return ip.address;
  }

  Future<String> _readEgressIp(HttpClient client) async {
    final request = await client
        .getUrl(Uri.parse(_egressUrl))
        .timeout(_egressDeadline);
    request
      ..followRedirects = false
      ..persistentConnection = false;
    request.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Single-TUN/2');
    final response = await request.close().timeout(_egressDeadline);
    if (response.statusCode != HttpStatus.ok) {
      throw StateError(
        'TUN egress check returned HTTP ${response.statusCode}.',
      );
    }
    final body = await utf8.decoder.bind(response).join().timeout(_egressDeadline);
    return _parseEgressIp(body);
  }

  Future<Map<String, dynamic>> _download(
    HttpClient client,
    int worker,
    String tag,
    void Function(int worker, String tag, int bytes, int elapsedMs, int speedBps)?
        onProgress,
  ) async {
    var bytes = 0;
    var firstByteSeen = false;
    var timedOut = false;
    final stopwatch = Stopwatch();
    final operation = () async {
      final request = await client.getUrl(Uri.parse(_downloadUrl));
      request
        ..followRedirects = false
        ..persistentConnection = false;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Single-TUN/2');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        return _failure(tag, 'HTTP ${response.statusCode}');
      }
      await for (final chunk in response) {
        if (chunk.isEmpty || timedOut) continue;
        if (!firstByteSeen) {
          firstByteSeen = true;
          stopwatch.start();
        }
        bytes += math.min(_downloadBytes - bytes, chunk.length).toInt();
        final elapsed = stopwatch.elapsedMilliseconds;
        final speed = elapsed <= 0 ? 0 : (bytes * 1000) ~/ elapsed;
        onProgress?.call(worker, tag, bytes, elapsed, speed);
        if (bytes >= _downloadBytes) break;
      }
      if (firstByteSeen) stopwatch.stop();
      final elapsed = firstByteSeen
          ? stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt()
          : 0;
      final speed = elapsed <= 0 ? 0 : (bytes * 1000) ~/ elapsed;
      if (bytes != _downloadBytes) {
        return _failure(
          tag,
          'Incomplete download: $bytes / $_downloadBytes bytes.',
          elapsedMs: elapsed,
          bytes: bytes,
          speedBps: speed,
        );
      }
      if (speed < _minimumSpeedBps) {
        return _failure(
          tag,
          'Download speed below 512 KiB/s: $speed B/s.',
          elapsedMs: elapsed,
          bytes: bytes,
          speedBps: speed,
        );
      }
      return {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsed,
        'speed_bps': speed,
        'passed_tun': true,
        'error': '',
      };
    }();

    try {
      // This deadline covers DNS-free socket connect, TLS, headers and the
      // complete payload; the speed calculation itself starts at first byte.
      return await operation.timeout(_downloadDeadline);
    } on TimeoutException {
      timedOut = true;
      if (firstByteSeen) stopwatch.stop();
      final elapsed = firstByteSeen ? stopwatch.elapsedMilliseconds : 0;
      final speed = elapsed <= 0 ? 0 : (bytes * 1000) ~/ elapsed;
      return _failure(
        tag,
        '10-second hard timeout before the complete 5 MiB payload.',
        elapsedMs: elapsed,
        bytes: bytes,
        speedBps: speed,
      );
    }
  }

  Map<String, dynamic> _failure(
    String tag,
    String error, {
    int elapsedMs = 0,
    int bytes = 0,
    int speedBps = 0,
  }) =>
      {
        'tag': tag,
        'bytes': bytes,
        'elapsed_ms': elapsedMs,
        'speed_bps': speedBps,
        'passed_tun': false,
        'error': error,
      };
}

class _ExpectedEgress {
  const _ExpectedEgress({required this.ip, required this.addressType});

  final String ip;
  final InternetAddressType? addressType;
}

/// One worker's socket allocator. It cycles only within that worker's
/// source-port block and uses the same destination address family as the
/// probe reference, avoiding false egress mismatches on dual-stack nodes.
class _WorkerSocketFactory {
  _WorkerSocketFactory({
    required String sourcePortRange,
    required this.resolvedAddresses,
  }) {
    final parts = sourcePortRange.split(':');
    if (parts.length != 2) {
      throw FormatException('Invalid worker source-port range: $sourcePortRange');
    }
    _firstPort = int.parse(parts[0]);
    _lastPort = int.parse(parts[1]);
    if (_firstPort < 1024 || _lastPort < _firstPort || _lastPort > 65535) {
      throw FormatException('Unsafe worker source-port range: $sourcePortRange');
    }
  }

  final Map<String, List<InternetAddress>> resolvedAddresses;
  InternetAddressType? addressType;
  late final int _firstPort;
  late final int _lastPort;
  int _cursor = 0;

  Future<ConnectionTask<Socket>> connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (proxyHost != null || proxyPort != null) {
      throw StateError('Stage 6 sockets must not use an HTTP proxy.');
    }
    final allAddresses = resolvedAddresses[uri.host.toLowerCase()];
    if (allAddresses == null || allAddresses.isEmpty) {
      throw SocketException('No pre-resolved address for ${uri.host}.');
    }
    final addresses = addressType == null
        ? allAddresses
        : allAddresses.where((address) => address.type == addressType).toList();
    if (addresses.isEmpty) {
      throw SocketException(
        'No pre-resolved ${addressType == InternetAddressType.IPv6 ? 'IPv6' : 'IPv4'} address for ${uri.host}.',
      );
    }
    final portCount = _lastPort - _firstPort + 1;
    Object? lastError;
    final attempts = math.min(portCount, math.max(32, addresses.length * 8));
    final deadline = DateTime.now().add(AutoHubTunStageRunner._connectDeadline);
    for (var attempt = 0; attempt < attempts; attempt++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      final attemptDeadline = DateTime.now().add(const Duration(seconds: 2));
      final slot = _cursor++ % portCount;
      final sourcePort = _firstPort + slot;
      final address = addresses[slot % addresses.length];
      ConnectionTask<Socket>? task;
      try {
        final startRemaining = attemptDeadline.difference(DateTime.now());
        task = await Socket.startConnect(
          address,
          uri.port,
          sourcePort: sourcePort,
        ).timeout(startRemaining < remaining ? startRemaining : remaining);
        final socketRemaining = attemptDeadline.difference(DateTime.now());
        final totalRemaining = deadline.difference(DateTime.now());
        final socketTimeout =
            socketRemaining < totalRemaining ? socketRemaining : totalRemaining;
        final socket = await task.socket.timeout(socketTimeout);
        return ConnectionTask.fromSocket<Socket>(
          Future<Socket>.value(socket),
          socket.destroy,
        );
      } catch (error) {
        task?.cancel();
        lastError = error;
      }
    }
    throw SocketException(
      'Worker source-port range exhausted for ${uri.host}: $lastError',
    );
  }
}
