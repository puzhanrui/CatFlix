import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R41：TMDB 配置（设置 → 账号管理 → TMDB）。
///
/// 对标 biecuile 的 TMDB 设置页，但只保留 CatFlix 真实能用的项：
/// 接口地址 / API Key（v3）/ API 代理 / 图片代理 / 资料语言·地区 /
/// 首页 TMDB 数据开关 / 保存 / 保存并测试 / 缓存行。
/// 省掉的项（详情元数据刮削 / 海报视频来源 / 视频预览优先）CatFlix
/// 没有对应功能，见 R41 说明 §6。
///
/// Key 只保存在本机 SharedPreferences（键 tmdb.api_key.v1），永不
/// 记日志、永不回显、不随任何文案外传；输入框只显示「已配置」状态，
/// 重新输入可覆盖。只写「Key 只保存在本机，不会上传」——不抄
/// biecuile「不随普通设置备份或同步」的说法（本工程无法保证）。
class TmdbConfig extends ChangeNotifier {
  TmdbConfig._();

  static final TmdbConfig instance = TmdbConfig._();

  static const String defaultBaseUrl = 'https://api.themoviedb.org/3';
  static const String defaultImageBase = 'https://image.tmdb.org/t/p';

  static const String _kBaseUrl = 'tmdb.base_url.v1';
  static const String _kApiKey = 'tmdb.api_key.v1';
  static const String _kApiProxy = 'tmdb.api_proxy.v1';
  static const String _kImageProxy = 'tmdb.image_proxy.v1';
  static const String _kLanguage = 'tmdb.language.v1';
  static const String _kRegion = 'tmdb.region.v1';
  static const String _kHomeEnabled = 'tmdb.home_enabled.v1';

  /// 资料语言选项（code, 显示名）。
  static const languageOptions = <(String, String)>[
    ('zh-CN', '简体中文'),
    ('zh-TW', '繁體中文'),
    ('en-US', 'English'),
  ];

  /// 资料地区选项（code, 显示名）。
  static const regionOptions = <(String, String)>[
    ('CN', '中国大陆'),
    ('TW', '台湾'),
    ('HK', '香港'),
    ('US', '美国'),
  ];

  String baseUrl = defaultBaseUrl;
  String apiKey = '';
  String apiProxy = '';
  String imageProxy = '';
  String language = 'zh-CN';
  String region = 'CN';

  /// 首页 TMDB 数据开关：对应 biecuile「默认首页源 TMDB/豆瓣」。
  /// 开着且已填 Key 时首页默认走 TMDB，否则走豆瓣（见 home_page.dart
  /// 的 _defaultHomeSource；Key 为空时开关无效，首页仍用豆瓣，
  /// 否则首页会变空白骨架）。
  bool homeEnabled = false;

  bool get hasApiKey => apiKey.isNotEmpty;

  /// 实际请求的 API 根地址：填了 API 代理就走代理，否则走接口地址。
  /// 裸域名自动补 /3；带完整路径的按原样用。
  String get effectiveBaseUrl =>
      apiProxy.isNotEmpty ? normalizeApiBase(apiProxy) : normalizeApiBase(baseUrl);

  /// 实际用的图片根地址（不含尺寸段，使用处再拼 /w500）：
  /// 填了图片代理就走代理，否则走默认 image.tmdb.org/t/p。
  String get effectiveImageBase =>
      imageProxy.isNotEmpty ? normalizeImageBase(imageProxy) : defaultImageBase;

  /// 归一化 API 根地址：空 → 默认；无 scheme 补 https；去尾斜杠；
  /// 裸域名（无 path）自动补 /3。
  static String normalizeApiBase(String raw) {
    var v = raw.trim();
    if (v.isEmpty) return defaultBaseUrl;
    if (!v.startsWith('http://') && !v.startsWith('https://')) {
      v = 'https://$v';
    }
    v = v.replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(v);
    if (uri == null || uri.host.isEmpty) return defaultBaseUrl;
    if (uri.path.isEmpty || uri.path == '/') return '$v/3';
    return v;
  }

  /// 归一化图片根地址：空 → 默认；无 scheme 补 https；去尾斜杠；
  /// 裸域名（无 path）自动补 /t/p。
  static String normalizeImageBase(String raw) {
    var v = raw.trim();
    if (v.isEmpty) return defaultImageBase;
    if (!v.startsWith('http://') && !v.startsWith('https://')) {
      v = 'https://$v';
    }
    v = v.replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(v);
    if (uri == null || uri.host.isEmpty) return defaultImageBase;
    if (uri.path.isEmpty || uri.path == '/') return '$v/t/p';
    return v;
  }

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      baseUrl = normalizeApiBase(prefs.getString(_kBaseUrl) ?? defaultBaseUrl);
      apiKey = prefs.getString(_kApiKey) ?? '';
      apiProxy = prefs.getString(_kApiProxy) ?? '';
      imageProxy = prefs.getString(_kImageProxy) ?? '';
      language = prefs.getString(_kLanguage) ?? 'zh-CN';
      region = prefs.getString(_kRegion) ?? 'CN';
      homeEnabled = prefs.getBool(_kHomeEnabled) ?? false;
      notifyListeners();
    } catch (_) {}
  }

  /// 保存全部字段（Key 写入即落盘，不回显、不记日志）。
  Future<void> save({
    required String baseUrl,
    required String apiKey,
    required String apiProxy,
    required String imageProxy,
    required String language,
    required String region,
    required bool homeEnabled,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    this.baseUrl = normalizeApiBase(baseUrl);
    // 空字符串表示「本次未重新输入」，保留已保存的 Key；只有非空才覆盖。
    if (apiKey.isNotEmpty) this.apiKey = apiKey;
    this.apiProxy = apiProxy.trim();
    this.imageProxy = imageProxy.trim();
    this.language = language;
    this.region = region;
    this.homeEnabled = homeEnabled;
    await prefs.setString(_kBaseUrl, this.baseUrl);
    await prefs.setString(_kApiKey, this.apiKey);
    await prefs.setString(_kApiProxy, this.apiProxy);
    await prefs.setString(_kImageProxy, this.imageProxy);
    await prefs.setString(_kLanguage, this.language);
    await prefs.setString(_kRegion, this.region);
    await prefs.setBool(_kHomeEnabled, this.homeEnabled);
    notifyListeners();
  }

  /// 清空已保存的 Key（设置页「清除 Key」用；其余字段不动）。
  Future<void> clearApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    apiKey = '';
    await prefs.remove(_kApiKey);
    notifyListeners();
  }
}
