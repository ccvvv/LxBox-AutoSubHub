import 'dart:convert';
import 'dart:io';

import '../vpn/cc_channel.dart';

/// Attributes an ordinary app request to the currently selected sing-box
/// outbound. The IP is used only to reject an unverified TUN measurement;
/// it is never used as a quality score or node filter.
class AutoHubTunEgressVerifier {
  static const String _url = 'https://api64.ipify.org?format=json';

  String _parseIp(String body) {
    final decoded = jsonDecode(body);
    final raw = decoded is Map ? decoded['ip']?.toString() : null;
    final address = raw == null ? null : InternetAddress.tryParse(raw.trim());
    if (address == null) throw StateError('Egress IP response is invalid');
    return address.address;
  }

  Future<String> _readOutboundIp(String tag) async {
    final result = await CcChannel.instance.getUrlViaOutbound(
      tag,
      link: _url,
      timeoutMs: 8000,
      maxBytes: 1024,
      userAgent: 'LXBox-AutoSubHub-Route-Check/1',
    );
    if (!result.ok || result.status != HttpStatus.ok || result.truncated) {
      throw StateError(
        'Selected outbound egress check failed: HTTP ${result.status} ${result.error}',
      );
    }
    return _parseIp(result.content);
  }

  Future<String> _readTunIp() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(Uri.parse(_url))
          .timeout(const Duration(seconds: 8));
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, 'LXBox-AutoSubHub-Route-Check/1');
      final response = await request.close().timeout(const Duration(seconds: 8));
      if (response.statusCode != HttpStatus.ok) {
        throw StateError('TUN egress check returned HTTP ${response.statusCode}');
      }
      final body = await utf8.decoder.bind(response).join()
          .timeout(const Duration(seconds: 8));
      return _parseIp(body);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> verifySelectedEgress(String tag) async {
    final outboundIp = await _readOutboundIp(tag);
    final tunIp = await _readTunIp();
    if (outboundIp != tunIp) {
      throw StateError(
        'TUN egress does not match selected outbound (outbound=$outboundIp, tun=$tunIp)',
      );
    }
  }
}
