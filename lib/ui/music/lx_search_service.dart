import 'dart:async';
import 'dart:convert';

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

  static Future<LxSearchResult> search(String source, String keyword) {
    final kw = keyword.trim();
    if (kw.isEmpty) {
      return Future<LxSearchResult>.value(
        const LxSearchResult(songs: <LxSong>[]),
      );
    }
    return source == 'tx' ? _searchTx(kw) : _searchWy(kw);
  }

  // ---------------- QQ 音乐 ----------------

  static Future<LxSearchResult> _searchTx(String keyword) async {
    final sw = Stopwatch()..start();
    final uri = Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
      'format': 'json',
      'n': '20',
      'p': '1',
      'w': keyword,
      'cr': '1',
      'g_tk': '5381',
    });
    try {
      final resp = await http.get(uri, headers: const {
        'User-Agent': _desktopUa,
        'Referer': 'https://y.qq.com/',
      }).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        _logSearch('tx', sw, resp.statusCode, -1);
        return LxSearchResult(
          songs: const <LxSong>[],
          error: 'QQ 音乐搜索接口异常（HTTP ${resp.statusCode}），请稍后重试',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      final list = (((decoded as Map?)?['data'] as Map?)?['song']
          as Map?)?['list'];
      if (list is! List) {
        _logSearch('tx', sw, resp.statusCode, -1);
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
      _logSearch('tx', sw, resp.statusCode, songs.length);
      return LxSearchResult(songs: songs);
    } on TimeoutException {
      _logSearch('tx', sw, 0, -1);
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索超时，请检查网络后重试',
      );
    } catch (_) {
      _logSearch('tx', sw, 0, -1);
      return const LxSearchResult(
        songs: <LxSong>[],
        error: 'QQ 音乐搜索失败（网络或接口异常），请稍后重试',
      );
    }
  }

  static LxSong? _parseTxSong(Map<String, dynamic> m) {
    final songmid = (m['songmid'] ?? '').toString();
    final name = (m['songname'] ?? '').toString();
    if (songmid.isEmpty || name.isEmpty) return null;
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
    final interval = (m['interval'] as num?)?.toInt() ?? 0;
    // 音质档按文件大小字段 >0 推导（接口真实数据，不猜）。
    final types = <String>[];
    if (((m['size128'] as num?)?.toInt() ?? 0) > 0) types.add('128k');
    if (((m['size192'] as num?)?.toInt() ?? 0) > 0) types.add('192k');
    if (((m['size320'] as num?)?.toInt() ?? 0) > 0) types.add('320k');
    if (((m['sizeflac'] as num?)?.toInt() ?? 0) > 0) types.add('flac');
    if (((m['sizehires'] as num?)?.toInt() ?? 0) > 0) types.add('flac24bit');
    if (types.isEmpty) types.add('128k');
    final img = albumMid.isEmpty
        ? ''
        : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg';
    final singer = singers.join(' / ');
    final albumName = (m['albumname'] ?? '').toString();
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
          'strMediaMid': (m['strMediaMid'] ?? '').toString(),
        },
      },
    );
  }

  // ---------------- 网易云 ----------------

  static Future<LxSearchResult> _searchWy(String keyword) async {
    // 境外出口可能被挡（未实测、真机待验）：超时 10s、
    // 失败重试 1 次，仍失败如实报接口异常/超时。
    LxSearchResult? last;
    for (var attempt = 0; attempt < 2; attempt++) {
      last = await _searchWyOnce(keyword);
      if (last.error == null) return last;
    }
    return last!;
  }

  static Future<LxSearchResult> _searchWyOnce(String keyword) async {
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
          'offset': '0',
          'limit': '20',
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
    final arList = m['ar'];
    if (arList is List) {
      for (final s in arList) {
        if (s is Map) {
          final n = (s['name'] ?? '').toString();
          if (n.isNotEmpty) singers.add(n);
        }
      }
    }
    final album = (m['al'] as Map?)?.cast<String, dynamic>();
    final albumName = (album?['name'] ?? '').toString();
    final albumId = (album?['id'] ?? '').toString();
    final img = (album?['picUrl'] ?? '').toString();
    final durationSec = (((m['dt'] as num?)?.toInt() ?? 0) / 1000).round();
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

  /// 日志只记平台/状态码/条数/耗时，不记关键词与歌曲信息。
  static void _logSearch(String source, Stopwatch sw, int status, int count) {
    AppLogger.instance.info(
      '[stage=lx-search] source=$source status=$status count=$count '
      'ms=${sw.elapsedMilliseconds}',
      screen: '音乐',
      operation: 'lx-search',
    );
  }
}
