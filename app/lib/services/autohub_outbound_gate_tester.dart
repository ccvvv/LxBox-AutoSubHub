import 'dart:convert' show utf8;

import '../vpn/cc_channel.dart';
import 'diagnostics/connection_test.dart';

/// AutoSubHub stages 2–4, addressed to a specific outbound tag. These calls
/// never change the active selector. The caller must start the pipeline from
/// an explicit user action; no periodic/background node sweep is performed.
class AutoHubOutboundGateTester {
  AutoHubOutboundGateTester({CcChannel? channel})
      : _channel = channel ?? CcChannel.instance;

  final CcChannel _channel;

  static const Duration _timeout = Duration(seconds: 8);
  static const String _userAgent = 'AutoSubHub-Android/0.1';

  static const Map<String, String> applicationUrls = {
    'youtube': 'https://www.youtube.com/',
    'telegram': 'https://web.telegram.org/',
    'google': 'https://www.google.com/generate_204',
    'chatgpt': 'https://chatgpt.com/',
    'github': 'https://github.com/',
    'wikipedia': 'https://www.wikipedia.org/',
    'discord': 'https://discord.com/',
    'reddit': 'https://www.reddit.com/',
    'x': 'https://x.com/',
  };

  static const Map<String, String> streamingUrls = {
    'netflix': 'https://www.netflix.com/title/80018499',
    'youtube_premium': 'https://www.youtube.com/premium',
    'disney_plus': 'https://www.disneyplus.com/',
    'bilibili': 'https://api.bilibili.com/x/web-interface/nav',
    'spotify': 'https://open.spotify.com/',
    'tiktok': 'https://www.tiktok.com/',
  };

  static const Map<String, Set<String>> _allowedHosts = {
    'youtube': {'youtube.com', 'youtube-nocookie.com'},
    'telegram': {'telegram.org'},
    'google': {'google.com'},
    'chatgpt': {'chatgpt.com', 'openai.com'},
    'github': {'github.com'},
    'wikipedia': {'wikipedia.org'},
    'discord': {'discord.com'},
    'reddit': {'reddit.com'},
    'x': {'x.com', 'twitter.com'},
  };

  Future<AutoHubGateResult> testSingBoxProxy(String tag) async {
    final trace = await _channel.connectionTestOnce(
      link: 'https://www.google.com/generate_204',
      tag: tag,
      depth: ConnectionTestDepth.http,
      userAgent: 'AutoSubHub-SingBox-Probe/1.0',
      timeout: _timeout,
    );
    final result = trace.result;
    final passed = trace.transportError.isEmpty &&
        result != null &&
        result.error.isEmpty &&
        result.httpStatus == 204;
    return AutoHubGateResult(
      stage: 'singbox_proxy',
      passed: passed,
      checked: 1,
      required: 1,
      details: [
        AutoHubSiteResult(
          name: 'google_generate_204',
          url: 'https://www.google.com/generate_204',
          status: passed ? 'passed' : 'failed',
          httpStatus: result?.httpStatus ?? 0,
          elapsedMs: result?.elapsedMs ?? 0,
          detail: trace.transportError.isNotEmpty
              ? trace.transportError
              : result?.error ?? (result == null ? 'missing_result' : ''),
        ),
      ],
    );
  }

  /// NewApp rule: at least 3 of 9 sites must pass; stop as soon as 3 pass.
  Future<AutoHubGateResult> testApplications(String tag) async {
    final results = <AutoHubSiteResult>[];
    var passed = 0;
    for (final entry in applicationUrls.entries) {
      final result = await _getSite(tag, entry.key, entry.value);
      results.add(result);
      if (result.status == 'passed') passed++;
      if (passed >= 3) break;
    }
    return AutoHubGateResult(
      stage: 'applications',
      passed: passed >= 3,
      checked: results.length,
      required: 3,
      details: results,
    );
  }

  /// NewApp rule: at least one explicit streaming unlock verdict; stop at 1.
  Future<AutoHubGateResult> testStreaming(String tag) async {
    final results = <AutoHubSiteResult>[];
    var confirmed = 0;
    for (final entry in streamingUrls.entries) {
      final result = await _getSite(tag, entry.key, entry.value,
          streaming: true);
      results.add(result);
      if (result.status == 'yes') confirmed++;
      if (confirmed >= 1) break;
    }
    return AutoHubGateResult(
      stage: 'streaming',
      passed: confirmed >= 1,
      checked: results.length,
      required: 1,
      details: results,
    );
  }

  Future<AutoHubSiteResult> _getSite(
    String tag,
    String name,
    String url, {
    bool streaming = false,
  }) async {
    final started = DateTime.now();
    try {
      // The kernel URL probe follows redirects and returns their chain plus
      // the bounded response body. A 1 MiB cap is enough for the 1 KiB app
      // sample and the bounded streaming classifiers.
      final result = await _channel.getUrlViaOutbound(
        tag,
        link: url,
        timeoutMs: _timeout.inMilliseconds,
        maxBytes: streaming
            ? ((name == 'netflix' || name == 'disney_plus') ? 200000 : 65536)
            : 1024,
        userAgent: streaming
            ? 'AutoSubHub-Streaming-Check/1.0'
            : _userAgent,
        headers: name == 'bilibili'
            ? const [['Referer', 'https://www.bilibili.com/']]
            : const [],
      );

      if (result.error.isNotEmpty) {
        return AutoHubSiteResult(
          name: name,
          url: url,
          status: _isTimeout(result.error) ? 'timeout' : 'failed',
          httpStatus: result.status,
          elapsedMs: result.elapsedMs,
          detail: result.error,
        );
      }

      if (streaming) {
        final verdict = _classifyStreaming(
          name,
          result.status,
          result.content,
        );
        return AutoHubSiteResult(
          name: name,
          url: url,
          status: verdict.$1,
          httpStatus: result.status,
          elapsedMs: result.elapsedMs,
          detail: verdict.$2,
        );
      }

      final expected = name == 'google' ? 204 : 200;
      final redirectHostsAllowed = _redirectsAllowed(name, url, result.redirects);
      final contentType = _header(result.headers, 'content-type').toLowerCase();
      final sampleBytes = utf8.encode(result.content).length;
      final bodyValid = name == 'google' ||
          (sampleBytes > 0 &&
              (contentType.contains('text/html') ||
                  contentType.contains('application/xhtml+xml')));
      final passed = result.status == expected &&
          redirectHostsAllowed &&
          bodyValid;
      return AutoHubSiteResult(
        name: name,
        url: url,
        status: passed ? 'passed' : 'failed',
        httpStatus: result.status,
        elapsedMs: result.elapsedMs,
        detail: !redirectHostsAllowed
            ? 'redirected_to_unexpected_host'
            : !bodyValid
                ? 'empty_body_or_invalid_content_type'
                : result.status == expected
                    ? ''
                    : 'expected_http_$expected',
      );
    } catch (error) {
      return AutoHubSiteResult(
        name: name,
        url: url,
        status: _isTimeout(error.toString()) ? 'timeout' : 'unknown',
        httpStatus: 0,
        elapsedMs: DateTime.now().difference(started).inMilliseconds,
        detail: error.toString(),
      );
    }
  }

  bool _redirectsAllowed(
    String name,
    String originalUrl,
    List<CcRedirectHop> redirects,
  ) {
    final original = Uri.tryParse(originalUrl);
    if (original == null) return false;
    final allowed = _allowedHosts[name] ?? {original.host};
    var current = original;
    for (final hop in redirects) {
      final location = Uri.tryParse(hop.location);
      if (location == null) return false;
      current = current.resolveUri(location);
      final host = current.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
      final originalHost = original.host.toLowerCase().replaceFirst(RegExp(r'^www\\.'), '');
      final matches = host == originalHost ||
          host.endsWith('.$originalHost') ||
          allowed.any((entry) => host == entry || host.endsWith('.$entry'));
      if (!matches) return false;
    }
    return true;
  }

  String _header(List<(String, String)>? headers, String key) {
    for (final entry in headers ?? const <(String, String)>[]) {
      if (entry.$1.toLowerCase() == key) return entry.$2;
    }
    return '';
  }

  bool _isTimeout(String value) =>
      value.toLowerCase().contains('timeout') ||
      value.toLowerCase().contains('timed out');

  (String, String) _classifyStreaming(
    String name,
    int code,
    String body,
  ) {
    final text = body.toLowerCase();
    const blockedMarkers = [
      'not available in your country',
      'not available in your region',
      'unavailable in your country',
      'unavailable in your region',
      "isn't available in your country",
      'is not available in your location',
    ];
    final blockedRegion = blockedMarkers.any(text.contains);
    if (code == 403 || code == 451 || blockedRegion) {
      return ('no', blockedRegion
          ? '页面明确提示当前地区不可用'
          : '服务返回 HTTP $code');
    }
    if (name == 'netflix' && code == 200 && text.contains('80018499')) {
      return ('yes', 'Netflix 指定测试片目页面包含目标片目 ID；不代表实际播放已验证');
    }
    if (name == 'bilibili' && code == 200) {
      final apiCode = _readBilibiliCode(text);
      return ('partial', apiCode == 0
          ? 'Bilibili 导航 API 可访问，但未验证地区视频播放'
          : 'Bilibili API 非零或无法解析；不能据此判定地区封锁');
    }
    if (code == 200) {
      final detail = switch (name) {
        'netflix' => 'Netflix 页面可访问，但未发现指定片目证据',
        'youtube_premium' => text.contains('premium')
            ? 'Premium 页面可访问，但页面标记不等于地区/会员权益验证'
            : '页面可访问，但未发现 Premium 页面证据',
        'disney_plus' => 'Disney+ 页面可访问，但未验证地区目录或播放权限',
        'spotify' => 'Spotify 页面可访问，但未验证地区曲库或播放权限',
        'tiktok' => 'TikTok 页面可访问，但未验证地区内容可用性',
        _ => '页面可访问，但缺少地区解锁证据',
      };
      return ('partial', detail);
    }
    if ({301, 302, 303, 307, 308}.contains(code)) {
      return ('partial', '服务发生重定向；重定向本身不能证明地区解锁');
    }
    if (code == 429 || code >= 500) {
      return ('unknown', '服务端限流或暂时异常 HTTP $code，不能判定节点地区能力');
    }
    return ('unknown', '未获得可判定的服务响应 HTTP $code');
  }

  int _readBilibiliCode(String text) {
    final match = RegExp(r'"code"\s*:\s*(-?\d+)').firstMatch(text);
    return int.tryParse(match?.group(1) ?? '') ?? -2147483648;
  }
}

class AutoHubGateResult {
  const AutoHubGateResult({
    required this.stage,
    required this.passed,
    required this.checked,
    required this.required,
    required this.details,
  });

  final String stage;
  final bool passed;
  final int checked;
  final int required;
  final List<AutoHubSiteResult> details;
}

class AutoHubSiteResult {
  const AutoHubSiteResult({
    required this.name,
    required this.url,
    required this.status,
    required this.httpStatus,
    required this.elapsedMs,
    required this.detail,
  });

  final String name;
  final String url;
  final String status;
  final int httpStatus;
  final int elapsedMs;
  final String detail;
}
