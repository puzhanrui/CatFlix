import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../api/tmdb_config.dart';
import '../../api/tmdb_service.dart';
import '../../core/app_toast.dart';
import '../../data/cache_store.dart';
import '../../widgets/theme.dart';
import '../../widgets/glass_surface.dart';

/// R41：TMDB 设置页（设置 → 账号管理 → TMDB）。
///
/// 对标 biecuile 的 TMDB 设置页（用户 2026-12-08 截图
/// 20d7795c…/c8eacf28…），只保留 CatFlix 真实能用的项：
/// 接口地址 / API Key（v3）/ API 代理 / 图片代理 / 资料语言·地区 /
/// 首页 TMDB 数据开关 / 保存 / 保存并测试 / 缓存行。
///
/// 省掉的项（详情元数据刮削 / 海报视频来源 / 视频预览优先）CatFlix
/// 没有对应功能（详情页不用 TMDB 补资料、无预告片、无视频预览播放器），
/// 见 R41 说明 §6，不做假开关。
///
/// API Key 只保存在本机（TmdbConfig 经 SharedPreferences 存取），
/// 输入框永不回显已保存的 Key；屏幕上不出现 Key 的任何字符；
/// 报错与日志里也不含 Key。只写「Key 只保存在本机，不会上传」。
class TmdbSettingsPage extends StatefulWidget {
  const TmdbSettingsPage({super.key});

  @override
  State<TmdbSettingsPage> createState() => _TmdbSettingsPageState();
}

class _TmdbSettingsPageState extends State<TmdbSettingsPage> {
  final TextEditingController _baseUrlController = TextEditingController();
  final TextEditingController _apiKeyController = TextEditingController();
  final TextEditingController _apiProxyController = TextEditingController();
  final TextEditingController _imageProxyController = TextEditingController();
  String _language = 'zh-CN';
  String _region = 'CN';
  bool _homeEnabled = false;
  bool _testing = false;
  String _tmdbCacheSize = '—';
  int _tmdbCacheCount = 0;

  @override
  void initState() {
    super.initState();
    final config = TmdbConfig.instance;
    config.load();
    config.addListener(_onConfigChanged);
    _baseUrlController.text = config.baseUrl;
    _apiProxyController.text = config.apiProxy;
    _imageProxyController.text = config.imageProxy;
    _language = config.language;
    _region = config.region;
    _homeEnabled = config.homeEnabled;
    _refreshCacheStats();
  }

  @override
  void dispose() {
    TmdbConfig.instance.removeListener(_onConfigChanged);
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _apiProxyController.dispose();
    _imageProxyController.dispose();
    super.dispose();
  }

  void _onConfigChanged() {
    if (mounted) setState(() {});
  }

  void _showSnack(String text, {bool isError = false}) {
    if (!mounted) return;
    showAppToast(context, text, isError: isError);
  }

  Future<void> _refreshCacheStats() async {
    final prefs = await SharedPreferences.getInstance();
    final cache = CacheStore(SharedPreferencesPrefs(prefs));
    final prefix = '${CacheStore.homePrefix}tmdb.';
    final bytes = cache.bytesOfPrefix(prefix);
    final count = cache.countOfPrefix(prefix);
    if (!mounted) return;
    setState(() {
      // 与脚本缓存同一显示格式（B/KB/MB），见
      // SubscriptionScriptCache.formattedSize。
      _tmdbCacheSize = _formatSize(bytes);
      _tmdbCacheCount = count;
    });
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  Future<void> _clearTmdbCache() async {
    final prefs = await SharedPreferences.getInstance();
    await CacheStore(SharedPreferencesPrefs(prefs)).clearTmdbHomeCache();
    await _refreshCacheStats();
    _showSnack('TMDB 首页快照已清除');
  }

  Future<void> _save() async {
    final config = TmdbConfig.instance;
    await config.save(
      baseUrl: _baseUrlController.text,
      // 空 = 本次未重新输入，保留已保存的 Key（见 TmdbConfig.save）。
      apiKey: _apiKeyController.text.trim(),
      apiProxy: _apiProxyController.text,
      imageProxy: _imageProxyController.text,
      language: _language,
      region: _region,
      homeEnabled: _homeEnabled,
    );
    _apiKeyController.clear();
    setState(() {});
    _showSnack('已保存');
  }

  /// 保存并测试：先保存，再真调一次接口验 key——
  /// GET {base}/configuration?api_key={key}（见 TmdbService
  /// .testConnection）。200 = 连接成功；401 = Key 无效；超时/其他
  /// 状态按原样报。测试失败不回滚已保存的值（保存与测试是两件事）。
  Future<void> _saveAndTest() async {
    if (_testing) return;
    setState(() => _testing = true);
    try {
      await _save();
      final service =
          TmdbService.fromConfig(TmdbConfig.instance);
      await service.testConnection();
      _showSnack('连接成功');
    } catch (e) {
      _showSnack(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _clearKey() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        // R46 毛玻璃扫查：AlertDialog 表面由框架绘制、无 BackdropFilter
        // 入口，暗色下半透明黑 + 细亮边近似玻璃（无模糊，见回报）；
        // 浅色保持框架默认，避免黑底黑字。
        backgroundColor: ctx.isDark
            ? Colors.black.withValues(alpha: 0.85)
            : ctx.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
              color: ctx.isDark
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.black.withValues(alpha: 0.08),
              width: 0.8),
        ),
        title: const Text('清除 API Key'),
        content: const Text('清除后首页 TMDB 数据将不可用，直至重新填写 Key'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child:
                const Text('确定清除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await TmdbConfig.instance.clearApiKey();
    _apiKeyController.clear();
    setState(() {});
    _showSnack('API Key 已清除');
  }

  @override
  Widget build(BuildContext context) {
    final config = TmdbConfig.instance;
    final hasKey = config.hasApiKey;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('TMDB 设置')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _buildSectionHeader('接口与密钥'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: _baseUrlController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '接口地址',
                    hintText: 'https://api.themoviedb.org/3',
                  ),
                ),
                TextField(
                  controller: _apiKeyController,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'API Key（v3）',
                    hintText: hasKey ? '已配置，点击重新输入' : '粘贴你的 TMDB API Key（v3）',
                  ),
                ),
                TextField(
                  controller: _apiProxyController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'API 代理（可选）',
                    hintText: '留空为直连；裸域名自动补 /3',
                  ),
                ),
                TextField(
                  controller: _imageProxyController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '图片代理（可选）',
                    hintText: '留空为默认；裸域名自动补 /t/p',
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '已保存的 Key 不会回显，重新输入可覆盖。',
                  style: TextStyle(fontSize: 13, color: context.text2),
                ),
                const SizedBox(height: 4),
                Text(
                  'API 代理会收到你的 Key，请只使用信任的地址。Key 只保存在本机，不会上传。',
                  style: TextStyle(fontSize: 13, color: context.text2),
                ),
              ],
            ),
          ),
          _buildSectionHeader('资料语言与地区'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Column(
              children: [
                _buildDropdownRow(
                  label: '资料语言',
                  value: TmdbConfig.languageOptions
                          .any((e) => e.$1 == _language)
                      ? _language
                      : 'zh-CN',
                  options: TmdbConfig.languageOptions,
                  onChanged: (v) {
                    if (v != null) setState(() => _language = v);
                  },
                ),
                const Divider(height: 1, indent: 0, endIndent: 0),
                _buildDropdownRow(
                  label: '地区',
                  value: TmdbConfig.regionOptions.any((e) => e.$1 == _region)
                      ? _region
                      : 'CN',
                  options: TmdbConfig.regionOptions,
                  onChanged: (v) {
                    if (v != null) setState(() => _region = v);
                  },
                ),
              ],
            ),
          ),
          _buildSectionHeader('首页'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            child: SwitchListTile(
              title: const Text('首页 TMDB 数据',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              subtitle: Text(
                '开启后首页默认使用 TMDB 数据；未填 API Key 时开关无效，首页仍显示豆瓣',
                style: TextStyle(fontSize: 13, color: context.text2),
              ),
              value: _homeEnabled,
              activeColor: AppTheme.pink,
              onChanged: (v) => setState(() => _homeEnabled = v),
            ),
          ),
          _buildSectionHeader('缓存'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('TMDB 首页快照',
                          style: TextStyle(
                              fontSize: 16, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 2),
                      Text(
                        '已缓存 $_tmdbCacheCount 条 · 共 $_tmdbCacheSize',
                        style:
                            TextStyle(fontSize: 13, color: context.text2),
                      ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: _tmdbCacheCount == 0 ? null : _clearTmdbCache,
                  child: const Text('清除'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _pinkButton('保存', _save),
          const SizedBox(height: 12),
          _outlinedButton(
              _testing ? '测试中…' : '保存并测试', _testing ? null : _saveAndTest),
          if (hasKey) ...[
            const SizedBox(height: 12),
            TextButton(
              onPressed: _clearKey,
              child:
                  const Text('清除 API Key', style: TextStyle(color: Colors.red)),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            'TMDB 数据由 themoviedb.org 提供，需自行在 TMDB 网站注册应用获取 API Key（v3）。',
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
        ],
      )),
    );
  }

  Widget _buildDropdownRow({
    required String label,
    required String value,
    required List<(String, String)> options,
    required ValueChanged<String?> onChanged,
  }) {
    return Row(
      children: [
        Expanded(
          child: Text(label,
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        ),
        DropdownButton<String>(
          value: value,
          underline: const SizedBox.shrink(),
          items: options
              .map((e) => DropdownMenuItem<String>(
                    value: e.$1,
                    child: Text(e.$2),
                  ))
              .toList(),
          onChanged: onChanged,
        ),
      ],
    );
  }

  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: context.text2),
      ),
    );
  }

  Widget _pinkButton(String label, VoidCallback? onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppTheme.pink,
          foregroundColor: Colors.white,
          disabledBackgroundColor:
              context.chip,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Text(label,
            style:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _outlinedButton(String label, VoidCallback? onPressed) {
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.pink,
          side: const BorderSide(color: AppTheme.pink),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        child: Text(label,
            style:
                const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      ),
    );
  }
}
