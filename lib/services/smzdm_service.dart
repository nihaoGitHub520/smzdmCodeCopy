import 'dart:convert';

import 'package:crypto/crypto.dart';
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
  // App 端开放接口（2026-12-30 抓包 + 签名还原，不走网页，不受 probe.js 反爬影响）
  //
  // 1) 24小时最热榜单：haojia-api.smzdm.com/home/list?tag_id=hot24
  //    mall_ids=8645 对应 App 界面里的「拼多多」商城筛选（抓包实测），
  //    不带该参数会混入京东/天猫/唯品会等其它商城的爆料。
  //    sign = MD5(非空参数按 key 排序拼 k=v&... 再追加 &key=<APP_KEY>).大写
  //    time 用当前毫秒时间戳，服务端不需要 cookie。
  // 2) 最新评论：zhiyou.m.smzdm.com/user/comment/ajax_comment_list
  //    无签名，POST article_id & channel_id=1 & order=new 即得 10 条最新评论；
  //    order 对应评论界面的排序按钮：hot=最热 / new=最晚 / old=最早。
  // -------------------------------------------------------------------------
  static const _hot24ApiHost = 'haojia-api.smzdm.com';
  static const _hot24ApiPath = '/home/list';

  /// 客户端固定密钥（App native 库里的 default native key）
  static const _appKey = r'apr1$AwP!wRRT$gJ/q.X24poeBInlUJC';

  static const _commentApiUrl =
      'https://zhiyou.m.smzdm.com/user/comment/ajax_comment_list';

  static const _appUserAgent =
      'smzdm_android_V11.2.10 rv:1210 (2509FPN0BC;Android14;zh)smzdmapp';

  static const _h5UserAgent =
      'Mozilla/5.0 (Linux; Android 14; 2509FPN0BC) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Version/4.0 Chrome/131.0.0.0 Mobile Safari/537.36 '
      'smzdm_android_V11.2.10 rv:1210 (2509FPN0BC;Android14;zh) smzdmapp';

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

    // 默认 24 小时最热榜单优先用 App 接口（无反爬、返回结构稳定）
    if (raw.isEmpty || raw == _defaultDiscover) {
      try {
        final list = await _fetchHot24FromApi(limit);
        if (list.isNotEmpty) return list;
      } catch (_) {
        // 接口失效就回落到原来的网页 / WebView 路线
      }
    }

    final clean = uri.replace(fragment: '');
    final body = await _get(clean, raw);
    try {
      return _onlyPdd(parseDiscoverItems(body, limit: limit));
    } catch (_) {
      // 200 但返回空壳 / 新版结构没解析出来时，再用 WebView 抓一次
      final fallback = htmlFetcher;
      if (fallback == null) rethrow;
      return _onlyPdd(
        parseDiscoverItems(await fallback(clean.toString()), limit: limit),
      );
    }
  }

  /// 网页回落路线也只留拼多多；mall 为空表示网页没解析出商城，无法判断则保留
  static List<DiscoverItem> _onlyPdd(List<DiscoverItem> items) {
    final out = items
        .where((e) => e.mall.isEmpty || e.mall.contains('拼多多'))
        .toList();
    return out.isEmpty ? items : out;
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

    // 能解析出页面 ID 就先走无签名的最新评论接口
    final articleId = RegExp(r'/p/(\d+)').firstMatch(target)?.group(1);
    if (articleId != null) {
      try {
        final list = await _fetchCommentsFromApi(articleId);
        if (list.isNotEmpty) return list;
      } catch (_) {
        // 接口失效就回落到详情页 HTML / WebView
      }
    }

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
  // App 开放接口
  // -------------------------------------------------------------------------

  /// 榜单请求的固定参数（time 用当前毫秒时间戳）
  static Map<String, String> _hot24Params() => {
        'haojia_title_abtest': 'b',
        'screen_h': '1080',
        'device_type_name': '2509FPN0BC',
        'reflow_position': '1',
        'device_brand_name': 'XIAOMI',
        'price_lt': '',
        'sys_v': '14',
        'reflow_page': '1',
        'mall_ids': '8645', // 拼多多
        'exclude_article_ids': '',
        'tab_category_id_str': '',
        'sys_o': 'android',
        'screen_w': '608',
        'past_num': '0',
        'banner_log': '',
        'limit': '20',
        'ab_test': 'b',
        'tag_id': 'hot24',
        'price_gt': '',
        'category_ids': '',
        'page': '1',
        'time_sort': '',
        'order': 'recommend',
        'zhuanzai_ab': 'b',
        'weixin': '0',
        'f': 'android',
        'v': '11.2.10',
        'basic_v': '0',
        'time': DateTime.now().millisecondsSinceEpoch.toString(),
      };

  /// 生成 App 接口签名：非空参数按 key 字典序拼 k=v&...，追加 &key=<APP_KEY> 取 MD5 大写
  static String _sign(Map<String, String> params) {
    final keys = params.keys.where((k) => params[k]!.isNotEmpty).toList()
      ..sort();
    final raw = keys.map((k) => '$k=${params[k]}').join('&');
    return md5.convert(utf8.encode('$raw&key=$_appKey')).toString().toUpperCase();
  }

  /// 24小时最热榜单（App 接口）
  static Future<List<DiscoverItem>> _fetchHot24FromApi(int limit) async {
    final params = _hot24Params();
    final uri = Uri.https(
      _hot24ApiHost,
      _hot24ApiPath,
      {...params, 'sign': _sign(params)},
    );
    final resp = await http.get(
      uri,
      headers: {
        'User-Agent': _appUserAgent,
        'Accept': 'application/json, text/plain, */*',
      },
    ).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('榜单接口返回 ${resp.statusCode}');
    }
    return parseHot24Api(
      utf8.decode(resp.bodyBytes, allowMalformed: true),
      limit: limit,
    );
  }

  /// 解析榜单接口的 data.rows（纯净函数，方便单测）
  static List<DiscoverItem> parseHot24Api(String body, {int limit = 10}) {
    final decoded = json.decode(body);
    if (decoded is! Map) throw Exception('榜单接口返回格式异常');
    final code = decoded['error_code']?.toString();
    if (code != null && code != '0') {
      throw Exception('榜单接口：${decoded['error_msg'] ?? code}');
    }
    final rows = (decoded['data'] as Map?)?['rows'];
    if (rows is! List) throw Exception('榜单接口没有 rows');

    final out = <DiscoverItem>[];
    final seen = <String>{};
    for (final row in rows) {
      if (row is! Map) continue;
      final id = row['article_id']?.toString() ?? '';
      if (!RegExp(r'^\d{6,}$').hasMatch(id) || !seen.add(id)) continue;

      var mall = '';
      final malls = row['article_mall'];
      if (malls is List && malls.isNotEmpty && malls.first is Map) {
        mall = (malls.first as Map)['article_title']?.toString() ?? '';
      }
      // 双保险：万一服务端忽略 mall_ids 混入其它商城，这里再剔一次
      if (mall.isNotEmpty && !mall.contains('拼多多')) continue;
      final price = row['article_price']?.toString() ?? '';
      out.add(DiscoverItem(
        id: id,
        title: row['article_title']?.toString() ?? '',
        mall: mall,
        price: price.isEmpty ? '' : '¥$price',
        time: row['article_format_date']?.toString() ?? '',
      ));
      if (out.length >= limit) break;
    }
    if (out.isEmpty) throw Exception('榜单接口没返回商品');
    return out;
  }

  /// 最新评论（App 端无签名 H5 接口）
  static Future<List<CommentItem>> _fetchCommentsFromApi(String id) async {
    final resp = await http.post(
      Uri.parse(_commentApiUrl),
      headers: {
        'User-Agent': _h5UserAgent,
        'Accept': 'application/json, text/plain, */*',
        'Origin': 'https://www.smzdm.com',
        'Referer': 'https://www.smzdm.com/',
        'X-Requested-With': 'com.smzdm.client.android',
      },
      // 抓包里评论排序由 order 控制：hot=最热 / new=最晚(最新) / old=最早，
      // 这里固定用 new；sort_v2 为空表示首屏（翻页时才带 next_sort_v2）。
      // 刻意不传 is_fold_comment=-1：实测它会过滤掉最新的折叠评论，反而漏码。
      body: {
        'article_id': id,
        'channel_id': '1',
        'order': 'new',
        'root_id': '0',
        'sort_v2': '',
        'self_id': '0',
        'comment_id': '0',
        'atta': '1',
        'with_link': '1',
        'zhi_filter': '0',
        'is_zhi': '0',
        'page_from': '0',
        'with_detection': '',
        'with_wx_link': '1',
        'is_video_cover': '0',
      },
    ).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('评论接口返回 ${resp.statusCode}');
    }
    return parseCommentApi(
      utf8.decode(resp.bodyBytes, allowMalformed: true),
    );
  }

  /// 解析评论接口的 data.rows（纯净函数，方便单测）
  static List<CommentItem> parseCommentApi(String body) {
    final decoded = json.decode(body);
    if (decoded is! Map) return [];
    final rows = (decoded['data'] as Map?)?['rows'];
    if (rows is! List) return [];

    final out = <CommentItem>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final text =
          (row['content']?.toString() ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isEmpty) continue;
      out.add(CommentItem(
        text: text,
        time: row['creation_date']?.toString() ??
            row['creation_time']?.toString() ??
            '',
        code: NumberFilter.collapseTo9(text),
      ));
    }
    return out;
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
