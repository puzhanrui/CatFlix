import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/logging/app_logger.dart';
import 'lx_search_service.dart';

/// R137：音乐区目录数据（推荐歌单/排行/歌单广场/歌手/
/// 热门/歌词）。洛雪脚本只解析播放直链，目录数据接
/// QQ/网易云公开 Web 接口（2026-12-25 逐个实测可用），
/// 不带账号 cookie。接口给不了的数字（播放量等）留
/// null 不造假；失败返回 error 文案，界面诚实空状态+
/// 重试。日志只记平台/条数/错误类型。
class MusicPlaylist {
  const MusicPlaylist({
    required this.platform,
    required this.id,
    required this.name,
    required this.coverUrl,
    this.playCount,
    this.songCount,
  });

  final String platform; // 'wy' / 'tx'
  final String id;
  final String name;
  final String coverUrl;
  final int? playCount;
  final int? songCount;
}

class MusicArtist {
  const MusicArtist({
    required this.platform,
    required this.id,
    required this.name,
    required this.picUrl,
  });

  final String platform;
  final String id; // wy 数字 id / tx singerMID
  final String name;
  final String picUrl;
}

class MusicRankChart {
  const MusicRankChart({
    required this.platform,
    required this.id,
    required this.name,
    required this.coverUrl,
    this.playCount,
  });

  final String platform;
  final String id; // wy 歌单 id / tx topid
  final String name;
  final String coverUrl;
  final int? playCount;
}

class CatalogResult<T> {
  const CatalogResult({required this.items, this.error});

  final List<T> items;
  final String? error;
}

class LyricLine {
  const LyricLine({required this.timeSec, required this.text});

  final double timeSec;
  final String text;
}

class MusicCatalogService {
  MusicCatalogService._();

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  static const Map<String, String> _wyHeaders = {
    'User-Agent': _ua,
    'Referer': 'https://music.163.com/',
    'Cookie': 'os=pc; appver=2.9.7',
  };

  static const Map<String, String> _txHeaders = {
    'User-Agent': _ua,
    'Referer': 'https://y.qq.com/',
  };

  static Future<Map<String, dynamic>?> _getJson(
    String url,
    Map<String, String> headers,
  ) async {
    try {
      final resp = await http
          .get(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      return (decoded as Map?)?.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  static void _log(String stage, String platform, int count) {
    AppLogger.instance.info(
      '[stage=$stage] platform=$platform count=$count',
      screen: '音乐',
      operation: stage,
    );
  }

  static int? _toInt(Object? v) =>
      v is num ? v.toInt() : int.tryParse('${v ?? ''}');

  static String _err(String platform, String what) =>
      '${platform == 'wy' ? '网易云' : 'QQ 音乐'}$what加载失败，请稍后重试';

  // ---------------- 推荐歌单 ----------------

  static Future<CatalogResult<MusicPlaylist>> recommendPlaylists(
    String platform, {
    int limit = 12,
  }) async {
    if (platform == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg'
        '?categoryId=10000000&sortId=5&sin=0&ein=${limit - 1}'
        '&format=json&inCharset=utf8&outCharset=utf-8',
        _txHeaders,
      );
      final list = ((root?['data'] as Map?)?['list'] as List?) ??
          const [];
      final items = <MusicPlaylist>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final id = (m['dissid'] ?? '').toString();
        final name = (m['dissname'] ?? '').toString();
        if (id.isEmpty || name.isEmpty) continue;
        items.add(MusicPlaylist(
          platform: 'tx',
          id: id,
          name: name,
          coverUrl: (m['imgurl'] ?? '').toString(),
          playCount: _toInt(m['listennum']),
        ));
      }
      _log('music-playlist', platform, items.length);
      return CatalogResult(
        items: items,
        error: items.isEmpty ? _err(platform, '推荐歌单') : null,
      );
    }
    final root = await _getJson(
      'https://music.163.com/api/personalized/playlist?limit=$limit',
      _wyHeaders,
    );
    final list = (root?['result'] as List?) ?? const [];
    final items = <MusicPlaylist>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final id = (m['id'] ?? '').toString();
      final name = (m['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty) continue;
      items.add(MusicPlaylist(
        platform: 'wy',
        id: id,
        name: name,
        coverUrl: (m['picUrl'] ?? '').toString(),
        playCount: _toInt(m['playCount']),
        songCount: _toInt(m['trackCount']),
      ));
    }
    _log('music-playlist', platform, items.length);
    return CatalogResult(
      items: items,
      error: items.isEmpty ? _err(platform, '推荐歌单') : null,
    );
  }

  // ---------------- 歌单歌曲 ----------------

  static Future<CatalogResult<LxSong>> playlistSongs(
    MusicPlaylist playlist,
  ) async {
    if (playlist.platform == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg'
        '?disstid=${playlist.id}&type=1&json=1&utf8=1&onlysong=0'
        '&format=json',
        _txHeaders,
      );
      final cdlist = (root?['cdlist'] as List?) ?? const [];
      final songs = <LxSong>[];
      if (cdlist.isNotEmpty && cdlist.first is Map) {
        final list =
            ((cdlist.first as Map)['songlist'] as List?) ?? const [];
        for (final raw in list) {
          if (raw is! Map) continue;
          final song = LxSearchService.parseTxLegacySong(
              raw.cast<String, dynamic>());
          if (song != null) songs.add(song);
        }
      }
      _log('music-playlist-songs', 'tx', songs.length);
      return CatalogResult(
        items: songs,
        error: songs.isEmpty ? _err('tx', '歌单歌曲') : null,
      );
    }
    return _wyPlaylistSongs(playlist.id);
  }

  static Future<CatalogResult<LxSong>> _wyPlaylistSongs(
    String playlistId,
  ) async {
    final root = await _getJson(
      'https://music.163.com/api/v6/playlist/detail?id=$playlistId',
      _wyHeaders,
    );
    final playlist = (root?['playlist'] as Map?)
        ?.cast<String, dynamic>();
    final tracks = (playlist?['tracks'] as List?) ?? const [];
    final privileges = (root?['privileges'] as List?) ?? const [];
    final privById = <String, Map<String, dynamic>>{};
    for (final raw in privileges) {
      if (raw is Map) {
        final m = raw.cast<String, dynamic>();
        privById[(m['id'] ?? '').toString()] = m;
      }
    }
    final songs = <LxSong>[];
    for (final raw in tracks) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.of(
          raw.cast<String, dynamic>());
      final priv = privById[(m['id'] ?? '').toString()];
      if (priv != null) m['privilege'] = priv;
      final song = LxSearchService.parseWySongMap(m);
      if (song != null) songs.add(song);
    }
    _log('music-playlist-songs', 'wy', songs.length);
    return CatalogResult(
      items: songs,
      error: songs.isEmpty ? _err('wy', '歌单歌曲') : null,
    );
  }

  // ---------------- 热门歌曲 ----------------

  /// 热门 = 平台热歌榜前 N（wy 热歌榜 3778678 /
  /// tx 流行指数榜 topid 4），真实榜单数据。
  static Future<CatalogResult<LxSong>> hotSongs(
    String platform, {
    int limit = 30,
  }) async {
    if (platform == 'tx') {
      final result = await rankSongs(
        const MusicRankChart(
          platform: 'tx',
          id: '4',
          name: '流行指数榜',
          coverUrl: '',
        ),
        limit: limit,
      );
      _log('music-hot', platform, result.items.length);
      return result;
    }
    final result = await _wyPlaylistSongs('3778678');
    final items = result.items.take(limit).toList();
    _log('music-hot', platform, items.length);
    return CatalogResult(items: items, error: result.error);
  }

  // ---------------- 排行 ----------------

  static Future<CatalogResult<MusicRankChart>> rankCharts(
    String platform,
  ) async {
    if (platform == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg'
        '?format=json&inCharset=utf8&outCharset=utf-8&notice=0'
        '&platform=h5&needNewCode=1',
        _txHeaders,
      );
      final list =
          ((root?['data'] as Map?)?['topList'] as List?) ?? const [];
      final items = <MusicRankChart>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final id = (m['id'] ?? '').toString();
        final name =
            (m['topTitle'] ?? m['title'] ?? '').toString();
        if (id.isEmpty || name.isEmpty) continue;
        items.add(MusicRankChart(
          platform: 'tx',
          id: id,
          name: name,
          coverUrl: (m['picUrl'] ?? '').toString(),
          playCount: _toInt(m['listenCount']),
        ));
      }
      _log('music-rank', platform, items.length);
      return CatalogResult(
        items: items,
        error: items.isEmpty ? _err(platform, '排行榜') : null,
      );
    }
    final root = await _getJson(
      'https://music.163.com/api/toplist',
      _wyHeaders,
    );
    final list = (root?['list'] as List?) ?? const [];
    final items = <MusicRankChart>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final id = (m['id'] ?? '').toString();
      final name = (m['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty) continue;
      items.add(MusicRankChart(
        platform: 'wy',
        id: id,
        name: name,
        coverUrl: (m['coverImgUrl'] ?? '').toString(),
        playCount: _toInt(m['playCount']),
      ));
    }
    _log('music-rank', platform, items.length);
    return CatalogResult(
      items: items,
      error: items.isEmpty ? _err(platform, '排行榜') : null,
    );
  }

  static Future<CatalogResult<LxSong>> rankSongs(
    MusicRankChart chart, {
    int limit = 50,
  }) async {
    if (chart.platform == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg'
        '?topid=${chart.id}&type=top&song_begin=0'
        '&song_num=$limit&format=json',
        _txHeaders,
      );
      final list = (root?['songlist'] as List?) ?? const [];
      final songs = <LxSong>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final data = ((raw as Map)['data'] as Map?)
            ?.cast<String, dynamic>();
        if (data == null) continue;
        final song = LxSearchService.parseTxLegacySong(data);
        if (song != null) songs.add(song);
      }
      _log('music-rank-songs', 'tx', songs.length);
      return CatalogResult(
        items: songs,
        error: songs.isEmpty ? _err('tx', '榜单歌曲') : null,
      );
    }
    final result = await _wyPlaylistSongs(chart.id);
    return CatalogResult(
      items: result.items.take(limit).toList(),
      error: result.error,
    );
  }

  // ---------------- 歌手 ----------------

  static Future<CatalogResult<MusicArtist>> hotArtists(
    String platform, {
    int limit = 30,
  }) async {
    if (platform == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/v8/fcg-bin/v8.fcg?channel=singer'
        '&page=list&key=all_all_all&pagesize=$limit&pagenum=1'
        '&format=json',
        _txHeaders,
      );
      final list =
          ((root?['data'] as Map?)?['list'] as List?) ?? const [];
      final items = <MusicArtist>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final mid = (m['Fsinger_mid'] ?? '').toString();
        final name = (m['Fsinger_name'] ?? '').toString();
        if (mid.isEmpty || name.isEmpty) continue;
        items.add(MusicArtist(
          platform: 'tx',
          id: mid,
          name: name,
          picUrl:
              'https://y.gtimg.cn/music/photo_new/T001R300x300M000$mid.jpg',
        ));
      }
      _log('music-artist', platform, items.length);
      return CatalogResult(
        items: items,
        error: items.isEmpty ? _err(platform, '歌手') : null,
      );
    }
    final root = await _getJson(
      'https://music.163.com/api/artist/top?offset=0&limit=$limit',
      _wyHeaders,
    );
    final list = (root?['artists'] as List?) ?? const [];
    final items = <MusicArtist>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final id = (m['id'] ?? '').toString();
      final name = (m['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty) continue;
      items.add(MusicArtist(
        platform: 'wy',
        id: id,
        name: name,
        picUrl: (m['picUrl'] ?? m['img1v1Url'] ?? '').toString(),
      ));
    }
    _log('music-artist', platform, items.length);
    return CatalogResult(
      items: items,
      error: items.isEmpty ? _err(platform, '歌手') : null,
    );
  }

  /// R145：歌手全部歌曲自动分页拉全（每页 50，最多
  /// 12 页 600 首），按 songmid 去重，只留歌手名匹配
  /// 的歌（搜索兜底会混入别人）。网易云先热门再搜索
  /// 分页补全；QQ 用搜索分页。拉到一半失败返回已拉
  /// 到的部分，不整页报错。
  static Future<CatalogResult<LxSong>> artistSongs(
    MusicArtist artist,
  ) async {
    final songs = <LxSong>[];
    final seen = <String>{};
    void addAll(Iterable<LxSong> list, {bool filter = true}) {
      for (final song in list) {
        if (filter && !song.singer.contains(artist.name)) {
          continue;
        }
        if (seen.add(song.songmid)) {
          songs.add(song);
        } else if (song.imgUrl.isNotEmpty) {
          // R153 热门先入无封面时，用搜索结果封面补齐
          final i = songs.indexWhere((e) => e.songmid == song.songmid);
          if (i >= 0 && songs[i].imgUrl.isEmpty) songs[i] = song;
        }
      }
    }

    String? error;
    if (artist.platform == 'wy') {
      final root = await _getJson(
        'https://music.163.com/api/artist/${artist.id}',
        _wyHeaders,
      );
      final list = (root?['hotSongs'] as List?) ?? const [];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.of(
            raw.cast<String, dynamic>());
        final song = LxSearchService.parseWySongMap(m);
        if (song != null) addAll([song], filter: false);
      }
    }
    const pageSize = 50;
    for (var page = 1; page <= 12; page++) {
      final result = await LxSearchService.search(
        artist.platform,
        artist.name,
        page: page,
        pageSize: pageSize,
      );
      if (result.error != null) {
        error = result.error;
        break;
      }
      final before = songs.length;
      addAll(result.songs);
      if (result.songs.length < pageSize) break;
      if (songs.length == before) break;
    }
    if (artist.picUrl.isNotEmpty) {
      for (var i = 0; i < songs.length; i++) {
        if (songs[i].imgUrl.isEmpty) {
          final e = songs[i];
          songs[i] = LxSong(source: e.source, name: e.name, singer: e.singer,
            albumName: e.albumName, albumId: e.albumId, durationSec: e.durationSec,
            songmid: e.songmid, imgUrl: artist.picUrl, types: e.types,
            musicInfo: {...e.musicInfo, 'img': artist.picUrl});
        }
      }
    }
    _log('music-artist-songs', artist.platform, songs.length);
    return CatalogResult(
      items: songs,
      error: songs.isEmpty
          ? (error ?? _err(artist.platform, '歌手歌曲'))
          : null,
    );
  }

  // ---------------- 搜索歌单/歌手 ----------------

  static Future<CatalogResult<MusicPlaylist>> searchPlaylists(
    String platform,
    String keyword,
  ) async {
    if (platform == 'tx') {
      final body =
          await LxSearchService.txMusicsSearchBody(3, keyword);
      final list =
          ((body?['songlist'] as Map?)?['list'] as List?) ??
              const [];
      final items = <MusicPlaylist>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final id =
            (m['dissid'] ?? m['docid'] ?? '').toString();
        final name = (m['dissname'] ?? m['name'] ?? '')
            .toString()
            .replaceAll(RegExp(r'</?em>'), '');
        if (id.isEmpty || name.isEmpty) continue;
        items.add(MusicPlaylist(
          platform: 'tx',
          id: id,
          name: name,
          coverUrl: (m['imgurl'] ?? m['pic'] ?? '').toString(),
          playCount: _toInt(m['listennum']),
          songCount: _toInt(m['songnum']),
        ));
      }
      _log('music-search-playlist', platform, items.length);
      return CatalogResult(
        items: items,
        error: body == null ? _err(platform, '歌单搜索') : null,
      );
    }
    final root = await _wyCloudSearch(keyword, 1000);
    final list =
        ((root?['result'] as Map?)?['playlists'] as List?) ??
            const [];
    final items = <MusicPlaylist>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final id = (m['id'] ?? '').toString();
      final name = (m['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty) continue;
      items.add(MusicPlaylist(
        platform: 'wy',
        id: id,
        name: name,
        coverUrl: (m['coverImgUrl'] ?? '').toString(),
        playCount: _toInt(m['playCount']),
        songCount: _toInt(m['trackCount']),
      ));
    }
    _log('music-search-playlist', platform, items.length);
    return CatalogResult(
      items: items,
      error: root == null ? _err(platform, '歌单搜索') : null,
    );
  }

  static Future<CatalogResult<MusicArtist>> searchArtists(
    String platform,
    String keyword,
  ) async {
    if (platform == 'tx') {
      final body =
          await LxSearchService.txMusicsSearchBody(1, keyword);
      final list =
          ((body?['singer'] as Map?)?['list'] as List?) ??
              const [];
      final items = <MusicArtist>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final m = raw.cast<String, dynamic>();
        final mid = (m['singerMID'] ?? '').toString();
        final name = (m['singerName'] ?? '').toString();
        if (mid.isEmpty || name.isEmpty) continue;
        items.add(MusicArtist(
          platform: 'tx',
          id: mid,
          name: name,
          picUrl: (m['singerPic'] ?? '').toString().isNotEmpty
              ? (m['singerPic'] ?? '').toString()
              : 'https://y.gtimg.cn/music/photo_new/T001R300x300M000$mid.jpg',
        ));
      }
      _log('music-search-artist', platform, items.length);
      return CatalogResult(
        items: items,
        error: body == null ? _err(platform, '歌手搜索') : null,
      );
    }
    final root = await _wyCloudSearch(keyword, 100);
    final list =
        ((root?['result'] as Map?)?['artists'] as List?) ??
            const [];
    final items = <MusicArtist>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final id = (m['id'] ?? '').toString();
      final name = (m['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty) continue;
      items.add(MusicArtist(
        platform: 'wy',
        id: id,
        name: name,
        picUrl: (m['picUrl'] ?? m['img1v1Url'] ?? '').toString(),
      ));
    }
    _log('music-search-artist', platform, items.length);
    return CatalogResult(
      items: items,
      error: root == null ? _err(platform, '歌手搜索') : null,
    );
  }

  static Future<Map<String, dynamic>?> _wyCloudSearch(
    String keyword,
    int type,
  ) async {
    try {
      final resp = await http
          .post(
            Uri.parse('https://music.163.com/api/cloudsearch/pc'),
            headers: const {
              'User-Agent': _ua,
              'Referer': 'https://music.163.com/',
              'Cookie': 'os=pc; appver=2.9.7',
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            body: <String, String>{
              's': keyword,
              'type': '$type',
              'offset': '0',
              'limit': '20',
              'total': 'true',
            },
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      return (decoded as Map?)?.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  // ---------------- 歌词 ----------------

  /// 平台歌词接口（wy/tx 实测均返回 LRC）。无歌词/
  /// 接口失败返回空列表，播放页诚实显示「暂无歌词」。
  static Future<List<LyricLine>> lyrics(LxSong song) async {
    String lrc = '';
    if (song.source == 'tx') {
      final root = await _getJson(
        'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
        '?songmid=${song.songmid}&format=json&nobase64=1',
        _txHeaders,
      );
      lrc = (root?['lyric'] ?? '').toString();
    } else {
      final root = await _getJson(
        'https://music.163.com/api/song/lyric'
        '?id=${song.songmid}&lv=1&kv=1&tv=-1',
        _wyHeaders,
      );
      lrc = (((root?['lrc'] as Map?)?['lyric']) ?? '').toString();
    }
    final lines = parseLrc(lrc);
    _log('music-lyric', song.source, lines.length);
    return lines;
  }

  static List<LyricLine> parseLrc(String lrc) {
    if (lrc.isEmpty) return const <LyricLine>[];
    final pattern = RegExp(r'\[(\d+):(\d+)(?:\.(\d+))?\]');
    final lines = <LyricLine>[];
    for (final rawLine in lrc.split('\n')) {
      final matches = pattern.allMatches(rawLine).toList();
      if (matches.isEmpty) continue;
      final text = rawLine.replaceAll(pattern, '').trim();
      if (text.isEmpty) continue;
      for (final match in matches) {
        final min = int.tryParse(match.group(1) ?? '') ?? 0;
        final sec = int.tryParse(match.group(2) ?? '') ?? 0;
        final fracRaw = match.group(3) ?? '0';
        final frac = (int.tryParse(fracRaw) ?? 0) /
            (fracRaw.length >= 3 ? 1000 : 100);
        lines.add(LyricLine(
          timeSec: min * 60 + sec + frac,
          text: text,
        ));
      }
    }
    lines.sort((a, b) => a.timeSec.compareTo(b.timeSec));
    return lines;
  }
}
