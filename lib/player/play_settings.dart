import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R41：播放内核偏好（设置 → 播放）。
///
/// 真实可用的内核只有两个：MPV（media_kit，现有）与 AVPlayer
/// （video_player，走 AVFoundation，R41 新增）。KSPlayer/MDK 不在
/// 选择器里：二者无官方 Flutter 插件，需手写原生插件 + 原生 View
/// 嵌套，是独立的大任务，见 R41 说明 §4。
enum PlayKernel {
  mpv,
  avplayer;

  String get label => switch (this) {
        PlayKernel.mpv => 'MPV',
        PlayKernel.avplayer => 'AVPlayer',
      };

  /// 另一个内核（失败自动切换的目标）。
  PlayKernel get other =>
      this == PlayKernel.mpv ? PlayKernel.avplayer : PlayKernel.mpv;

  static PlayKernel fromStored(String? value) =>
      value == 'avplayer' ? PlayKernel.avplayer : PlayKernel.mpv;
}

/// R73 续轮：播放页操作按钮布局的一项（按钮 id + 位置）。
/// place：'bottom' 底栏 / 'top' 顶栏 / 'hidden' 不显示。
/// 列表顺序即同一位置内的显示顺序（设置 → 播放 → 播放页按钮布局）。
class PlayButtonLayout {
  const PlayButtonLayout(this.id, this.place);

  final String id;
  final String place;

  PlayButtonLayout copyWith({String? place}) =>
      PlayButtonLayout(id, place ?? this.place);
}

class PlaySettings extends ChangeNotifier {
  PlaySettings._();

  static final PlaySettings instance = PlaySettings._();

  static const String _kKernel = 'play.kernel.v1';
  static const String _kAutoSwitchKernel = 'play.auto_switch_kernel.v1';
  static const String _kAutoSwitchLine = 'play.auto_switch_line.v1';
  static const String _kHwdec = 'play.hwdec.v1';
  static const String _kFitMode = 'play.fit_mode.v1';
  static const String _kBrightness = 'play.picture.brightness.v1';
  static const String _kContrast = 'play.picture.contrast.v1';
  static const String _kSaturation = 'play.picture.saturation.v1';
  static const String _kSkipMarks = 'play.skip_marks.v1';
  static const String _kGravityRotation = 'play.gravity_rotation.v1';
  static const String _kRotationMode = 'play.rotation_mode.v1';
  static const String _kDefaultRate = 'play.default_rate.v1';
  // R73 续轮（设置 → 播放照 biecuile 截图重做）新增键。
  static const String _kStripM3u8Ads = 'play.strip_m3u8_ads.v1';
  static const String _kButtonStyle = 'play.button_style.v1';
  static const String _kButtonLayout = 'play.button_layout.v1';
  static const String _kBrowserUa = 'play.browser_ua.v1';
  static const String _kBackgroundPlayback = 'play.background_playback.v1';
  static const String _kGestureSides = 'play.gesture_sides.v1';
  static const String _kSwipeEpisode = 'play.swipe_episode.v1';
  static const String _kTwoFingerSwipeEpisode =
      'play.two_finger_swipe_episode.v1';
  static const String _kOsdScale = 'play.osd_scale.v1';
  static const String _kLongPressRate = 'play.long_press_rate.v1';
  static const String _kPlaybackBrightness = 'play.playback_brightness.v1';
  static const String _kResourceBrightness = 'play.resource_brightness.v1';
  static const String _kDetailEpisodeTap = 'play.detail_episode_tap.v1';
  static const String _kPreferredSubtitle = 'play.preferred_subtitle.v1';
  static const String _kShortPreload = 'play.short_preload.v1';
  static const String _kShortPreloadLimit = 'play.short_preload_limit.v1';
  static const String _kMpvBufferMb = 'play.mpv_buffer_mb.v1';
  static const String _kMpvDiskCache = 'play.mpv_disk_cache.v1';

  /// 播放页可布局按钮的全部 id（默认顺序 = R73 前底栏顺序）。
  static const List<String> buttonIds = <String>[
    'rate',
    'subtitle',
    'danmu',
    'fit',
    'picture',
    'info',
    'airplay',
    'dock',
  ];

  /// 默认内核：MPV（现有行为不变）。
  PlayKernel kernel = PlayKernel.mpv;

  /// 播放失败自动切换内核：默认开（与 biecuile 截图一致）。
  /// 只影响本次播放（切换后不改默认内核偏好本身），下次播放仍从
  /// 默认内核起。
  bool autoSwitchKernel = true;

  /// 播放失败自动换线路：默认关（与 biecuile 截图一致）。
  /// 只换同一站点的下一条线路；跨站换源无详情上下文可依，
  /// 本轮仍不做（设置行副文案已写明，不冒充换源）。
  bool autoSwitchLine = false;

  /// R43：MPV 硬件解码开关（mpv hwdec 属性 auto/no）。
  /// 默认开（auto）：与此前不设 hwdec 时 mpv 的默认行为一致，
  /// 老用户升级后解码路径不变。仅 MPV 内核可调；AVPlayer 走系统
  /// 硬解，无此开关（播放页/设置页均会说明，不做死开关）。
  /// R73 续轮设置页以「默认解码：硬件解码/软件解码」呈现，
  /// 与本字段同一存储。
  bool hwdec = true;

  /// R43：画面比例模式（contain 适应 / cover 填充 / fill 拉伸），
  /// 播放页「比例」按钮切换并持久化，下次播放沿用。
  String fitMode = 'contain';

  /// R43：MPV 画面调节（mpv brightness/contrast/saturation 属性，
  /// 取值 -100..100，0 为原始画面）。仅 MPV；持久化后每次打开
  /// MPV 时重新下发，AVPlayer 不受影响。
  int brightness = 0;
  int contrast = 0;
  int saturation = 0;

  /// R43：片头/片尾标记，key = 历史条目 key（站点::id，即
  /// sessionKey 前两段），value = {'intro': 秒, 'outro': 秒}。
  /// 语义（播放页顶栏按钮）：点「片头」把当前进度记为本剧片头
  /// 结束点，之后每集打开时若断点在片头点之前自动跳过；点
  /// 「片尾」记片尾开始点，播放到达时自动下一集（无下一集则
  /// 暂停）；点「跳过」立即跳到片头点（无记录快进 85 秒）；
  /// 长按「片头」/「片尾」清除对应记录。按剧持久化，换线路/
  /// 换集不失效。
  final Map<String, Map<String, double>> _skipMarks =
      <String, Map<String, double>>{};

  /// R44：重力旋转（播放页画面跟随手机重力方向横竖切换）。
  /// R172 起与 [rotationMode] 保持一致：auto 时 true、固定
  /// 方向时 false。设置页开关与播放页旋转菜单读写同一偏好，
  /// 改一处另一处状态随之正确，不再互相打架。
  bool gravityRotation = true;

  /// R172：播放旋转全局偏好，适用于所有影片（dong 要求下面
  /// 那个菜单选的固定方向打开下一部电影也适用，不再仅本次
  /// 播放）。'auto' 自动感应 / 'left' 固定横屏（左）/
  /// 'right' 固定横屏（右）/ 'portrait' 固定竖屏。load 时
  /// 规范化：未知值回 auto；老版本只有 gravityRotation 时
  /// 开→auto、关→portrait（旧「关」是冻结方向，迁移为固定
  /// 竖屏并在菜单里明示，用户可改选左右横屏）。
  String rotationMode = 'auto';

  /// R46：默认倍速（设置 → 播放 → 默认倍速）。新播放会话开始时
  /// session.rate 取此值（见 player_session.dart start），开播后
  /// 两内核均按 rate!=1.0 下发；播放中临时改倍速不回写此偏好。
  /// 默认 1.0（原行为），可选 0.5/0.75/1.0/1.25/1.5/2.0。
  double defaultRate = 1.0;

  /// R73 续轮：去除 m3u8 插播广告，默认开（截图）。实现在
  /// Swift 本地代理 playlist 改写层（CatHLSProxyPlugin 的
  /// stripInsertedAds）：仅点播（有 ENDLIST）、无 KEY/MAP 的
  /// 清单才过滤，删「异主机 + 短时长」的不连续片段组；直连
  /// 传输（恢复梯子 direct 步）不经代理，不去广告。
  bool stripM3u8Ads = true;

  /// R73 续轮：播放页按钮样式 'text' 文字（默认，截图）/
  /// 'icon' 图标。作用于可布局的操作按钮（倍速/字幕/弹幕/
  /// 比例/画面/信息/投屏/小窗）；顶栏固定行（刷新/内核/硬解/
  /// 片头/跳过/片尾）恒为文字——内核名是状态信息不是操作名。
  String buttonStyle = 'text';

  /// R73 续轮：播放页按钮布局（顺序 + 顶/底/隐藏），默认
  /// 全部底栏、R73 前顺序。load 时规范化：未知 id 丢弃、
  /// 重复去重、缺失 id 补到末尾底栏，保证播放页永不缺钮
  /// 定义（隐藏是用户显式选择，不算缺失）。
  List<PlayButtonLayout> buttonLayout = <PlayButtonLayout>[
    for (final id in buttonIds) PlayButtonLayout(id, 'bottom'),
  ];

  /// R73 续轮：浏览器 UA。空 = 默认（各内核自带/蜘蛛给的，
  /// 截图默认态）；非空时播放请求头 User-Agent 一律覆盖为
  /// 此值（代理与直连两路，见 player_session 的
  /// _effectiveHeaders）。只存本机，不进日志。
  String browserUa = '';

  /// R73 续轮：后台播放，默认开（截图视频帧确认）。开 =
  /// 切后台/锁屏不暂停（Info.plist UIBackgroundModes audio +
  /// 原生 AVAudioSession .playback）；关 = 切后台即暂停
  /// （player_session 生命周期监听）。MPV 内核后台是否被
  /// media_kit/OS 挂起需真机验证，见交付说明。
  bool backgroundPlayback = true;

  /// R73 续轮：播放手势位置。'volumeLeft' = 左侧音量 ·
  /// 右侧亮度（默认，截图）；'brightnessLeft' = 左侧亮度 ·
  /// 右侧音量。画面左/右三分之一区上下滑动调节，中央区留给
  /// 下拉小窗/滑动换集。
  String gestureSides = 'volumeLeft';

  /// R73 续轮：上下滑动换集，默认关（截图）。画面中央上滑
  /// 下一集、下滑上一集（全屏播放页，有集数上下文时）。
  bool swipeEpisode = false;

  /// R73 续轮：双指滑动换集，默认关（截图，依赖上一项，
  /// 上一项关时设置页灰置）。开后换集须双指滑动，单指中央
  /// 滑动只保留下拉小窗。
  bool twoFingerSwipeEpisode = false;

  /// R73 续轮：屏显大小，默认 1.0（100%，截图），可选
  /// 0.8/0.9/1.0/1.1/1.25。缩放播放页控件文字与图标
  /// （标题/时间/网速/按钮等）；CatFlix 播放页无电量屏显，
  /// 设置行副文案已按实情收窄。
  double osdScale = 1.0;

  /// R73 续轮：长按倍速，默认 2.0（截图），可选
  /// 1.5/2.0/2.5/3.0。长按加速，上下滑调速、右滑松手固定
  /// （播放页手势层实现）。
  double longPressRate = 2.0;

  /// R73 续轮：播放亮度。-1 = 跟随系统（默认，截图）；
  /// 0..1 = 打开视频时把屏幕亮度设为该值。退出播放页恢复
  /// 进入前亮度。某资源手势调过的亮度优先于此值（见
  /// [resourceBrightnessFor]）。
  double playbackBrightness = -1;

  /// R73 续轮：各资源记住的播放亮度，key = ownerKey
  /// （站点::id），value = 0..1。播放页亮度手势松手时写入。
  final Map<String, double> _resourceBrightness = <String, double>{};

  /// R73 续轮：详情页点选集。'dock' 小窗播放（默认，截图）/
  /// 'fullscreen' 全屏播放。仅详情页选集列表/方块点按走此
  /// 设置；大播放按钮与资源卡点播恒全屏。横屏/宽屏（≥600pt）
  /// 时小窗无宿主语义，仍全屏。
  String detailEpisodeTap = 'dock';

  /// R73 续轮：优先字幕。'source' 跟随片源（默认，截图）/
  /// 'zh' 中文优先 / 'en' 英文优先 / 'off' 关闭字幕。仅 MPV
  /// 流内字幕轨可自动选（开播后轨道表到达时选一次，手动
  /// 改选不被覆盖）；AVPlayer 无轨道选择 API，不生效。
  String preferredSubtitle = 'source';

  /// R73 续轮：短剧预载，默认关（截图）。当前集时长不超过
  /// [shortPreloadLimitMinutes] 时，临近结尾提前解析下一集
  /// 并预读其清单+首分片片段（不整集下载），切集时复用
  /// 预解析地址。见 short_preload.dart / player_session。
  bool shortPreload = false;

  /// R73 续轮：预载时长上限（分钟），默认 5（截图），可选
  /// 3/5/10/15。当前集与下一集都须不长于此值（下一集以
  /// m3u8 清单 EXTINF 总时长校验，非 m3u8 无法校验时只
  /// 预解析不预读分片）。
  int shortPreloadLimitMinutes = 5;

  /// R73 续轮：内核设置 · MPV 缓冲大小（MB），0 = 跟随内核
  /// 默认（不下发），可选 32/64/128/256。开播前下发 mpv
  /// demuxer-max-bytes 属性。AVPlayer 缓冲由系统管理。
  int mpvBufferMb = 0;

  /// R73 续轮：内核设置 · MPV 磁盘缓存，默认关。开播前
  /// 下发 mpv cache-on-disk yes/no。缓存目录由 mpv 管理，
  /// 本轮不提供大小统计/清理（不画假数）。
  bool mpvDiskCache = false;

  double? introEndFor(String libraryKey) => _skipMarks[libraryKey]?['intro'];
  double? outroStartFor(String libraryKey) =>
      _skipMarks[libraryKey]?['outro'];

  /// 某资源记住的播放亮度（无记录返回 null）。
  double? resourceBrightnessFor(String ownerKey) =>
      _resourceBrightness[ownerKey];

  static String _normalizeChoice(String? value, List<String> allowed,
          String fallback) =>
      allowed.contains(value) ? value! : fallback;

  static List<PlayButtonLayout> _normalizeButtonLayout(
      List<String>? stored) {
    final result = <PlayButtonLayout>[];
    final seen = <String>{};
    if (stored != null) {
      for (final entry in stored) {
        final parts = entry.split(':');
        if (parts.length != 2) continue;
        final id = parts[0];
        final place = parts[1];
        if (!buttonIds.contains(id) || seen.contains(id)) continue;
        if (place != 'bottom' && place != 'top' && place != 'hidden') {
          continue;
        }
        seen.add(id);
        result.add(PlayButtonLayout(id, place));
      }
    }
    for (final id in buttonIds) {
      if (!seen.contains(id)) result.add(PlayButtonLayout(id, 'bottom'));
    }
    return result;
  }

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      kernel = PlayKernel.fromStored(prefs.getString(_kKernel));
      autoSwitchKernel = prefs.getBool(_kAutoSwitchKernel) ?? true;
      autoSwitchLine = prefs.getBool(_kAutoSwitchLine) ?? false;
      hwdec = prefs.getBool(_kHwdec) ?? true;
      fitMode = prefs.getString(_kFitMode) ?? 'contain';
      brightness = prefs.getInt(_kBrightness) ?? 0;
      contrast = prefs.getInt(_kContrast) ?? 0;
      saturation = prefs.getInt(_kSaturation) ?? 0;
      gravityRotation = prefs.getBool(_kGravityRotation) ?? true;
      final storedRotationMode = prefs.getString(_kRotationMode);
      rotationMode = _normalizeChoice(
        storedRotationMode,
        const ['auto', 'left', 'right', 'portrait'],
        // 无新键的老用户按旧开关迁移；新键写坏了回 auto。
        storedRotationMode == null && !gravityRotation
            ? 'portrait'
            : 'auto',
      );
      gravityRotation = rotationMode == 'auto';
      defaultRate =
          (prefs.getDouble(_kDefaultRate) ?? 1.0).clamp(0.5, 2.0).toDouble();
      stripM3u8Ads = prefs.getBool(_kStripM3u8Ads) ?? true;
      buttonStyle = _normalizeChoice(
          prefs.getString(_kButtonStyle), const ['text', 'icon'], 'text');
      buttonLayout =
          _normalizeButtonLayout(prefs.getStringList(_kButtonLayout));
      browserUa = prefs.getString(_kBrowserUa) ?? '';
      backgroundPlayback = prefs.getBool(_kBackgroundPlayback) ?? true;
      gestureSides = _normalizeChoice(prefs.getString(_kGestureSides),
          const ['volumeLeft', 'brightnessLeft'], 'volumeLeft');
      swipeEpisode = prefs.getBool(_kSwipeEpisode) ?? false;
      twoFingerSwipeEpisode =
          prefs.getBool(_kTwoFingerSwipeEpisode) ?? false;
      osdScale =
          (prefs.getDouble(_kOsdScale) ?? 1.0).clamp(0.8, 1.25).toDouble();
      longPressRate =
          (prefs.getDouble(_kLongPressRate) ?? 2.0).clamp(1.5, 3.0).toDouble();
      final storedBrightness = prefs.getDouble(_kPlaybackBrightness) ?? -1;
      playbackBrightness = storedBrightness < 0
          ? -1
          : storedBrightness.clamp(0.0, 1.0).toDouble();
      detailEpisodeTap = _normalizeChoice(
          prefs.getString(_kDetailEpisodeTap),
          const ['dock', 'fullscreen'],
          'dock');
      preferredSubtitle = _normalizeChoice(
          prefs.getString(_kPreferredSubtitle),
          const ['source', 'zh', 'en', 'off'],
          'source');
      shortPreload = prefs.getBool(_kShortPreload) ?? false;
      shortPreloadLimitMinutes =
          (prefs.getInt(_kShortPreloadLimit) ?? 5).clamp(1, 60).toInt();
      mpvBufferMb = (prefs.getInt(_kMpvBufferMb) ?? 0).clamp(0, 1024).toInt();
      mpvDiskCache = prefs.getBool(_kMpvDiskCache) ?? false;
      final rawMarks = prefs.getString(_kSkipMarks);
      if (rawMarks != null && rawMarks.isNotEmpty) {
        final decoded = jsonDecode(rawMarks);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            if (value is Map) {
              final marks = <String, double>{};
              value.forEach((k, v) {
                if (v is num) marks[k.toString()] = v.toDouble();
              });
              if (marks.isNotEmpty) _skipMarks[key.toString()] = marks;
            }
          });
        }
      }
      final rawBrightness = prefs.getString(_kResourceBrightness);
      if (rawBrightness != null && rawBrightness.isNotEmpty) {
        final decoded = jsonDecode(rawBrightness);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            if (value is num) {
              _resourceBrightness[key.toString()] =
                  value.toDouble().clamp(0.0, 1.0).toDouble();
            }
          });
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setKernel(PlayKernel value) async {
    if (kernel == value) return;
    kernel = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kKernel, value.name);
    notifyListeners();
  }

  Future<void> setAutoSwitchKernel(bool value) async {
    if (autoSwitchKernel == value) return;
    autoSwitchKernel = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoSwitchKernel, value);
    notifyListeners();
  }

  Future<void> setAutoSwitchLine(bool value) async {
    if (autoSwitchLine == value) return;
    autoSwitchLine = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoSwitchLine, value);
    notifyListeners();
  }

  Future<void> setHwdec(bool value) async {
    if (hwdec == value) return;
    hwdec = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHwdec, value);
    notifyListeners();
  }

  /// R172：设置页重力开关入口。开→auto；关→若当前是固定
  /// 方向（left/right/portrait）保留该方向，若当前 auto 则
  /// 落到 portrait。与 [setRotationMode] 共用同一组持久化键。
  Future<void> setGravityRotation(bool value) async {
    final mode = value
        ? 'auto'
        : (rotationMode == 'auto' ? 'portrait' : rotationMode);
    await setRotationMode(mode);
  }

  /// R172：播放页旋转菜单入口，全局持久化、适用于所有影片。
  Future<void> setRotationMode(String value) async {
    final mode = _normalizeChoice(
        value, const ['auto', 'left', 'right', 'portrait'], 'auto');
    if (rotationMode == mode && gravityRotation == (mode == 'auto')) {
      return;
    }
    rotationMode = mode;
    gravityRotation = mode == 'auto';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRotationMode, mode);
    await prefs.setBool(_kGravityRotation, gravityRotation);
    notifyListeners();
  }

  Future<void> setDefaultRate(double value) async {
    final clamped = value.clamp(0.5, 2.0).toDouble();
    if (defaultRate == clamped) return;
    defaultRate = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kDefaultRate, clamped);
    notifyListeners();
  }

  Future<void> setFitMode(String value) async {
    if (fitMode == value) return;
    fitMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kFitMode, value);
    notifyListeners();
  }

  /// 画面调节三项一起写（滑杆拖动时节流由调用方负责，松手落盘）。
  Future<void> setPicture({
    required int brightness,
    required int contrast,
    required int saturation,
  }) async {
    this.brightness = brightness;
    this.contrast = contrast;
    this.saturation = saturation;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kBrightness, brightness);
    await prefs.setInt(_kContrast, contrast);
    await prefs.setInt(_kSaturation, saturation);
    notifyListeners();
  }

  /// 记录/清除片头结束点（seconds 为 null 表示清除）。
  Future<void> setIntroEnd(String libraryKey, double? seconds) =>
      _setSkipMark(libraryKey, 'intro', seconds);

  /// 记录/清除片尾开始点（seconds 为 null 表示清除）。
  Future<void> setOutroStart(String libraryKey, double? seconds) =>
      _setSkipMark(libraryKey, 'outro', seconds);

  Future<void> _setSkipMark(
      String libraryKey, String kind, double? seconds) async {
    final marks = _skipMarks.putIfAbsent(libraryKey, () => <String, double>{});
    if (seconds == null) {
      marks.remove(kind);
    } else {
      marks[kind] = seconds;
    }
    if (marks.isEmpty) _skipMarks.remove(libraryKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSkipMarks, jsonEncode(_skipMarks));
    notifyListeners();
  }

  // ---- R73 续轮 setter（同一写法：先改内存、写盘、再通知） ----

  Future<void> setStripM3u8Ads(bool value) async {
    if (stripM3u8Ads == value) return;
    stripM3u8Ads = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kStripM3u8Ads, value);
    notifyListeners();
  }

  Future<void> setButtonStyle(String value) async {
    final normalized =
        _normalizeChoice(value, const ['text', 'icon'], 'text');
    if (buttonStyle == normalized) return;
    buttonStyle = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kButtonStyle, normalized);
    notifyListeners();
  }

  Future<void> setButtonLayout(List<PlayButtonLayout> value) async {
    buttonLayout = _normalizeButtonLayout(
        <String>[for (final item in value) '${item.id}:${item.place}']);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kButtonLayout,
        <String>[for (final item in buttonLayout) '${item.id}:${item.place}']);
    notifyListeners();
  }

  Future<void> setBrowserUa(String value) async {
    final trimmed = value.trim();
    if (browserUa == trimmed) return;
    browserUa = trimmed;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kBrowserUa, trimmed);
    notifyListeners();
  }

  Future<void> setBackgroundPlayback(bool value) async {
    if (backgroundPlayback == value) return;
    backgroundPlayback = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kBackgroundPlayback, value);
    notifyListeners();
  }

  Future<void> setGestureSides(String value) async {
    final normalized = _normalizeChoice(
        value, const ['volumeLeft', 'brightnessLeft'], 'volumeLeft');
    if (gestureSides == normalized) return;
    gestureSides = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kGestureSides, normalized);
    notifyListeners();
  }

  Future<void> setSwipeEpisode(bool value) async {
    if (swipeEpisode == value) return;
    swipeEpisode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSwipeEpisode, value);
    notifyListeners();
  }

  Future<void> setTwoFingerSwipeEpisode(bool value) async {
    if (twoFingerSwipeEpisode == value) return;
    twoFingerSwipeEpisode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kTwoFingerSwipeEpisode, value);
    notifyListeners();
  }

  Future<void> setOsdScale(double value) async {
    final clamped = value.clamp(0.8, 1.25).toDouble();
    if (osdScale == clamped) return;
    osdScale = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kOsdScale, clamped);
    notifyListeners();
  }

  Future<void> setLongPressRate(double value) async {
    final clamped = value.clamp(1.5, 3.0).toDouble();
    if (longPressRate == clamped) return;
    longPressRate = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kLongPressRate, clamped);
    notifyListeners();
  }

  /// [value] -1 = 跟随系统，0..1 = 固定亮度。
  Future<void> setPlaybackBrightness(double value) async {
    final normalized =
        value < 0 ? -1.0 : value.clamp(0.0, 1.0).toDouble();
    if (playbackBrightness == normalized) return;
    playbackBrightness = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kPlaybackBrightness, normalized);
    notifyListeners();
  }

  /// 记住某资源手势调过的亮度（播放页亮度手势松手时调）。
  Future<void> setResourceBrightness(String ownerKey, double value) async {
    if (ownerKey.isEmpty) return;
    _resourceBrightness[ownerKey] = value.clamp(0.0, 1.0).toDouble();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kResourceBrightness, jsonEncode(_resourceBrightness));
    notifyListeners();
  }

  Future<void> setDetailEpisodeTap(String value) async {
    final normalized = _normalizeChoice(
        value, const ['dock', 'fullscreen'], 'dock');
    if (detailEpisodeTap == normalized) return;
    detailEpisodeTap = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDetailEpisodeTap, normalized);
    notifyListeners();
  }

  Future<void> setPreferredSubtitle(String value) async {
    final normalized = _normalizeChoice(
        value, const ['source', 'zh', 'en', 'off'], 'source');
    if (preferredSubtitle == normalized) return;
    preferredSubtitle = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPreferredSubtitle, normalized);
    notifyListeners();
  }

  Future<void> setShortPreload(bool value) async {
    if (shortPreload == value) return;
    shortPreload = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kShortPreload, value);
    notifyListeners();
  }

  Future<void> setShortPreloadLimitMinutes(int value) async {
    final clamped = value.clamp(1, 60).toInt();
    if (shortPreloadLimitMinutes == clamped) return;
    shortPreloadLimitMinutes = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kShortPreloadLimit, clamped);
    notifyListeners();
  }

  Future<void> setMpvBufferMb(int value) async {
    final clamped = value.clamp(0, 1024).toInt();
    if (mpvBufferMb == clamped) return;
    mpvBufferMb = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kMpvBufferMb, clamped);
    notifyListeners();
  }

  Future<void> setMpvDiskCache(bool value) async {
    if (mpvDiskCache == value) return;
    mpvDiskCache = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kMpvDiskCache, value);
    notifyListeners();
  }
}
