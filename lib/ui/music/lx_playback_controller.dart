import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_logger.dart';
import '../../data/subscription_manager.dart';
import 'lx_runtime.dart';
import 'lx_search_service.dart';
import 'music_keepalive.dart';
import 'music_library_store.dart';

/// R137：洛雪播放控制器（单例）。队列/当前曲/音质/取链
/// 状态从 R135 的 LxPage 页面状态抽到这里常驻，音乐区
/// 首页、歌单详情、播放页、迷你条共用同一份状态；退出
/// 音乐区播放不断，锁屏/迷你条上下首回调回到本队列。
/// 取链/降档/连续失败停的口径与 R135 一致。
class LxPlaybackController extends ChangeNotifier {
  LxPlaybackController._() {
    unawaited(_loadLoopMode());
  }

  static final LxPlaybackController instance = LxPlaybackController._();

  SubscriptionEntry? _entry;
  Map<String, LxSourceInfo> _sources =
      const <String, LxSourceInfo>{};
  List<LxSong> _queue = const <LxSong>[];
  int _currentIndex = -1;
  String _currentQuality = '';
  String _qualityPref = '320k';
  bool _resolving = false;
  int _consecutiveFailures = 0;

  /// R147：播放模式照参考图三态切换（dong 定案）：
  /// 0 列表循环（双箭头）/ 1 单曲循环（方框带1）/
  /// 2 随机播放（交叉箭头）。持久化保留。
  int _loopMode = 0;
  int get loopMode => _loopMode;
  String get loopLabel =>
      const <String>['列表循环', '单曲循环', '随机播放'][_loopMode];

  Future<void> _loadLoopMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getInt('music.loopMode.v2');
      if (saved != null && saved >= 0 && saved <= 2) {
        _loopMode = saved;
        notifyListeners();
      }
    } catch (_) {}
  }

  void cycleLoopMode() {
    _loopMode = (_loopMode + 1) % 3;
    notifyListeners();
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('music.loopMode.v2', _loopMode);
      } catch (_) {}
    }());
  }

  int _randomIndex() {
    if (_queue.length <= 1) return _currentIndex;
    var next = _currentIndex;
    while (next == _currentIndex) {
      next = math.Random().nextInt(_queue.length);
    }
    return next;
  }

  /// 界面提示回调（toast）：页面在场时注册，控制器不持
  /// BuildContext。无页面在场时提示丢弃（日志仍记）。
  void Function(String message, bool isError)? onToast;

  SubscriptionEntry? get entry => _entry;
  Map<String, LxSourceInfo> get sources => _sources;
  List<LxSong> get queue => List<LxSong>.unmodifiable(_queue);
  int get currentIndex => _currentIndex;
  String get currentQuality => _currentQuality;
  String get qualityPref => _qualityPref;
  bool get resolving => _resolving;

  LxSong? get currentSong =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;

  bool get isActive =>
      MusicKeepAlive.instance.externalActive &&
      _entry != null &&
      MusicKeepAlive.instance.externalEntryId == _entry!.id;

  bool isCurrentSong(LxSong song) {
    final current = currentSong;
    return isActive &&
        current != null &&
        current.source == song.source &&
        current.songmid == song.songmid;
  }

  /// 切换/设定当前音源并初始化脚本。返回错误文案，
  /// null = 成功。已在播的队列不因换源中断（新点歌
  /// 才用新源取链）。
  Future<String?> setEntry(SubscriptionEntry entry) async {
    _entry = entry;
    final result = await LxRuntime.instance.ensureInit(entry);
    if (!result.ok) {
      _sources = const <String, LxSourceInfo>{};
      notifyListeners();
      return result.error ?? '音源脚本加载失败';
    }
    _sources = result.sources;
    notifyListeners();
    return null;
  }

  /// 该歌可选取链音质 = 脚本声明 ∩ 歌曲支持，高→低排。
  List<String> availableQualities(LxSong song) {
    final declared = _sources[song.source]?.qualitys ??
        const <String>[];
    final both = declared.where(song.types.contains).toList();
    both.sort((a, b) => LxSearchService.qualityOrder
        .indexOf(a)
        .compareTo(LxSearchService.qualityOrder.indexOf(b)));
    return both;
  }

  String defaultQuality(List<String> available) {
    if (available.contains(_qualityPref)) return _qualityPref;
    final prefRank =
        LxSearchService.qualityOrder.indexOf(_qualityPref);
    for (final q in available) {
      if (LxSearchService.qualityOrder.indexOf(q) > prefRank) {
        return q;
      }
    }
    return available.last;
  }

  /// 点播一列歌中的第 index 首，队列 = 该列表快照。
  Future<void> playList(
    List<LxSong> songs,
    int index, {
    String? quality,
  }) async {
    if (songs.isEmpty || index < 0 || index >= songs.length) {
      return;
    }
    _queue = List<LxSong>.of(songs);
    _consecutiveFailures = 0;
    await _playAt(index, quality: quality);
  }

  Future<bool> _playAt(
    int index, {
    String? quality,
    bool auto = false,
    double resumeSeconds = 0,
    int resolveAttempts = 1,
    bool quiet = false,
  }) async {
    final entry = _entry;
    if (entry == null) {
      if (!quiet) onToast?.call('还没有添加洛雪音源，先去资源页添加', true);
      return false;
    }
    if (index < 0 || index >= _queue.length) return false;
    final song = _queue[index];
    final available = availableQualities(song);
    if (available.isEmpty) {
      if (!quiet) onToast?.call(
        '脚本未声明${song.source == 'wy' ? '网易云' : 'QQ 音乐'}可用音质，无法取链',
        true,
      );
      AppLogger.instance.info(
        '[stage=music-play] no-quality source=${song.source}',
        screen: '音乐',
        operation: 'music-play',
      );
      return false;
    }
    final startQuality = quality ?? defaultQuality(available);
    final startRank = available.indexOf(startQuality);
    final chain = available.sublist(startRank < 0 ? 0 : startRank);
    _resolving = true;
    _currentIndex = index;
    notifyListeners();
    String? lastError;
    for (final q in chain) {
      LxResolveResult? resolved;
      for (var attempt = 0; attempt < resolveAttempts; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(
              const Duration(milliseconds: 600));
        }
        resolved = await LxRuntime.instance.resolve(
          entry,
          source: song.source,
          quality: q,
          musicInfo: song.musicInfo,
        );
        if (resolved.ok) break;
        lastError = resolved.error;
      }
      if (resolved == null || !resolved.ok) continue;
      _currentQuality = q;
      _qualityPref = q;
      var accepted = false;
      var failedBeforeAccept = false;
      final started =
          await MusicKeepAlive.instance.playExternalTrack(
        url: resolved.url!,
        title: song.name,
        artist: song.singer,
        artworkUrl: song.imgUrl,
        entryId: entry.id,
        sourceLabel: entry.name,
        onEnded: _onTrackEnded,
        onNext: () => unawaited(playNext()),
        onPrev: () => unawaited(playPrev()),
        onFailed: (reason) {
          if (!accepted) {
            failedBeforeAccept = true;
            return;
          }
          _onPlayFailed(reason);
        },
      );
      accepted = started;
      _resolving = false;
      notifyListeners();
      if (started && !failedBeforeAccept) {
        _consecutiveFailures = 0;
        if (resumeSeconds > 3) {
          // R144 换源续播：新地址起播后跳回原进度。
          unawaited(Future<void>.delayed(
            const Duration(milliseconds: 700),
            () => MusicKeepAlive.instance.seekTo(resumeSeconds),
          ));
        }
        unawaited(MusicLibraryStore.instance.recordRecent(song));
        AppLogger.instance.info(
          '[stage=music-play] ok source=${song.source} quality=$q',
          screen: '音乐',
          operation: 'music-play',
        );
        if (q != startQuality) {
          onToast?.call(
            '${LxSearchService.qualityLabel(startQuality)}取链失败，'
            '已降到${LxSearchService.qualityLabel(q)}播放',
            false,
          );
        }
        return true;
      }
      lastError = '播放地址无法播放';
    }
    _resolving = false;
    notifyListeners();
    _consecutiveFailures++;
    AppLogger.instance.info(
      '[stage=music-play] failed source=${song.source} '
      'failures=$_consecutiveFailures',
      screen: '音乐',
      operation: 'music-play',
    );
    if (!quiet) {
      onToast?.call('取链失败：${lastError ?? '未知错误'}', true);
    }
    if (auto &&
        _consecutiveFailures < 3 &&
        index + 1 < _queue.length) {
      return _playAt(index + 1, auto: true);
    }
    return false;
  }

  /// R144 换源续播 + R145 失败回滚：新源每档音质重试
  /// 一次并逐档降档，仍失败就切回原源重解析续播，
  /// 不停在坏源上（真机日志：新源 QQ 全档取链连败）。
  /// 返回错误文案，null = 已换源续播。
  Future<String?> switchEntryAndReplay(
    SubscriptionEntry entry, {
    double resumeSeconds = 0,
  }) async {
    if (_currentIndex < 0) return '当前没有正在播放的歌曲';
    final prevEntry = _entry;
    final prevSources = _sources;
    final error = await setEntry(entry);
    if (error != null) {
      _entry = prevEntry;
      _sources = prevSources;
      notifyListeners();
      _logSwitch('init-fail', error);
      return '新音源加载失败，已保留原音源：$error';
    }
    final ok = await _playAt(
      _currentIndex,
      resumeSeconds: resumeSeconds,
      resolveAttempts: 2,
      quiet: true,
    );
    if (ok) {
      _logSwitch('ok', '');
      return null;
    }
    _logSwitch('resolve-fail', 'rollback=${prevEntry != null}');
    if (prevEntry == null || prevEntry.id == entry.id) {
      return '新音源取链失败，请换一个音源重试';
    }
    final rollbackError = await setEntry(prevEntry);
    if (rollbackError != null) {
      _entry = prevEntry;
      _sources = prevSources;
      notifyListeners();
      return '新音源取链失败，切回原音源也失败：$rollbackError';
    }
    final restored = await _playAt(
      _currentIndex,
      resumeSeconds: resumeSeconds,
      resolveAttempts: 2,
      quiet: true,
    );
    _logSwitch(restored ? 'rollback-ok' : 'rollback-fail', '');
    return restored
        ? '新音源取链失败，已切回原音源继续播放'
        : '新音源取链失败，切回原音源也取不到链，请稍后重试';
  }

  void _logSwitch(String result, String reason) {
    final clean = reason
        .replaceAll(RegExp(r'https?://\S+'), '[url]')
        .replaceAll(RegExp(r'\s+'), ' ');
    AppLogger.instance.info(
      '[stage=music-switch] result=$result '
      'reason=${clean.length > 80 ? clean.substring(0, 80) : clean}',
      screen: '音乐',
      operation: 'music-switch',
    );
  }

  /// 当前曲换音质重播（播放页音质胶囊）。
  Future<void> replayCurrentWithQuality(String quality) async {
    if (_currentIndex < 0) return;
    _qualityPref = quality;
    await _playAt(_currentIndex, quality: quality);
  }

  void _onTrackEnded() {
    unawaited(playNext(fromEnded: true));
  }

  Future<void> playNext({bool fromEnded = false}) async {
    // R147：单曲只管自然播完，手动下一首照常切；
    // 随机手动/自动都抽不重复当前曲；列表循环到尾回首。
    if (fromEnded && _loopMode == 1 && _currentIndex >= 0) {
      await _playAt(_currentIndex, auto: true);
      return;
    }
    if (_queue.isEmpty) return;
    if (_loopMode == 2) {
      await _playAt(_randomIndex(), auto: true);
    } else if (_currentIndex + 1 < _queue.length) {
      await _playAt(_currentIndex + 1, auto: true);
    } else {
      await _playAt(0, auto: true);
    }
  }

  Future<void> playPrev() async {
    if (_loopMode == 2 && _queue.length > 1) {
      await _playAt(_randomIndex(), auto: true);
    } else if (_currentIndex > 0) {
      await _playAt(_currentIndex - 1, auto: true);
    } else if (_currentIndex == 0) {
      await _playAt(0, auto: true);
    }
  }

  /// 定时关闭（分钟，0=关）。放控制器常驻，离开播放页
  /// 不失效；到时暂停并提示。
  int _sleepMinutes = 0;
  Timer? _sleepTimer;

  int get sleepMinutes => _sleepMinutes;

  void setSleepMinutes(int minutes) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepMinutes = minutes;
    notifyListeners();
    if (minutes <= 0) return;
    _sleepTimer = Timer(Duration(minutes: minutes), () {
      _sleepMinutes = 0;
      _sleepTimer = null;
      if (MusicKeepAlive.instance.isPlaying) {
        MusicKeepAlive.instance.togglePlay();
      }
      onToast?.call('定时关闭：已暂停播放', false);
      notifyListeners();
    });
  }

  void _onPlayFailed(String reason) {
    _consecutiveFailures++;
    onToast?.call('播放失败，正在尝试下一首', true);
    if (_consecutiveFailures < 3) {
      unawaited(playNext());
    } else {
      onToast?.call('连续播放失败，已停止自动下一首', true);
    }
  }
}
