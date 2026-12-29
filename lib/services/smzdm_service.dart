import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import '../models/comment_item.dart';
import '../models/discover_item.dart';
import 'number_filter.dart';

/// 抓「什么值得买」的数据：
/// 1) 发现页的最新爆料列表 → 取第一条的页面 ID
/// 2) 用页面 ID 抓该页面「最新评论」
///
/// 关键点（2026-10 实测）：
/// - 评论是 **服务端直出** 在 HTML 里的，不需要评论接口，禁用 F12 也不影响。
/// - 页面里同时有「热门」`#commentTabBlockHot` 和「最新」`#commentTabBlockNew`，
///   我们要的是「最新」，所以限定在 `#commentTabBlockNew` 内取。
/// - 每条评论正文：`.comment-main-list-item-content-comment`
/// - 评论时间：`.comment-main-list-item-content-info .content-info span`
/// - 发现页列表：`#feed-main-list` 下的 `<li>`，条目自带 `articleid="3_184902762"`
///   和 `href="https://www.smzdm.com/p/184902762/"`，取第一个即可。
class SmzdmService {
  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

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
  // 发现页：最新爆料
  // -------------------------------------------------------------------------

  /// 抓发现页，按页面顺序返回爆料列表（最多 [limit] 条）
  static Future<List<DiscoverItem>> fetchDiscoverItems(
    String discoverUrl, {
    int limit = 10,
  }) async {
    final raw = discoverUrl.trim().isEmpty ? _defaultDiscover : discoverUrl.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null) throw Exception('发现页链接格式不正确');

    final body = await _get(uri.replace(fragment: ''), raw);
    return parseDiscoverItems(body, limit: limit);
  }

  static const _defaultDiscover =
      'https://www.smzdm.com/jingxuan/?tab=hour_rank&sub_tab=hot24';

  /// 从精选页 HTML 解析爆料列表。
  /// 兼容旧发现页 #feed-main-list，以及新版精选页的多种卡片结构。
  static List<DiscoverItem> parseDiscoverItems(String html, {int limit = 10}) {
    final doc = html_parser.parse(html);
    final items = <DiscoverItem>[];
    final seen = <String>{};

    // 旧版发现页仍然优先使用原列表结构。
    final oldContainer = doc.querySelector('#feed-main-list');
    final oldRows = oldContainer?.querySelectorAll('li') ?? <Element>[];
    for (final row in oldRows) {
      _appendDiscoverItem(items, seen, row);
      if (items.length >= limit) return items;
    }

    // 新版精选页使用 Nuxt SSR，商品卡片有稳定的
    // .feed-horizontal-card 结构。必须优先以完整卡片为单位解析，
    // 不能从 a 标签向上遇到任意包含 feed/card 的 class 就提前停止
    // （例如标题 h3 本身也含 feed-horizontal-card 字样）。
    final modernCards = doc.querySelectorAll('.feed-horizontal-card');
    for (final card in modernCards) {
      if (items.length >= limit) break;
      _appendDiscoverItem(items, seen, card);
    }

    // 兼容其它历史页面结构；新版页面已解析到明确卡片时不再扫描
    // 所有 /p/ 链接，避免把评论链接、排行榜及促销区误判成商品。
    if (items.isEmpty) {
      for (final anchor in doc.querySelectorAll('a[href*="/p/"]')) {
        if (items.length >= limit) break;

        Element card = anchor;
        Element? parent = anchor.parent;
        for (var depth = 0; parent != null && depth < 8; depth++) {
          final cls = parent.className;
          final looksLikeCard = parent.localName == 'li' ||
              parent.localName == 'article' ||
              RegExp(r'(card|feed|item|article|goods|rank)', caseSensitive: false)
                  .hasMatch(cls);
          if (looksLikeCard) {
            card = parent;
            break;
          }
          parent = parent.parent;
        }
        _appendDiscoverItem(items, seen, card, fallbackAnchor: anchor);
      }
    }

    if (items.isEmpty) {
      throw Exception('精选页没有解析到商品条目。网页可能触发验证，或页面结构再次变化。');
    }
    return items.take(limit).toList();
  }

  static void _appendDiscoverItem(
    List<DiscoverItem> items,
    Set<String> seen,
    Element card, {
    Element? fallbackAnchor,
  }) {
    final id = _articleIdOf(card) ??
        (fallbackAnchor == null ? null : _articleIdOf(fallbackAnchor));
    if (id == null || seen.contains(id)) return;

    String textOf(List<String> selectors) {
      for (final selector in selectors) {
        final value = _plainText(card.querySelector(selector));
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    var title = textOf([
      '.feed-horizontal-card__title-link',
      '.feed-horizontal-card__title',
      '.feed-ver-title',
      '[class*="title"]',
      'h1',
      'h2',
      'h3',
    ]);
    if (title.isEmpty) {
      title = _plainText(fallbackAnchor ?? card.querySelector('a[href*="/p/"]'));
    }
    if (title.isEmpty) title = _plainText(card);
    if (title.isEmpty) return;

    seen.add(id);
    items.add(DiscoverItem(
      id: id,
      title: title,
      mall: textOf([
        '.feed-horizontal-deal-card__mall',
        'a.tag-bottom-right',
        '[class*="mall"]',
        '[class*="shop"]',
        '[class*="merchant"]',
      ]),
      price: _discoverPrice(card),
      time: textOf([
        '.feed-horizontal-card__time',
        '.feed-ver-date',
        '[class*="time"]',
        'time',
      ]),
    ));
  }

  /// 从新版价格组件拼接完整价格，避免 DOM 节点之间的空格把小数拆开。
  static String _discoverPrice(Element card) {
    final main = card.querySelector('.feed-deal-price__main');
    if (main != null) {
      final value = main.text.replaceAll(RegExp(r'\\s+'), '').trim();
      if (value.isNotEmpty) return value;
    }
    for (final selector in ['.z-highlight', '[class*="price"]']) {
      final value = _plainText(card.querySelector(selector));
      if (value.isNotEmpty) return value;
    }
    return '';
  }

  /// 取一个 `<li>` 的页面 ID：先看 articleid 属性，再退回 /p/<id>/ 链接
  static String? _articleIdOf(Element li) {
    final attr = li.attributes['articleid'];
    if (attr != null) {
      final m = RegExp(r'(\d{6,})').firstMatch(attr);
      if (m != null) return m.group(1);
    }
    final href = (li.localName == 'a' ? li : li.querySelector('a[href*="/p/"]'))
        ?.attributes['href'];
    if (href != null) {
      final m = RegExp(r'/p/(\d+)').firstMatch(href);
      if (m != null) return m.group(1);
    }
    return null;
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

    final body = await _get(uri.replace(fragment: ''), target);
    return parseComments(body);
  }

  /// 从详情页 HTML 解析最新评论（纯净函数，方便单测）
  static List<CommentItem> parseComments(String html) {
    final doc = html_parser.parse(html);

    // 限定「最新」列表；若页面结构变化则退回全局
    var items =
        doc.querySelectorAll('#commentTabBlockNew li.comment-main-list-item');
    if (items.isEmpty) {
      items = doc.querySelectorAll('li.comment-main-list-item');
    }

    if (items.isEmpty) {
      // 再兜底：直接找正文节点
      final fallback = <CommentItem>[];
      for (final b
          in doc.querySelectorAll('.comment-main-list-item-content-comment')) {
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

  static Future<String> _get(Uri uri, String referer) async {
    final resp = await http.get(
      uri,
      headers: {
        'User-Agent': _userAgent,
        'Accept':
            'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9',
        'Referer': referer,
      },
    ).timeout(const Duration(seconds: 25));

    if (resp.statusCode != 200) {
      throw Exception('网页返回状态码 ${resp.statusCode}');
    }
    // 统一按 UTF-8 解码，避免中文乱码
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }
}
