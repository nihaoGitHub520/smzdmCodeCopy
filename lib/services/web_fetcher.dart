import 'dart:async';
import 'dart:convert';

import 'package:webview_flutter/webview_flutter.dart';

/// 站点上了 JS 挑战（202 + probe.js），纯 HTTP 客户端拿不到真页面。
/// 这里用真实 WebView 加载页面：由系统浏览器内核执行 probe.js / 完成验证，
/// 再把渲染后的 outerHTML 与 document.cookie 取回给 Dart 层解析。
///
/// 使用方式：
/// - HomePage 在 widget 树里挂一个 1x1 的 WebViewWidget，并调用 attach(controller)；
/// - SmzdmService 注入 WebFetcher.instance.load 作为 HTTP 失败后的兜底抓取器。
class WebFetcher {
  WebFetcher._();
  static final WebFetcher instance = WebFetcher._();

  WebViewController? _controller;
  Completer<String>? _pending;
  bool _polling = false;
  String _lastUrl = '';
  String _cookie = '';
  String? _verifiedUrl;

  /// document.cookie，可回传给普通 HTTP 请求复用
  String get cookie => _cookie;

  String get lastUrl => _lastUrl;

  /// 是否需要用户手动在网页里过验证码
  bool _needManualVerify = false;
  bool get needManualVerify => _needManualVerify;

  void attach(WebViewController controller) {
    _controller = controller;
  }

  /// 标记「用户已在网页里完成验证」，下次同 URL 不再 reload，直接读当前 DOM
  void markVerified() {
    _verifiedUrl = _lastUrl;
    _needManualVerify = false;
  }

  /// 加载 URL 并返回完整 HTML；失败抛出可读的错误信息
  Future<String> load(String url) async {
    final c = _controller;
    if (c == null) throw Exception('网页容器尚未就绪，请稍后重试');

    final old = _pending;
    if (old != null && !old.isCompleted) {
      old.completeError(Exception('上一次网页加载被取消'));
    }
    final done = Completer<String>();
    _pending = done;
    _polling = false;
    _lastUrl = url;

    // 已经手动验证过同一地址：别再 reload，否则验证状态会丢
    if (_verifiedUrl != url) {
      await c.loadRequest(Uri.parse(url));
    }
    _startPolling();
    return done.future;
  }

  /// NavigationDelegate.onPageFinished 回调
  void onPageFinished(String url) {
    _startPolling();
  }

  void _startPolling() {
    if (_polling || _pending == null || _pending!.isCompleted) return;
    _polling = true;
    unawaited(_poll());
  }

  Future<void> _poll() async {
    final done = _pending;
    if (done == null) return;
    for (var i = 0; i < 30; i++) {
      await Future.delayed(const Duration(milliseconds: 700));
      if (!identical(_pending, done) || done.isCompleted) return;
      final data = await _readDom();
      if (data == null) continue;
      final html = data['h'] as String? ?? '';
      _cookie = data['c'] as String? ?? '';
      if (html.isEmpty || _isChallenge(html)) continue;
      _verifiedUrl = _lastUrl;
      _needManualVerify = false;
      if (!done.isCompleted) done.complete(html);
      return;
    }
    // 30 * 0.7s 仍是验证页：多半需要人工点验证码
    _needManualVerify = true;
    if (!done.isCompleted) {
      done.completeError(Exception('网页验证未完成，请点「打开网页验证」手动通过后再重试'));
    }
  }

  /// 通过 JS bridge 取回 DOM 与 cookie
  Future<Map<String, dynamic>?> _readDom() async {
    final c = _controller;
    if (c == null) return null;
    try {
      final res = await c.runJavaScriptReturningResult(
        'JSON.stringify({h: document.documentElement.outerHTML, c: document.cookie})',
      );
      final decoded = _decode(res);
      final map = jsonDecode(decoded);
      if (map is Map<String, dynamic>) return map;
    } catch (_) {
      // 页面正在跳转 / JS 尚未就绪，下一轮再试
    }
    return null;
  }

  /// Android WebView 会把 JS 返回值再包一层 JSON 字符串
  String _decode(Object res) {
    final raw = res.toString();
    try {
      final v = jsonDecode(raw);
      if (v is String) return v;
    } catch (_) {}
    return raw;
  }

  static bool _isChallenge(String html) {
    if (html.length > 4000) return false;
    return html.contains('probe.js') ||
        html.contains('TCaptcha') ||
        html.contains('captcha') ||
        html.contains('var buid');
  }
}
