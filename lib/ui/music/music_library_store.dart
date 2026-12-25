import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lx_search_service.dart';

/// R137：音乐区本地曲库——我喜欢 / 最近播放，本地持久化
/// （SharedPreferences JSON）。存的是歌曲信息（平台/id/
/// 歌名/歌手/封面/音质档/musicInfo），不存播放直链
/// （直链会过期，播放时经 LX 脚本重新取链）。
class MusicLibraryStore extends ChangeNotifier {
  MusicLibraryStore._();

  static final MusicLibraryStore instance = MusicLibraryStore._();

  static const String _favKey = 'music.library.favorites';
  static const String _recentKey = 'music.library.recent';
  static const int _recentCap = 100;

  SharedPreferences? _prefs;
  bool _loaded = false;
  List<LxSong> _favorites = <LxSong>[];
  List<LxSong> _recent = <LxSong>[];

  List<LxSong> get favorites => List<LxSong>.unmodifiable(_favorites);
  List<LxSong> get recent => List<LxSong>.unmodifiable(_recent);

  static String songKey(LxSong song) => '${song.source}:${song.songmid}';

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    _prefs = await SharedPreferences.getInstance();
    _favorites = _decode(_prefs!.getString(_favKey));
    _recent = _decode(_prefs!.getString(_recentKey));
    notifyListeners();
  }

  bool isFavorite(LxSong song) =>
      _favorites.any((s) => songKey(s) == songKey(song));

  Future<void> toggleFavorite(LxSong song) async {
    await ensureLoaded();
    final key = songKey(song);
    if (_favorites.any((s) => songKey(s) == key)) {
      _favorites.removeWhere((s) => songKey(s) == key);
    } else {
      _favorites.insert(0, song);
    }
    await _save(_favKey, _favorites);
    notifyListeners();
  }

  /// 点歌即记最近播放：同曲去重后置顶，上限 100 首。
  Future<void> recordRecent(LxSong song) async {
    await ensureLoaded();
    final key = songKey(song);
    _recent.removeWhere((s) => songKey(s) == key);
    _recent.insert(0, song);
    if (_recent.length > _recentCap) {
      _recent = _recent.sublist(0, _recentCap);
    }
    await _save(_recentKey, _recent);
    notifyListeners();
  }

  Future<void> clearRecent() async {
    await ensureLoaded();
    _recent = <LxSong>[];
    await _save(_recentKey, _recent);
    notifyListeners();
  }

  Future<void> _save(String key, List<LxSong> songs) async {
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    await prefs.setString(
      key,
      jsonEncode(songs.map(_encodeSong).toList()),
    );
  }

  static Map<String, dynamic> _encodeSong(LxSong s) =>
      <String, dynamic>{
        'source': s.source,
        'name': s.name,
        'singer': s.singer,
        'albumName': s.albumName,
        'albumId': s.albumId,
        'durationSec': s.durationSec,
        'songmid': s.songmid,
        'imgUrl': s.imgUrl,
        'types': s.types,
        'musicInfo': s.musicInfo,
      };

  static List<LxSong> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return <LxSong>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <LxSong>[];
      final songs = <LxSong>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final m = item.cast<String, dynamic>();
        final songmid = (m['songmid'] ?? '').toString();
        final name = (m['name'] ?? '').toString();
        if (songmid.isEmpty || name.isEmpty) continue;
        songs.add(LxSong(
          source: (m['source'] ?? 'wy').toString(),
          name: name,
          singer: (m['singer'] ?? '').toString(),
          albumName: (m['albumName'] ?? '').toString(),
          albumId: (m['albumId'] ?? '').toString(),
          durationSec: (m['durationSec'] as num?)?.toInt() ?? 0,
          songmid: songmid,
          imgUrl: (m['imgUrl'] ?? '').toString(),
          types: (m['types'] as List?)
                  ?.map((e) => e.toString())
                  .toList() ??
              const <String>['128k'],
          musicInfo: (m['musicInfo'] as Map?)
                  ?.cast<String, dynamic>() ??
              <String, dynamic>{'songmid': songmid, 'name': name},
        ));
      }
      return songs;
    } catch (_) {
      return <LxSong>[];
    }
  }
}
