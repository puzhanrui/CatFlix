import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;

import 'package:http/http.dart' as http;

import '../../core/logging/app_logger.dart';

/// R135：洛雪 LX 音源第一期——网易云（wy）/ QQ 音乐（tx）
/// 歌曲搜索。只做搜索拿歌曲信息，取播放直链走 LX 脚本
/// （见 lx_runtime.dart）；搜索接口是两家公开 Web 接口，
/// 不带任何账号 cookie（网易云只带 os/appver 形态标记）。
///
/// 失败口径：超时 / 接口异常 / 真无结果三类分开报，绝不把
/// 接口异常说成「没搜到」误导用户换词重试。
class LxSong {
  const LxSong({
    required this.source,
    required this.name,
    required this.singer,
    required this.albumName,
    required this.albumId,
    required this.durationSec,
    required this.songmid,
    required this.imgUrl,
    required this.types,
    required this.musicInfo,
  });

  /// 平台 key：'wy' 网易云 / 'tx' QQ 音乐（与 LX 脚本
  /// inited 声明的 sources key 一致）。
  final String source;
  final String name;
  final String singer;
  final String albumName;
  final String albumId;

  /// 时长（秒）；0 = 接口未给，不编造。
  final int durationSec;

  /// 歌曲 id（网易云数字 id / QQ songmid），LX 脚本主要
  /// 读 musicInfo.songmid。
  final String songmid;
  final String imgUrl;

  /// 该歌支持的音质档（LX 档位名：128k/192k/320k/flac/
  /// flac24bit…），由搜索接口的码率/大小字段推导。
  final List<String> types;

  /// 传给 LX 脚本 handler 的 musicInfo（洛雪桌面端形态：
  /// songmid/name/singer/albumName/albumId/interval/img/
  /// types，tx 另带 meta{songId,albumMid,strMediaMid}）。
  final Map<String, dynamic> musicInfo;
}

class LxSearchResult {
  const LxSearchResult({required this.songs, this.error});

  final List<LxSong> songs;

  /// 非 null = 搜索失败的中文原因（超时/接口异常）；
  /// null 且 songs 为空 = 真无结果。
  final String? error;
}

class LxSearchService {
  LxSearchService._();

  static const String _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  /// 音质档由高到低（降档重试与默认档选择共用）。
  static const List<String> qualityOrder = <String>[
    'flac24bit',
    'hires',
    'flac',
    '320k',
    '192k',
    '128k',
  ];

  static String qualityLabel(String quality) {
    switch (quality) {
      case '128k':
        return '标准 128k';
      case '192k':
        return '较高 192k';
      case '320k':
        return '极高 320k';
      case 'flac':
        return '无损 FLAC';
      case 'flac24bit':
        return '无损 24bit';
      case 'hires':
        return 'Hi-Res';
      default:
        return quality;
    }
  }

  static Future<LxSearchResult> search(
    String source,
    String keyword, {
    int page = 1,
    int pageSize = 20,
  }) {
    final kw = keyword.trim();
    if (kw.isEmpty) {
      return Future<LxSearchResult>.value(
        const LxSearchResult(songs: <LxSong>[]),
      );
    }
    return source == 'tx'
        ? _searchTx(kw, page: page, pageSize: pageSize)
        : _searchWy(kw, page: page, pageSize: pageSize);
  }

  // ---------------- QQ 音乐 ----------------

  // R136：旧 client_search_cp 接口已失效（真机与本机实测均
  // HTTP 500）。换 LX Music 桌面端现行调法：POST
  // u.y.qq.com/cgi-bin/musics.fcg?sign=<zzcSign>，
  // DoSearchForQQMusicDesktop + PC 端 comm/searchid 形状，
  // 本机实测连续 4 次均返回 20 首。sign 算法与 LX 一致
  // （SHA1 抽字 + scramble 异或 base64，全小写）。
  // 失败（HTTP 非 200 / code 非 0 / 空列表但 estimate_sum>0
  // 的风控形态）重试共 3 次，每次换 searchid/guid；仍失败
  // 兜底 smartbox 联想接口（字段少、条数少，但能搜到歌
  // 点播）；兜底也失败才报接口异常。真无结果（code 0 且
  // estimate_sum 0）不重试、不兜底，直接空列表。

  static final Random _txRandom = Random();

  static String _txHex(int len) {
    const chars = '0123456789ABCDEF';
    return List<String>.generate(
      len,
      (_) => chars[_txRandom.nextInt(chars.length)],
    ).join();
  }

  static String _txSign(String text) {
    const part1Indexes = <int>[23, 14, 6, 36, 16, 40, 7, 19];
    const part2Indexes = <int>[16, 1, 32, 12, 19, 27, 8, 5];
    const scramble = <int>[
      89, 39, 179, 150, 218, 82, 58, 252, 177, 52,
      186, 123, 120, 64, 242, 133, 143, 161, 121, 179,
    ];
    final hash = crypto.sha1.convert(utf8.encode(text)).toString();
    String pick(List<int> indexes) => indexes
        .map((i) => i < hash.length ? hash[i] : '')
        .join();
    final part3 = <int>[
      for (var i = 0; i < scramble.length; i++)
        scramble[i] ^
            int.parse(hash.substring(i * 2, i * 2 + 2), radix: 16),
    ];
    final b64 = base64Encode(part3).replaceAll(RegExp(r'[/+=]'), '');
    return 'zzc${pick(part1Indexes)}$b64${pick(part2Indexes)}'
        .toLowerCase();
  }

  static Future<LxSearchResult> _searchTx(String keyword,
      {int page = 1, int pageSize = 20}) async {
    LxSearchResult? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      final result =
          await _searchTxMusics(keyword, page: page, pageSize: pageSize);
      if (result.error == null) return result;
      lastError = result;
    }
    // 主接口三次都失败：smartbox 兜底（仅第一页，联想
    // 接口无分页）。
    if (page > 1) return lastError!;
    final fallback = await _searchTxSmartbox(keyword);
    if (fallback.error == null && fallback.songs.isNotEmpty) {
      return fallback;
    }
    return lastError!;
  }

  static Future<LxSearchResult> _searchTxMusics(String keyword,
      {int page = 1, int pageSize = 20}) async {
    final sw = Stopwatch()..start();
    final searchId =
        '${_txHex(32)}${_txRandom.nextInt(100000).toString().padLeft(5, '0')}';
    final payload = <String, dynamic>{
      'comm': <String, dynamic>{
        '_channelid': '0',
        '_os_version': '6.2.9200-2',
        'ct': '19',
        'cv': '2151',
        'guid': _txHex(32),
        'patch': '118',
        'psrf_access_token_expiresAt': 0,
        'psrf_qqaccess_token': '',
        'psrf_qqopenid': '',
        'psrf_qqunionid': '',
        'tmeAppID': 'qqmusic',
        'tmeLoginType': 0,
        'uin': '0',
        'wid': '7223299733393904640',
      },
      'music.search.SearchCgiService': <String, dynamic>{
        'module': 'music.search.SearchCgiService',
        'method': 'DoSearchForQQMusicDesktop',
        'param': <String, dynamic>{
          'grp': 1,
          'num_per_page': pageSize,
          'page_num': page,
          'query': keyword,
          'remoteplace': 'txt.newclient.top',
          'search_type': 0,
          'searchid': searchId,
        },
      },
    };
    final body = jsonEncode(payload);
    try {
      final resp = await http
          .post(
            Uri.parse(
              'https://u.y.qq.com/cgi-bin/musics.fcg?sign=${_txSign(body)}',
            ),
            headers: const {
              'User-Agent': 'QQMusic 14090508(android 12)',
              'Content-Type': 'application/json',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        _logSearch('tx', sw, resp.statusCode, -1, api: 'musics');
        return LxSearchResult(
          songs: const <LxSong>[],
          error: 'QQ 音乐搜索接口异常（HTTP ${resp.statusCode}），请稍后重试',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      final root = (decoded as Map?)?.cast<String, dynamic>();
      final req = ((root?['music.search.SearchCgiService'] ?? root?['req'])
              as Map?)
          ?.cast<String, dynamic>();
      final reqCode = (req?['code'] as num?)?.toInt() ?? -1;
      final data = (req?['data'] as Map?)?.cast<String, dynamic>();
      final list =
          ((data?['body'] as Map?)?['song'] as Map?)?['list'];
      if (reqCode != 0 || list is! List) {
        _logSearch('tx', sw, resp.statusCode, -1, api: 'musics');
        return const LxSearchResult(
          songs: <LxSong>[],
          error: 'QQ 音乐搜索接口返回异常，请稍后重试',
        );
      }
      final songs = <LxSong>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final song = _parseTxSong(raw.cast<String, dynamic>());
        if (song != null) songs.add(song);
      }
      if (songs.isEmpty) {
        // 空列表但 estimate_sum>0 是风控形态（有结果被吞），
        // 按接口异常处理触发重试/兜底；estimate_sum 0 才是
        // 真无结果。
        final estimate =
            (((data?['meta'] as Map?)?['estimate_sum']) as num?)
                    ?.toInt() ??
                0;
        if (estimate > 0) {
          _logSearch('tx', sw, resp.statusCode, -1, api: 'musics');
          return const LxSearchResult(
            songs: <LxSong>[],
            error: 'QQ 音乐搜索接口返回异常，请稍后重试',
          );
        }
      }
      _logSearch('tx', sw, resp.statusCode, songs.length, api: 'musics');
      return LxSearchResult(songs: songs);
    } on TimeoutException {
      _logSearch('tx', sw, 0, -1, api: 'musics');
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索超时，请检查网络后重试',
      );
    } catch (_) {
      _logSearch('tx', sw, 0, -1, api: 'musics');
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索失败（网络或接口异常），请稍后重试',
      );
    }
  }

  /// smartbox 联想兜底：只有 mid/id/name/singer，条数少；
  /// 音质档接口未给，按 128k/320k 声明（脚本解析失败会
  /// 自动降档），专辑/时长留空不编造。
  static Future<LxSearchResult> _searchTxSmartbox(String keyword) async {
    final sw = Stopwatch()..start();
    final uri = Uri.https(
      'c.y.qq.com',
      '/splcloud/fcgi-bin/smartbox_new.fcg',
      {
        'key': keyword,
        'format': 'json',
        'g_tk': '5381',
        'loginUin': '0',
        'hostUin': '0',
        'inCharset': 'utf8',
        'outCharset': 'utf-8',
        'notice': '0',
        'platform': 'yqq',
        'needNewCode': '0',
      },
    );
    try {
      final resp = await http.get(uri, headers: const {
        'User-Agent': _desktopUa,
        'Referer': 'https://y.qq.com/',
      }).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        _logSearch('tx', sw, resp.statusCode, -1, api: 'smartbox');
        return const LxSearchResult(
          songs: <LxSong>[],
          error: 'QQ 音乐搜索接口异常，请稍后重试',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      final list =
          (((decoded as Map?)?['data'] as Map?)?['song'] as Map?)
              ?['itemlist'];
      if (list is! List) {
        _logSearch('tx', sw, resp.statusCode, -1, api: 'smartbox');
        return const LxSearchResult(
          songs: <LxSong>[],
          error: 'QQ 音乐搜索接口返回异常，请稍后重试',
        );
      }
      final songs = <LxSong>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final songmid = (m['mid'] ?? '').toString();
        final name = (m['name'] ?? '').toString();
        if (songmid.isEmpty || name.isEmpty) continue;
        final singer = (m['singer'] ?? '').toString();
        const types = <String>['128k', '320k'];
        songs.add(LxSong(
          source: 'tx',
          name: name,
          singer: singer,
          albumName: '',
          albumId: '',
          durationSec: 0,
          songmid: songmid,
          imgUrl: '',
          types: types,
          musicInfo: <String, dynamic>{
            'songmid': songmid,
            'name': name,
            'singer': singer,
            'albumName': '',
            'albumId': '',
            'interval': 0,
            'img': '',
            'types': types,
            'meta': <String, dynamic>{
              'songId': int.tryParse((m['id'] ?? '').toString()) ?? 0,
              'albumMid': '',
              'strMediaMid': songmid,
            },
          },
        ));
      }
      _logSearch('tx', sw, resp.statusCode, songs.length, api: 'smartbox');
      return LxSearchResult(songs: songs);
    } on TimeoutException {
      _logSearch('tx', sw, 0, -1, api: 'smartbox');
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索超时，请检查网络后重试',
      );
    } catch (_) {
      _logSearch('tx', sw, 0, -1, api: 'smartbox');
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索失败（网络或接口异常），请稍后重试',
      );
    }
  }

  static LxSong? _parseTxSong(Map<String, dynamic> m) {
    final songmid = (m['mid'] ?? '').toString();
    final name = (m['title'] ?? m['name'] ?? '').toString();
    if (songmid.isEmpty || name.isEmpty) return null;
    final file = (m['file'] as Map?)?.cast<String, dynamic>();
    final mediaMid = (file?['media_mid'] ?? '').toString();
    if (mediaMid.isEmpty) return null;
    final singers = <String>[];
    final singerList = m['singer'];
    if (singerList is List) {
      for (final s in singerList) {
        if (s is Map) {
          final n = (s['name'] ?? '').toString();
          if (n.isNotEmpty) singers.add(n);
        }
      }
    }
    final album = (m['album'] as Map?)?.cast<String, dynamic>();
    final albumMid = (album?['mid'] ?? '').toString();
    final albumName = (album?['name'] ?? '').toString();
    final interval = (m['interval'] as num?)?.toInt() ?? 0;
    // 音质档按文件大小字段 >0 推导（接口真实数据，不猜）。
    int sizeOf(String key) => (file?[key] as num?)?.toInt() ?? 0;
    final types = <String>[];
    if (sizeOf('size_128mp3') > 0) types.add('128k');
    if (sizeOf('size_192aac') > 0 || sizeOf('size_192ogg') > 0) {
      types.add('192k');
    }
    if (sizeOf('size_320mp3') > 0) types.add('320k');
    if (sizeOf('size_flac') > 0) types.add('flac');
    if (sizeOf('size_hires') > 0) types.add('flac24bit');
    if (types.isEmpty) types.add('128k');
    final img = albumMid.isEmpty
        ? ''
        : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg';
    final singer = singers.join(' / ');
    return LxSong(
      source: 'tx',
      name: name,
      singer: singer,
      albumName: albumName,
      albumId: albumMid,
      durationSec: interval,
      songmid: songmid,
      imgUrl: img,
      types: types,
      musicInfo: <String, dynamic>{
        'songmid': songmid,
        'name': name,
        'singer': singer,
        'albumName': albumName,
        'albumId': albumMid,
        'interval': interval,
        'img': img,
        'types': types,
        'meta': <String, dynamic>{
          'songId': (m['id'] as num?)?.toInt() ?? 0,
          'albumMid': albumMid,
          'strMediaMid': mediaMid,
        },
      },
    );
  }

  // ---------------- 网易云 ----------------

  static Future<LxSearchResult> _searchWy(String keyword,
      {int page = 1, int pageSize = 20}) async {
    // 境外出口可能被挡（未实测、真机待验）：超时 10s、
    // 失败重试 1 次，仍失败如实报接口异常/超时。
    LxSearchResult? last;
    for (var attempt = 0; attempt < 2; attempt++) {
      last = await _searchWyOnce(keyword, page: page, pageSize: pageSize);
      if (last.error == null) return last;
    }
    return last!;
  }

  static Future<LxSearchResult> _searchWyOnce(String keyword,
      {int page = 1, int pageSize = 20}) async {
    final sw = Stopwatch()..start();
    try {
      final resp = await http.post(
        Uri.parse('https://music.163.com/api/cloudsearch/pc'),
        headers: const {
          'User-Agent': _desktopUa,
          'Referer': 'https://music.163.com/',
          // 非登录形态标记（os/appver），不带账号 cookie。
          'Cookie': 'os=pc; appver=2.9.7',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: <String, String>{
          's': keyword,
          'type': '1',
          'offset': '${(page - 1) * pageSize}',
          'limit': '$pageSize',
          'total': 'true',
        },
      ).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        _logSearch('wy', sw, resp.statusCode, -1);
        return LxSearchResult(
          songs: const <LxSong>[],
          error: '网易云搜索接口异常（HTTP ${resp.statusCode}），请稍后重试',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      final list = ((decoded as Map?)?['result'] as Map?)?['songs'];
      if (list is! List) {
        _logSearch('wy', sw, resp.statusCode, -1);
        return const LxSearchResult(
          songs: <LxSong>[],
          error: '网易云搜索接口返回异常，请稍后重试',
        );
      }
      final songs = <LxSong>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final song = _parseWySong(raw.cast<String, dynamic>());
        if (song != null) songs.add(song);
      }
      _logSearch('wy', sw, resp.statusCode, songs.length);
      return LxSearchResult(songs: songs);
    } on TimeoutException {
      _logSearch('wy', sw, 0, -1);
      return const LxSearchResult(
        songs: <LxSong>[],
        error: '网易云搜索超时，请检查网络后重试',
      );
    } catch (_) {
      _logSearch('wy', sw, 0, -1);
      return const LxSearchResult(
        songs: <LxSong>[],
        error: '网易云搜索失败（网络或接口异常），请稍后重试',
      );
    }
  }

  static LxSong? _parseWySong(Map<String, dynamic> m) {
    final id = m['id'];
    final name = (m['name'] ?? '').toString();
    if (id == null || name.isEmpty) return null;
    final privilege = (m['privilege'] as Map?)?.cast<String, dynamic>();
    // st<0 = 无版权/下架，过滤不展示（点了也取不到链）。
    final st = (privilege?['st'] as num?)?.toInt() ?? 0;
    if (st < 0) return null;
    final singers = <String>[];
    final arList = m['ar'] ?? m['artists'];
    if (arList is List) {
      for (final s in arList) {
        if (s is Map) {
          final n = (s['name'] ?? '').toString();
          if (n.isNotEmpty) singers.add(n);
        }
      }
    }
    final album = ((m['al'] ?? m['album']) as Map?)?.cast<String, dynamic>(); // R153 歌手热门接口用 album/artists 形态
    final albumName = (album?['name'] ?? '').toString();
    final albumId = (album?['id'] ?? '').toString();
    final img = (album?['picUrl'] ?? album?['blurPicUrl'] ?? m['picUrl'] ?? '').toString();
    final durationSec = ((((m['dt'] ?? m['duration']) as num?)?.toInt() ?? 0) / 1000).round();
    // 音质档：l→128k、h→320k、sq→flac、hr→flac24bit；
    // 都没有时按 privilege 的最高码率等级映射兜底。
    final types = <String>[];
    if (m['l'] is Map) types.add('128k');
    if (m['h'] is Map) types.add('320k');
    if (m['sq'] is Map) types.add('flac');
    if (m['hr'] is Map) types.add('flac24bit');
    if (types.isEmpty) {
      final level = (privilege?['playMaxBrLevel'] ??
              privilege?['maxBrLevel'] ??
              '')
          .toString();
      switch (level) {
        case 'hires':
          types.addAll(const ['128k', '320k', 'flac', 'flac24bit']);
          break;
        case 'lossless':
          types.addAll(const ['128k', '320k', 'flac']);
          break;
        case 'exhigh':
          types.addAll(const ['128k', '320k']);
          break;
        default:
          types.add('128k');
      }
    }
    final singer = singers.join(' / ');
    final songmid = id.toString();
    return LxSong(
      source: 'wy',
      name: name,
      singer: singer,
      albumName: albumName,
      albumId: albumId,
      durationSec: durationSec,
      songmid: songmid,
      imgUrl: img,
      types: types,
      musicInfo: <String, dynamic>{
        'songmid': songmid,
        'name': name,
        'singer': singer,
        'albumName': albumName,
        'albumId': albumId,
        'interval': durationSec,
        'img': img,
        'types': types,
        'meta': <String, dynamic>{'songId': id},
      },
    );
  }

  // ---------------- R137 音乐区共用解析 ----------------

  /// 网易云歌曲 map → LxSong（歌单/排行/歌手详情与
  /// 搜索同形态；privilege 需调用方合并进 map）。
  static LxSong? parseWySongMap(Map<String, dynamic> m) =>
      _parseWySong(m);

  /// QQ 歌曲 map（musics.fcg 搜索形态）→ LxSong。
  static LxSong? parseTxSongMap(Map<String, dynamic> m) =>
      _parseTxSong(m);

  /// QQ 旧版接口歌曲 map（排行/歌单详情的
  /// songname/songmid/strMediaMid/size128… 形态）→
  /// LxSong。音质档按 size 字段 >0 推导，不猜。
  static LxSong? parseTxLegacySong(Map<String, dynamic> m) {
    final songmid = (m['songmid'] ?? '').toString();
    final name = (m['songname'] ?? m['name'] ?? '').toString();
    final mediaMid =
        (m['strMediaMid'] ?? m['media_mid'] ?? '').toString();
    if (songmid.isEmpty || name.isEmpty || mediaMid.isEmpty) {
      return null;
    }
    final singers = <String>[];
    final singerList = m['singer'];
    if (singerList is List) {
      for (final s in singerList) {
        if (s is Map) {
          final n = (s['name'] ?? '').toString();
          if (n.isNotEmpty) singers.add(n);
        }
      }
    }
    final albumMid = (m['albummid'] ?? '').toString();
    final albumName = (m['albumname'] ?? '').toString();
    final interval = (m['interval'] as num?)?.toInt() ?? 0;
    int sizeOf(String key) => (m[key] as num?)?.toInt() ?? 0;
    final types = <String>[];
    if (sizeOf('size128') > 0) types.add('128k');
    if (sizeOf('size320') > 0) types.add('320k');
    if (sizeOf('sizeflac') > 0) types.add('flac');
    if (sizeOf('sizeape') > 0 && !types.contains('flac')) {
      types.add('flac');
    }
    if (types.isEmpty) types.add('128k');
    final img = albumMid.isEmpty
        ? ''
        : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg';
    final singer = singers.join(' / ');
    return LxSong(
      source: 'tx',
      name: name,
      singer: singer,
      albumName: albumName,
      albumId: albumMid,
      durationSec: interval,
      songmid: songmid,
      imgUrl: img,
      types: types,
      musicInfo: <String, dynamic>{
        'songmid': songmid,
        'name': name,
        'singer': singer,
        'albumName': albumName,
        'albumId': albumMid,
        'interval': interval,
        'img': img,
        'types': types,
        'meta': <String, dynamic>{
          'songId': (m['songid'] as num?)?.toInt() ?? 0,
          'albumMid': albumMid,
          'strMediaMid': mediaMid,
        },
      },
    );
  }

  /// QQ musics.fcg 搜索（search_type：0 歌曲 / 1 歌手 /
  /// 3 歌单，R137 实测三类均返回）。成功返回 body map，
  /// 失败返回 null（调用方报诚实错误+重试）。
  static Future<Map<String, dynamic>?> txMusicsSearchBody(
    int searchType,
    String keyword, {
    int numPerPage = 20,
  }) async {
    final searchId =
        '${_txHex(32)}${_txRandom.nextInt(100000).toString().padLeft(5, '0')}';
    final payload = <String, dynamic>{
      'comm': <String, dynamic>{
        '_channelid': '0',
        '_os_version': '6.2.9200-2',
        'ct': '19',
        'cv': '2151',
        'guid': _txHex(32),
        'patch': '118',
        'psrf_access_token_expiresAt': 0,
        'psrf_qqaccess_token': '',
        'psrf_qqopenid': '',
        'psrf_qqunionid': '',
        'tmeAppID': 'qqmusic',
        'tmeLoginType': 0,
        'uin': '0',
        'wid': '7223299733393904640',
      },
      'music.search.SearchCgiService': <String, dynamic>{
        'module': 'music.search.SearchCgiService',
        'method': 'DoSearchForQQMusicDesktop',
        'param': <String, dynamic>{
          'grp': 1,
          'num_per_page': numPerPage,
          'page_num': 1,
          'query': keyword,
          'remoteplace': 'txt.newclient.top',
          'search_type': searchType,
          'searchid': searchId,
        },
      },
    };
    final body = jsonEncode(payload);
    try {
      final resp = await http
          .post(
            Uri.parse(
              'https://u.y.qq.com/cgi-bin/musics.fcg?sign=${_txSign(body)}',
            ),
            headers: const {
              'User-Agent': 'QQMusic 14090508(android 12)',
              'Content-Type': 'application/json',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      final root = (decoded as Map?)?.cast<String, dynamic>();
      final req =
          ((root?['music.search.SearchCgiService'] ?? root?['req'])
                  as Map?)
              ?.cast<String, dynamic>();
      if (((req?['code'] as num?)?.toInt() ?? -1) != 0) {
        return null;
      }
      final data = (req?['data'] as Map?)?.cast<String, dynamic>();
      return (data?['body'] as Map?)?.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  /// 日志只记平台/状态码/条数/耗时，不记关键词与歌曲信息。
  static void _logSearch(
    String source,
    Stopwatch sw,
    int status,
    int count, {
    String api = '',
  }) {
    AppLogger.instance.info(
      '[stage=lx-search] source=$source status=$status count=$count '
      '${api.isEmpty ? '' : 'api=$api '}ms=${sw.elapsedMilliseconds}',
      screen: '音乐',
      operation: 'lx-search',
    );
  }
}
