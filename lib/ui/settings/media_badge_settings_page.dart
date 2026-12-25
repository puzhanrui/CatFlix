import 'package:flutter/material.dart';

import '../../core/app_toast.dart';
import '../../player/media_badge.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';

/// R43：媒体徽章设置页（设置 → 通用 → 媒体徽章）。
///
/// 对标 biecuile 的媒体徽章页（用户 2026-12-08 截图）：标题 + 右上
/// 粉色 +；「显示」组四开关；「徽章包」组；说明文；「效果预览」组。
///
/// 与参考 App 的差异（诚实映射，不伪造）：
/// - 参考 App 内置 Obsidian 离线图标包，CatFlix 没有内置图标素材，
///   内置包是纯文字徽章，不做假的 Obsidian 行。
/// - 导入包走用户输入的 JSON 地址（点右上角 +），图标下载到沙盒
///   后离线可用；长按导入包可更新或删除。
class MediaBadgeSettingsPage extends StatefulWidget {
  const MediaBadgeSettingsPage({super.key});

  @override
  State<MediaBadgeSettingsPage> createState() =>
      _MediaBadgeSettingsPageState();
}

class _MediaBadgeSettingsPageState extends State<MediaBadgeSettingsPage> {
  /// 效果预览的示例资源名（自构造，仅用于演示解析效果；
  /// 徽章与大小/码率行全部由真实解析器 nameBadgeLabels 生成）。
  static const String _previewSampleName =
      'Movie.2024.2160p.WEB-DL.HDR.Atmos.28.00GB.25.0Mbps';

  bool _busy = false;

  @override
  void initState() {
    super.initState();
    MediaBadgeSettings.instance.addListener(_onSettingsChanged);
  }

  @override
  void dispose() {
    MediaBadgeSettings.instance.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (mounted) setState(() {});
  }

  void _toast(String text, {bool isError = false}) {
    if (!mounted) return;
    showAppToast(context, text, isError: isError);
  }

  Future<void> _importFromDialog() async {
    if (_busy) return;
    final controller = TextEditingController();
    final url = await showDialog<String>(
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
        title: const Text('导入徽章包'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              keyboardType: TextInputType.url,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '徽章包 JSON 地址',
                hintText: 'https://example.com/badges.json',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '导入时会下载全部图标，完成后离线可用。',
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('导入', style: TextStyle(color: AppTheme.pink)),
          ),
        ],
      ),
    );
    controller.dispose();
    if (url == null || url.isEmpty || !mounted) return;
    await _runBusy(
      () => MediaBadgeSettings.instance.importPack(url),
      successText: (pack) => '已导入徽章包「${pack.name}」',
    );
  }

  Future<void> _updatePack(MediaBadgePack pack) async {
    if (_busy) return;
    await _runBusy(
      () => MediaBadgeSettings.instance.updatePack(pack),
      successText: (updated) => '已更新徽章包「${updated.name}」',
    );
  }

  Future<void> _deletePack(MediaBadgePack pack) async {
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
        title: const Text('删除徽章包'),
        content: Text('删除「${pack.name}」及其已下载的图标？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await MediaBadgeSettings.instance.deletePack(pack);
    _toast('已删除徽章包「${pack.name}」');
  }

  /// 导入/更新的统一忙碌态 + 结果 toast；失败信息来自核心层
  /// 抛出的 FormatException（已是可直接展示的文案）。
  Future<void> _runBusy(
    Future<MediaBadgePack> Function() action, {
    required String Function(MediaBadgePack pack) successText,
  }) async {
    setState(() => _busy = true);
    try {
      final pack = await action();
      _toast(successText(pack));
    } on FormatException catch (e) {
      _toast(e.message, isError: true);
    } catch (_) {
      _toast('操作失败，未保存任何内容', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showPackActions(MediaBadgePack pack) {
    showModalBottomSheet<void>(
      context: context,
      // R46：原框架默认实心 sheet 改毛玻璃；浅色保持 lightSurface
      // 实心（GlassSurface 是深色罩，浅色黑字会不可读）。
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final content = SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('更新'),
              subtitle: const Text('重新下载 JSON 与全部图标'),
              onTap: () {
                Navigator.of(ctx).pop();
                _updatePack(pack);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: const Text('删除', style: TextStyle(color: Colors.red)),
              onTap: () {
                Navigator.of(ctx).pop();
                _deletePack(pack);
              },
            ),
          ],
        ),
        );
        if (!ctx.isDark) {
          return Container(
            decoration: BoxDecoration(
              color: ctx.surface,
              borderRadius:
                  BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: content,
          );
        }
        return GlassSurface(
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
          tintOpacity: 0.42,
          child: content,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = MediaBadgeSettings.instance;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('媒体徽章'),
        actions: [
          IconButton(
            icon: _busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppTheme.pink,
                    ),
                  )
                : const Icon(Icons.add, color: AppTheme.pink),
            tooltip: '导入徽章包',
            onPressed: _busy ? null : _importFromDialog,
          ),
        ],
      ),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _buildSectionHeader('显示'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _switchRow(
                  title: '启用媒体徽章',
                  value: settings.enabled,
                  onChanged: settings.setEnabled,
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _switchRow(
                  title: '在播放器中显示',
                  value: settings.showInPlayer,
                  onChanged:
                      settings.enabled ? settings.setShowInPlayer : null,
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _switchRow(
                  title: '随播放控件显示或隐藏',
                  subtitle: '关闭后徽章一直留在画面上',
                  value: settings.followControls,
                  onChanged:
                      settings.enabled ? settings.setFollowControls : null,
                ),
                const Divider(height: 1, indent: 16, endIndent: 16),
                _switchRow(
                  title: '在资源卡片中显示',
                  value: settings.showOnCards,
                  onChanged:
                      settings.enabled ? settings.setShowOnCards : null,
                ),
              ],
            ),
          ),
          _buildSectionHeader('徽章包'),
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _packRow(
                  name: '内置徽章',
                  subtitle: '分辨率、HDR、音频规格（文字徽章）',
                  selected: settings.isBuiltinPack,
                  onTap: () => settings.setPackId(kBuiltinBadgePackId),
                ),
                for (final pack in settings.packs) ...[
                  const Divider(height: 1, indent: 16, endIndent: 16),
                  _packRow(
                    name: pack.name,
                    subtitle: pack.url,
                    selected: settings.packId == pack.id,
                    onTap: () => settings.setPackId(pack.id),
                    onLongPress: () => _showPackActions(pack),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '点右上角 + 输入徽章包 JSON 地址导入，导入时会下载全部图标，'
              '完成后离线可用；长按导入的徽章包可更新或删除。',
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
          ),
          _buildSectionHeader('效果预览'),
          _buildPreview(settings),
        ],
      )),
    );
  }

  Widget _switchRow({
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return SwitchListTile(
      title: Text(
        title,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
      ),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle,
              style: TextStyle(fontSize: 13, color: context.text2),
            ),
      value: value,
      activeColor: AppTheme.pink,
      onChanged: onChanged,
    );
  }

  Widget _packRow({
    required String name,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
  }) {
    return ListTile(
      title: Text(
        name,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 13, color: context.text2),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: selected
          ? const Icon(Icons.check, color: AppTheme.pink)
          : Icon(Icons.chevron_right, color: context.text3),
      onTap: onTap,
      onLongPress: onLongPress,
    );
  }

  /// 效果预览：示例名经真实解析器生成徽章行；大小/码率单独成行
  /// （对标参考预览卡的「WEB-DL / 28.00 GB · 25.0 Mbps」）。
  /// 总开关关闭时显示已关闭状态，不展示徽章。
  Widget _buildPreview(MediaBadgeSettings settings) {
    final labels = nameBadgeLabels(_previewSampleName);
    // 大小/码率标签形如「28.00 GB」「25.0 Mbps」；注意 4K/2K
    // 也以数字开头，必须按单位区分，不能只看首字符。
    final sizeBitratePattern =
        RegExp(r'^\d+(?:\.\d+)?\s(?:TB|GB|MB|Mbps|Kbps)$');
    final sizeBitrate =
        labels.where((l) => sizeBitratePattern.hasMatch(l)).toList();
    final badgeLabels =
        labels.where((l) => !sizeBitratePattern.hasMatch(l)).toList();
    return Container(
      decoration: BoxDecoration(
        color: context.surface,
        borderRadius: BorderRadius.circular(20),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!settings.enabled)
            Text(
              '媒体徽章已关闭',
              style: TextStyle(fontSize: 14, color: context.text2),
            )
          else ...[
            // 预览底用深色块，贴近播放画面/卡片上的实际观感。
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MediaBadgeRow(labels: badgeLabels),
                  if (sizeBitrate.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      sizeBitrate.join(' · '),
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          Text(
            '示例解析：$_previewSampleName',
            style: TextStyle(fontSize: 12, color: context.text2),
          ),
        ],
      ),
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
}
