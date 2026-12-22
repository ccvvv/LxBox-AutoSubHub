import '../../widgets/safe_bottom.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../vpn/platform_channels.dart';

import '../../controllers/home_controller.dart';
import '../../services/autohub_probe_handoff.dart';
import '../../services/autohub_candidate_runtime.dart';
import '../../services/autohub_tun_egress_verifier.dart';
import '../../services/l10n/locale_controller.dart';

/// Final AutoSubHub stage: test only the candidates handed off by stages 1–5
/// through the already-running Android VPN/TUN. No explicit proxy is used.
class AutoHubTunProbeTab extends StatefulWidget {
  const AutoHubTunProbeTab({super.key, required this.homeController});

  final HomeController homeController;

  @override
  State<AutoHubTunProbeTab> createState() => _AutoHubTunProbeTabState();
}

class _TunProbeResult {
  const _TunProbeResult({
    required this.tag,
    required this.bytes,
    required this.elapsedMs,
    required this.speedBps,
    this.error,
  });

  final String tag;
  final int bytes;
  final int elapsedMs;
  final int speedBps;
  final String? error;

  bool get passed => error == null && bytes > 0;
}

class _AutoHubTunProbeTabState extends State<AutoHubTunProbeTab> {
  static const int _maxBytes = 1024 * 1024;
  static const Duration _timeout = Duration(seconds: 15);
  static const String _storageKey = 'autohub_local_tun_results_v1';
  final AutoHubProbeHandoff _handoff = AutoHubProbeHandoff.instance;
  final AutoHubTunEgressVerifier _egressVerifier = AutoHubTunEgressVerifier();

  bool _running = false;
  int _currentIndex = 0;
  int _total = 0;
  String _status = getLocalText.s("Waiting for stages 1–5.");
  final List<_TunProbeResult> _results = [];

  HomeController get _home => widget.homeController;

  @override
  void initState() {
    super.initState();
    _handoff.addListener(_onCandidatesChanged);
    _loadSavedResults();
  }

  Future<void> _loadSavedResults() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw == null || !mounted) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      setState(() {
        _results
          ..clear()
          ..addAll([
            for (final item in decoded)
              if (item is Map)
                _TunProbeResult(
                  tag: item['tag']?.toString() ?? '',
                  bytes: (item['bytes'] as num?)?.toInt() ?? 0,
                  elapsedMs: (item['elapsed_ms'] as num?)?.toInt() ?? 0,
                  speedBps: (item['speed_bps'] as num?)?.toInt() ?? 0,
                  error: item['error']?.toString(),
                ),
          ]);
      });
    } catch (_) {
      // Ignore a corrupt local snapshot; the next completed run replaces it.
    }
  }

  @override
  void dispose() {
    _handoff.removeListener(_onCandidatesChanged);
    super.dispose();
  }

  Future<void> _persistResults() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode([
      for (final result in _results)
        {
          'tag': result.tag,
          'bytes': result.bytes,
          'elapsed_ms': result.elapsedMs,
          'speed_bps': result.speedBps,
          'error': result.error,
          'tested_at': DateTime.now().toIso8601String(),
        },
    ]));
  }

  void _onCandidatesChanged() {
    if (!mounted || _running) return;
    setState(() {
      _results.clear();
      _status = _handoff.passedNodeTags.isEmpty
          ? getLocalText.s("No nodes passed all pre-TUN stages.")
          : getLocalText.s("%d nodes received from stages 1–5.", _handoff.passedNodeTags.length);
    });
  }

  Future<bool> _isAndroidVpnRouteActive() async {
    try {
      final status = await const MethodChannel(PlatformChannels.pathMtu)
          .invokeMapMethod<String, Object?>('vpnRoute');
      return status?['vpn_transport'] == true &&
          status?['vpn_service_live'] == true &&
          status?['active_network_present'] == true;
    } on PlatformException {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _verifySelectedEgress(String tag) =>
      _egressVerifier.verifySelectedEgress(tag);

  Future<_TunProbeResult> _measure(String tag) async {
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..idleTimeout = const Duration(seconds: 5);
    final stopwatch = Stopwatch();
    var bytes = 0;
    try {
      final uri = Uri.parse(
        'https://speed.cloudflare.com/__down?bytes=$_maxBytes',
      );
      // Include connection/TLS setup in the measured interval: Stage 6 is
      // intended to reflect the user's real VPN download experience.
      stopwatch.start();
      final request = await client.getUrl(uri).timeout(_timeout);
      request.followRedirects = true;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-TUN-Probe/1');
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        return _TunProbeResult(
          tag: tag,
          bytes: 0,
          elapsedMs: 0,
          speedBps: 0,
          error: 'HTTP ${response.statusCode}',
        );
      }
      await for (final chunk in response.timeout(_timeout)) {
        bytes += chunk.length;
        if (bytes >= _maxBytes) break;
      }
      stopwatch.stop();
      final elapsed = stopwatch.elapsedMilliseconds.clamp(1, 1 << 31).toInt();
      final speed = (bytes * 1000) ~/ elapsed;
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: elapsed,
        speedBps: speed,
        error: bytes == 0 ? 'Empty response' : null,
      );
    } on TimeoutException {
      stopwatch.stop();
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: stopwatch.elapsedMilliseconds,
        speedBps: 0,
        error: 'Timeout',
      );
    } catch (error) {
      stopwatch.stop();
      return _TunProbeResult(
        tag: tag,
        bytes: bytes,
        elapsedMs: stopwatch.elapsedMilliseconds,
        speedBps: 0,
        error: error.runtimeType.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _run() async {
    if (_running) return;

    // Snapshot the handoff once. This prevents a changing upstream list from
    // adding nodes halfway through the final stage.
    final handoffRunId = _handoff.runId;
    final group = _handoff.group;
    final candidates = _handoff.passedNodeTags;
    final state = _home.state;

    if (!_handoff.preTunCompleted || candidates.isEmpty || group == null) {
      setState(() => _status = getLocalText.s("Waiting: stages 1–5 have not completed or no node passed all five gates."));
      return;
    }
    if (!state.tunnelUp) {
      setState(() => _status = getLocalText.s("Start the LXBox VPN first."));
      return;
    }
    if (state.selectedGroup != group) {
      setState(() => _status = getLocalText.s("Selected group changed; restart the pipeline."));
      return;
    }

    // Do not silently substitute nodes from the live group. Every handoff tag
    // must still exist in the exact group that produced the upstream results.
    final liveTags = state.nodes.toSet();
    final invalid = candidates.where((tag) => !liveTags.contains(tag)).toList();
    if (invalid.isNotEmpty) {
      setState(() => _status =
          getLocalText.s("Candidate list is stale (%d nodes missing). Restart the pipeline.", invalid.length));
      return;
    }

    final originalNode = state.activeInGroup;
    setState(() {
      _running = true;
      _currentIndex = 0;
      _total = candidates.length;
      _status = getLocalText.s("Starting final VPN/TUN stage for %d passed nodes…", candidates.length);
      _results.clear();
    });

    try {
      for (var i = 0; i < candidates.length; i++) {
        if (!_home.state.tunnelUp ||
            _home.state.selectedGroup != group ||
            _handoff.runId != handoffRunId) {
          _status = getLocalText.s("VPN/group/pipeline changed; final stage aborted.");
          break;
        }

        final tag = candidates[i];
        if (mounted) {
          setState(() {
            _currentIndex = i + 1;
            _status = getLocalText.s("TUN download %d/%d: %s", _currentIndex, _total, tag);
          });
        }
        if (_home.state.activeInGroup != tag) {
          final selected = await _home.switchNode(tag);
          if (!selected || _home.state.activeInGroup != tag) {
            if (mounted) {
              setState(() {
                _results.add(_TunProbeResult(
                  tag: tag,
                  bytes: 0,
                  elapsedMs: 0,
                  speedBps: 0,
                  error: 'Node selection not confirmed',
                ));
                _status = getLocalText.s("Could not activate passed node: %s", tag);
              });
            }
            continue;
          }
        }

        // selectOutbound acknowledgement confirms the selector state, but
        // the Android VPN route and sing-box outbound may need a short settle
        // interval before a fresh socket is opened. Avoid measuring on the
        // previous node's still-draining connections.
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        if (!_home.state.tunnelUp ||
            _home.state.selectedGroup != group ||
            _home.state.activeInGroup != tag ||
            _handoff.runId != handoffRunId) {
          throw StateError('VPN route or selected node changed before TUN probe');
        }
        // Verify Android routes this app's default network through a VPN
        // transport. A connected LXBox service alone is insufficient: proxy
        // mode / bypass can leave ordinary HttpClient traffic off-TUN.
        if (!await _isAndroidVpnRouteActive()) {
          throw StateError(
            'Android does not report an active VPN transport for this app; '
            'refusing to label this download as a TUN measurement',
          );
        }
        // Confirm that ordinary app traffic through TUN exits through the
        // exact outbound currently selected in sing-box, not a bypass/direct
        // route. A mismatch is an attribution failure, never a node-quality
        // verdict.
        try {
          await _verifySelectedEgress(tag);
        } catch (error) {
          // A mismatch belongs to this candidate only. Record it and keep
          // processing the remaining nodes in the sequential batch.
          if (mounted) {
            setState(() {
              _results.add(_TunProbeResult(
                tag: tag,
                bytes: 0,
                elapsedMs: 0,
                speedBps: 0,
                error: 'TUN egress attribution failed: $error',
              ));
              _status = getLocalText.s(
                "Node failed egress verification; continuing with the next node.",
              );
            });
            await _persistResults();
          }
          continue;
        }

        if (mounted) {
          setState(() => _status =
              getLocalText.s("VPN/TUN test %d/%d: %s", i + 1, candidates.length, tag));
        }
        var result = await _measure(tag);
        // Re-check the Android VPN transport and selector after the transfer.
        // If either changed mid-request, discard the speed: it cannot be
        // attributed safely to this candidate.
        final stillSameNode = _home.state.tunnelUp &&
            _home.state.selectedGroup == group &&
            _home.state.activeInGroup == tag &&
            _handoff.runId == handoffRunId;
        final vpnStillActive = await _isAndroidVpnRouteActive();
        var egressVerified = stillSameNode && vpnStillActive;
        String? egressError;
        if (egressVerified) {
          try {
            await _verifySelectedEgress(tag);
          } catch (error) {
            egressVerified = false;
            egressError = error.toString();
          }
        }
        if (!stillSameNode || !vpnStillActive || !egressVerified) {
          result = _TunProbeResult(
            tag: tag,
            bytes: 0,
            elapsedMs: result.elapsedMs,
            speedBps: 0,
            error: !stillSameNode
                ? 'VPN/node changed during download; result discarded'
                : !vpnStillActive
                    ? 'Android VPN route lost during download; result discarded'
                    : 'TUN egress attribution failed; result discarded: $egressError',
          );
          if (mounted) {
            setState(() {
              _results.add(result);
              _status = !stillSameNode || !vpnStillActive
                  ? getLocalText.s("VPN route changed; final stage aborted.")
                  : getLocalText.s("Node egress verification failed; continuing.");
            });
            await _persistResults();
          }
          // A node-specific egress mismatch must not block later candidates.
          // A lost VPN route or changed selector invalidates the whole batch.
          if (!stillSameNode || !vpnStillActive) break;
          continue;
        }
        if (mounted) {
          setState(() => _results.add(result));
          await _persistResults();
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() => _status = getLocalText.s("Final VPN/TUN stage stopped: %s", error));
      }
    } finally {
      // Restore the original user selection only if this is still the same
      // active VPN and selector group. Never stop/restart the user's VPN.
      if (originalNode != null &&
          _home.state.tunnelUp &&
          _home.state.selectedGroup == group &&
          _home.state.activeInGroup != originalNode) {
        try {
          await _home.switchNode(originalNode);
        } catch (error) {
          if (mounted) {
            setState(() => _status =
                getLocalText.s("Test ended, but restoring the original node failed: %s", error));
          }
        }
      }
      if (AutoHubCandidateRuntime.instance.hasActiveSession) {
        try {
          await AutoHubCandidateRuntime.instance.restore();
        } catch (error) {
          if (mounted) {
            setState(() => _status =
                getLocalText.s("Restore failed: %s", error));
          }
        }
      }
      if (mounted) {
        setState(() {
          _running = false;
          if (!_status.startsWith('Final VPN/TUN stage stopped:') &&
              !_status.startsWith('Test ended, but restoring') &&
              !_status.startsWith('Restore failed:') &&
              !_status.startsWith('VPN route changed;')) {
            _status = getLocalText.s("Final VPN/TUN stage finished. Upstream stage results were not modified.");
          }
        });
      }
    }
  }

  String _formatSpeed(int bps) => '${(bps / 1000).toStringAsFixed(1)} KB/s';

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _handoff,
      builder: (context, _) {
        final nodes = _handoff.passedNodeTags;
        // Keep probe execution order intact, but present completed measurements
        // as a fastest-first ranking. Failed/empty measurements remain last.
        final rankedResults = List<_TunProbeResult>.of(_results)
          ..sort((a, b) {
            final aSpeed = a.passed ? a.speedBps : -1;
            final bSpeed = b.passed ? b.speedBps : -1;
            return bSpeed.compareTo(aSpeed);
          });
        return ListView(
          padding: const EdgeInsets.all(16).withSafeBottom(context),
          children: [
            Text(
              getLocalText.s("AutoSubHub · Final VPN/TUN stage"),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              getLocalText.s("This stage accepts only nodes published after all five pre-TUN gates completed. It does not rescan the subscription or filter nodes by protocol. Downloads use ordinary HTTPS without an explicit proxy, through the active LXBox VPN/TUN."),
            ),
            const SizedBox(height: 12),
            Text(getLocalText.s("Tunnel: %s", getLocalText.s(_home.state.tunnelUp ? "Connected" : "Disconnected"))),
            Text(getLocalText.s("Handoff group: %s", _handoff.group ?? "—")),
            Text(getLocalText.s("Pre-TUN pipeline complete: %s", getLocalText.s(_handoff.preTunCompleted ? "Yes" : "No"))),
            Text(getLocalText.s("Passed all five pre-TUN gates: %d", nodes.length)),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _running || !_handoff.preTunCompleted || nodes.isEmpty ? null : _run,
              icon: const Icon(Icons.play_arrow),
              label: Text(_running
                  ? getLocalText.s("Testing…")
                  : getLocalText.s("Test %d passed nodes through TUN", nodes.length)),
            ),
            const SizedBox(height: 12),
            if (_running) ...[
              Row(children: [
                Expanded(child: Text(getLocalText.s("Node %d / %d", _currentIndex, _total))),
                Text(getLocalText.s("%d%%", _total == 0 ? 0 : (_currentIndex * 100 ~/ _total))),
              ]),
              const SizedBox(height: 6),
              LinearProgressIndicator(value: _total == 0 ? null : _currentIndex / _total),
            ],
            Text(_status),
            const SizedBox(height: 12),
            for (var rank = 0; rank < rankedResults.length; rank++)
              Card(
                child: ListTile(
                  leading: Icon(
                    rankedResults[rank].passed
                        ? Icons.check_circle
                        : Icons.error_outline,
                    color: rankedResults[rank].passed
                        ? Colors.green
                        : Colors.orange,
                  ),
                  title: Text(
                    '${rank + 1}. ${rankedResults[rank].tag}',
                  ),
                  subtitle: Text(
                    rankedResults[rank].error ??
                        '${rankedResults[rank].bytes} bytes · ${rankedResults[rank].elapsedMs} ms',
                  ),
                  trailing: Text(
                    rankedResults[rank].passed
                        ? _formatSpeed(rankedResults[rank].speedBps)
                        : getLocalText.s("Failed"),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              getLocalText.s("The stage coordinator must publish the final passed-node list through AutoHubProbeHandoff after stage 5. This screen never chooses replacement candidates."),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    );
  }
}
