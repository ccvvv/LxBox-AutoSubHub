import 'dart:async';

import '../vpn/box_vpn_client.dart';
import '../vpn/cc_channel.dart';

/// Owns the in-memory candidate config lifecycle for one diagnostic run.
///
/// reloadVPN() only broadcasts ACTION_RELOAD and returns before the core has
/// finished reloading. Every transition therefore waits for GetRunningConfig
/// to prove that the expected config is actually active.
class AutoHubTemporaryConfigSession {
  AutoHubTemporaryConfigSession({
    BoxVpnClient? vpn,
    CcChannel? channel,
    this.reloadTimeout = const Duration(seconds: 35),
    this.pollInterval = const Duration(milliseconds: 350),
  })  : _vpn = vpn ?? BoxVpnClient.I,
        _channel = channel ?? CcChannel.instance;

  final BoxVpnClient _vpn;
  final CcChannel _channel;
  final Duration reloadTimeout;
  final Duration pollInterval;

  String? _sessionId;
  String? _marker;
  bool _installed = false;
  bool _startedVpnForSession = false;

  bool get isInstalled => _installed;
  bool get hasSession => _sessionId != null;

  /// Install [config] in :bg memory and wait until the live core reports
  /// [liveMarker]. The marker should be a unique candidate group/outbound tag.
  Future<void> install({
    required String sessionId,
    required String config,
    required String liveMarker,
    required bool tunnelWasUp,
  }) async {
    if (_sessionId != null) {
      throw StateError('A temporary config session is already active.');
    }
    if (sessionId.isEmpty || liveMarker.isEmpty || !config.contains(liveMarker)) {
      throw ArgumentError('sessionId, liveMarker and marker-bearing config are required.');
    }

    _sessionId = sessionId;
    _marker = liveMarker;
    var accepted = false;
    try {
      accepted = await _channel.setProbeConfig(sessionId, config);
      if (!accepted) {
        throw StateError('Background process rejected the temporary config.');
      }
      if (tunnelWasUp) {
        final requested = await _vpn.reloadVPN();
        if (!requested) throw StateError('VPN reload request was not accepted.');
      } else {
        _startedVpnForSession = true;
        final started = await _vpn.startVPN();
        if (!started) throw StateError('Android VPN start was not accepted; permission may be required.');
      }
      await _waitForLiveConfig((raw) => raw.contains(liveMarker));
      _installed = true;
    } catch (_) {
      if (accepted) {
        await _rollback(sessionId, liveMarker);
      } else {
        _clearOwnership();
      }
      rethrow;
    }
  }

  /// Clear the in-memory config, reload the saved config, and verify that the
  /// candidate marker is gone before releasing ownership of this session.
  Future<void> restore() async {
    final sessionId = _sessionId;
    final marker = _marker;
    if (sessionId == null || marker == null) return;

    final cleared = await _channel.clearProbeConfig(sessionId);
    if (!cleared) {
      throw StateError('Could not clear the temporary config for this session.');
    }
    if (_startedVpnForSession) {
      final stopped = await _vpn.stopVPN();
      if (!stopped) {
        throw StateError('Could not stop the VPN started for the diagnostic run.');
      }
    } else {
      final requested = await _vpn.reloadVPN();
      if (!requested) {
        throw StateError('Restore reload request was not accepted.');
      }
      await _waitForLiveConfig((raw) => !raw.contains(marker));
    }
    _clearOwnership();
  }

  Future<void> _rollback(String sessionId, String marker) async {
    try {
      final cleared = await _channel.clearProbeConfig(sessionId);
      if (cleared) {
        if (_startedVpnForSession) {
          await _vpn.stopVPN();
        } else if (await _vpn.reloadVPN()) {
          await _waitForLiveConfig((raw) => !raw.contains(marker));
        }
      }
    } finally {
      // Keep ownership if native still reports a temporary config. A caller
      // can retry restore instead of starting another overlapping session.
      final remains = await _channel.hasProbeConfig();
      if (!remains) _clearOwnership();
    }
  }

  Future<void> _waitForLiveConfig(bool Function(String raw) predicate) async {
    final deadline = DateTime.now().add(reloadTimeout);
    while (DateTime.now().isBefore(deadline)) {
      final raw = await _channel.getRunningConfig();
      if (raw != null && predicate(raw)) return;
      await Future<void>.delayed(pollInterval);
    }
    throw TimeoutException(
      'The live sing-box config did not reach the expected diagnostic state.',
      reloadTimeout,
    );
  }

  void _clearOwnership() {
    _sessionId = null;
    _marker = null;
    _installed = false;
    _startedVpnForSession = false;
  }
}
