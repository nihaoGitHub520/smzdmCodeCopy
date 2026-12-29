import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import '../models/comment_item.dart';
import '../models/discover_item.dart';
import 'number_filter.dart';

/// 抓「什么值得买」的数据：
/// 1) 榜单页（精选 - 小时榜 - 24小时最热）的条目列表 → 取第一条的页面 ID
/// 2) 用页面 ID 抓该页面「最新评论」
///
/// 关键点（2026-12 站点改版后）：
/// - 榜单入口改为 https://www.smzdm.com/jingxuan/?tab=hour_rank&sub_tab=hot24
/// - 新版卡片的标题在 h1~h5 里的 <a href="/p/xxx/">，链接内还带角标 <img>；
///   商城/价格/时间/收藏/评论/去购买都在同一个卡片容器里。
/// - 因为页面 class 会随版式变动，这里不写死单一 class：
///   先按「标题链接」特征按文档顺序取 ID，再用常见容器补全字段，
///   最后还有正则兜底，保证改版后仍能拿到榜单顺序。
/// - 评论仍是服务端直出：优先 #commentTabBlockNew 内
///   li.comment-main-list-item / .comment-main-list-item-content-comment。
class SmzdmService {
  /// 反爬兜底抓取器：由 HomePage 注入 WebView 实现（执行 JS 挑战后回传 DOM）
  static Future<String> Function(String url)? htmlFetcher;

  /// WebView 验证后拿到的 document.cookie，供普通 HTTP 请求复用
  static String Function()? cookieProvider;

  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  // -------------------------------------------------------------------------
  // 链接处理
  // -------------------------------------------------------------------------

  /// 由页面 ID 生成标准「最新评论」地址
  static String commentsUrl(String articleId) =>
      'https://www.smzdm.com/p/$articleId/p1/?sort_tab=new/';

  /// 把用户粘贴的任意 smzdm 链接归一化成标准「最新评论」地址
  ///
  /// 支持：
  /// - https://www.smzdm.com/p/184881376/  (任意 query)
  /// - https://www.smzdm.com/p/184881376/p1/?sort_tab=new/#comments
  /// - 只贴了页面 ID：184881376
  static String normalizeUrl(String input) {
    final raw = input.trim();
    if (raw.isEmpty) return raw;

    // 1) 优先从路径 /p/<数字> 提取页面 ID
    var m = RegExp(r'/p/(\d+)').firstMatch(raw);
    // 2) 退而求其次：找孤立的 9 位数字（用户可能只贴了 ID）
    m ??= RegExp(r'(?:^|[^0-9])([0-9]{9})(?:[^0-9]|$)').firstMatch(raw);

    final id = m?.group(1);
    if (id != null && id.isNotEmpty) return commentsUrl(id);

    // 3) 实在找不到 ID，就原样使用（去掉锚点）
    return raw.split('#').first;
  }

  // -------------------------------------------------------------------------
  // 榜单页：24小时最热
  // -------------------------------------------------------------------------

  /// 抓榜单页，按页面顺序返回商品列表（最多 [limit] 条）
  static Future<List<DiscoverItem>> fetchDiscoverItems(
    String discoverUrl, {
    int limit = 10,
  }) async {
    final raw = discoverUrl.trim().isEmpty ? _defaultDiscover : discoverUrl.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null) throw Exception('榜单页链接格式不正确');

    final clean = uri.replace(fragment: '');
    final body = await _get(clean, raw);
    try {
      return parseDiscoverItems(body, limit: limit);
    } catch (_) {
      // 200 但返回空壳 / 新版结构没解析出来时，再用 WebView 抓一次
      final fallback = htmlFetcher;
      if (fallback == null) rethrow;
      return parseDiscoverItems(await fallback(clean.toString()), limit: limit);
    }
  }

  static const _defaultDiscover =
      'https://www.smzdm.com/jingxuan/?tab=hour_rank&sub_tab=hot24';

  /// 从榜单页 HTML 里解析商品列表（纯净函数，方便单测）
  ///
  /// 解析顺序（按文档顺序去重）：
  /// 1. 标题链接：a[href*="/p/"] 且位于标题标签内 / 内嵌角标图 / 带 title 类
  /// 2. 常见列表容器（#feed-main-list 等）里的 li[articleid]
  /// 3. 兜底：其余 /p/ 链接、或直接正则扫全文
  static List<DiscoverItem> parseDiscoverItems(String html, {int limit = 10}) {
    final doc = html_parser.parse(html);
    final entries = <_FeedEntry>[];
    final seen = <String>{};

    void add(String? id, Element? title, Element? card) {
      if (id == null || id.isEmpty || !seen.add(id)) return;
      entries.add(_FeedEntry(id, title, card));
    }

    // --- 1) 主榜单：标题链接（新版精选页的核心特征） ---
    for (final a in doc.querySelectorAll('a[href*="/p/"]')) {
      final href = a.attributes['href'] ?? '';
      if (href.contains('#comments')) continue;
      final id = RegExp(r'/p/(\d{6,})').firstMatch(href)?.group(1);
      if (id == null) continue;
      if (!_looksLikeTitleLink(a) || _plainText(a).length < 4) continue;
      add(id, a, _cardOf(a));
    }

    // --- 2) 兼容旧版 / 新版列表容器，补全没被特征命中的条目 ---
    const containerSelectors = [
      '#feed-main-list',
      '.feed-main-list',
      '#feed-list',
      '[id*="feed-main"]',
      '.feed-block-list',
    ];
    for (final sel in containerSelectors) {
      for (final c in doc.querySelectorAll(sel)) {
        for (final node in c.querySelectorAll('li, [articleid]')) {
          final id = _articleIdOf(node);
          if (id == null) continue;
          add(id,
              node.querySelector('.feed-ver-title') ??
                  node.querySelector('h3 a[href*="/p/"]'),
              node);
        }
      }
    }

    // --- 3) 结构全变时：只要页面上还有商品链接就按顺序取 ---
    if (entries.isEmpty) {
      for (final a in doc.querySelectorAll('a[href*="/p/"]')) {
        final href = a.attributes['href'] ?? '';
        if (href.contains('#comments')) continue;
        add(RegExp(r'/p/(\d{6,})').firstMatch(href)?.group(1), a, _cardOf(a));
      }
    }

    // --- 4) 最后兜底：服务端直出的 HTML 文本里扫 /p/<id>/ ---
    if (entries.isEmpty) {
      for (final m in RegExp(r'/p/(\d{6,})/').allMatches(html)) {
        add(m.group(1), null, null);
      }
    }

    if (entries.isEmpty) {
      throw Exception('榜单页里没找到商品ID（页面结构可能又改了，或被反爬拦截）');
    }

    return entries
        .take(limit)
        .map((e) => DiscoverItem(
              id: e.id,
              title: _plainText(e.title),
              mall: _mallOf(e.card),
              price: _priceOf(e.card),
              time: _timeOf(e.card),
            ))
        .toList();
  }

  /// 标题链接特征：标题标签内 / 内嵌角标图 / class 带 title、feed 字样
  static bool _looksLikeTitleLink(Element a) {
    final parent = a.parent;
    final tag = parent is Element ? parent.localName : '';
    if (const ['h1', 'h2', 'h3', 'h4', 'h5', 'h6'].contains(tag)) return true;
    if (a.querySelector('img') != null) return true;
    final cls = a.attributes['class'] ?? '';
    return cls.contains('title') || cls.contains('feed-ver') || cls.contains('feed-block');
  }

  /// 从标题链接向上找「商品卡片」容器（含去购买 / 收藏 / 评论 / articleid）
  static Element? _cardOf(Element a) {
    Element? cur = a;
    for (var i = 0; i < 8 && cur != null; i++) {
      final text = _plainText(cur);
      if (cur.attributes['articleid'] != null ||
          cur.querySelector('a[href*="go.smzdm.com"]') != null ||
          (text.contains('评论') &&
              (text.contains('收藏') || text.contains('去购买')))) {
        return cur;
      }
      final p = cur.parent;
      cur = p is Element ? p : null;
    }
    return null;
  }

  /// 取一个节点的页面 ID：先看 articleid 属性，再退回 /p/<id>/ 链接
  static String? _articleIdOf(Element node) {
    final attr = node.attributes['articleid'];
    if (attr != null) {
      final m = RegExp(r'(\d{6,})').firstMatch(attr);
      if (m != null) return m.group(1);
    }
    final href = node.querySelector('a[href*="/p/"]')?.attributes['href'];
    if (href != null) {
      final m = RegExp(r'/p/(\d+)').firstMatch(href);
      if (m != null) return m.group(1);
    }
    return null;
  }

  static String _mallOf(Element? card) {
    if (card == null) return '';
    final el = card.querySelector('a.tag-bottom-right') ??
        card.querySelector('a[href*="/mall/"]') ??
        card.querySelector('[class*="mall"]');
    return _plainText(el);
  }

  static String _priceOf(Element? card) {
    if (card == null) return '';
    final el = card.querySelector('.z-highlight') ??
        card.querySelector('[class*="price"]') ??
        card.querySelector('[class*="highlight"]');
    final t = _plainText(el);
    if (t.isNotEmpty) return t;
    return RegExp(r'¥\s*\d+(?:\.\d+)?')
            .firstMatch(_plainText(card))
            ?.group(0)
            ?.replaceAll(' ', '') ??
        '';
  }

  static String _timeOf(Element? card) {
    if (card == null) return '';
    final el = card.querySelector('.feed-ver-date') ??
        card.querySelector('[class*="date"]');
    final t = _plainText(el);
    return RegExp(r'\d{1,2}:\d{2}|\d{1,2}-\d{2}')
            .firstMatch(t.isNotEmpty ? t : _plainText(card))
            ?.group(0) ??
        t;
  }

  static String _plainText(Element? el) =>
      (el?.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();

  // -------------------------------------------------------------------------
  // 详情页：最新评论
  // -------------------------------------------------------------------------

  /// 用页面 ID 抓「最新评论」
  static Future<List<CommentItem>> fetchCommentsByArticleId(String id) =>
      fetchComments(commentsUrl(id));

  /// 抓取并解析「最新评论」，返回评论列表（正文 + 时间 + 9 位数字）
  static Future<List<CommentItem>> fetchComments(String url) async {
    final target = normalizeUrl(url);
    final uri = Uri.tryParse(target);
    if (uri == null) throw Exception('链接格式不正确');

    final clean = uri.replace(fragment: '');
    final body = await _get(clean, target);
    final list = parseComments(body);
    if (list.isNotEmpty) return list;
    // HTTP 拿到的是空壳页时，用 WebView 再抓一次
    final fallback = htmlFetcher;
    if (fallback == null) return list;
    return parseComments(await fallback(clean.toString()));
  }

  /// 从详情页 HTML 解析最新评论（纯净函数，方便单测）
  static List<CommentItem> parseComments(String html) {
    final doc = html_parser.parse(html);

    // 限定「最新」列表；若页面结构变化则逐层退回全局
    var items =
        doc.querySelectorAll('#commentTabBlockNew li.comment-main-list-item');
    if (items.isEmpty) {
      items = doc.querySelectorAll('li.comment-main-list-item');
    }
    if (items.isEmpty) {
      items = doc.querySelectorAll(
          '[id*="commentTabBlockNew"] li, [class*="comment-list"] > li');
    }

    if (items.isEmpty) {
      // 再兜底：直接找正文节点
      var nodes =
          doc.querySelectorAll('.comment-main-list-item-content-comment');
      if (nodes.isEmpty) {
        nodes = doc
            .querySelectorAll('[class*="comment"][class*="content"]')
            .where((e) => e.children.length <= 2)
            .toList();
      }
      final fallback = <CommentItem>[];
      for (final b in nodes) {
        final t = _plainText(b);
        if (t.isNotEmpty) {
          fallback.add(CommentItem(
            text: t,
            time: '',
            code: NumberFilter.collapseTo9(t),
          ));
        }
      }
      return fallback;
    }

    final list = <CommentItem>[];
    for (final li in items) {
      final text =
          _plainText(li.querySelector('.comment-main-list-item-content-comment'));
      if (text.isEmpty) continue;

      final time = _plainText(li
          .querySelector('.comment-main-list-item-content-info .content-info span'));

      list.add(CommentItem(
        text: text,
        time: time,
        code: NumberFilter.collapseTo9(text),
      ));
    }
    return list;
  }

  // -------------------------------------------------------------------------
  // 通用 GET
  // -------------------------------------------------------------------------

  /// 先走轻量 HTTP；遇到 JS 挑战（202 + probe.js）自动切到 WebView 兜底
  static Future<String> _get(Uri uri, String referer) async {
    try {
      return await _httpGet(uri, referer);
    } catch (_) {
      final fallback = htmlFetcher;
      if (fallback == null) rethrow;
      final body = await fallback(uri.toString());
      if (body.length < 4000 && body.contains('probe.js')) {
        throw Exception('网页验证未通过，请点「打开网页验证」手动通过后重试');
      }
      return body;
    }
  }

  static Future<String> _httpGet(Uri uri, String referer) async {
    final cookie = cookieProvider?.call() ?? '';
    final resp = await http.get(
      uri,
      headers: {
        'User-Agent': _userAgent,
        'Accept':
            'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9',
        // 用站点首页做来源，比自引用 Referer 更不容易被风控
        'Referer': referer.startsWith('https://www.smzdm.com/')
            ? 'https://www.smzdm.com/'
            : referer,
        // WebView 过验证后拿到的 cookie，能复用就别再挑战一次
        if (cookie.isNotEmpty) 'Cookie': cookie,
      },
    ).timeout(const Duration(seconds: 20));

    // 统一按 UTF-8 解码，避免中文乱码
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);

    // 站点反爬会返回 202 + probe.js 验证页
    if (resp.statusCode != 200) {
      if (resp.statusCode == 202 || body.contains('probe.js')) {
        throw Exception('被网站反爬拦截（HTTP 202 验证页）');
      }
      throw Exception('网页返回状态码 ${resp.statusCode}');
    }
    if (body.length < 2000 && body.contains('probe.js')) {
      throw Exception('被网站反爬拦截（验证页）');
    }
    return body;
  }
}

/// 解析过程中暂存的一条榜单记录
class _FeedEntry {
  final String id;
  final Element? title;
  final Element? card;

  const _FeedEntry(this.id, this.title, this.card);
}
