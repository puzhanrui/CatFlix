import 'package:flutter/material.dart';

import '../../api/tmdb_config.dart';
import '../../services/trakt/trakt_service.dart';
import '../../widgets/theme.dart';
import '../tmdb/tmdb_settings_page.dart';
import '../trakt/trakt_settings_page.dart';
import '../../widgets/glass_surface.dart';

/// R41：账号管理容器页（设置 → 账号与服务 → 账号管理）。
///
/// 对标 biecuile 的账号管理页，但只放 CatFlix 真实有的两行：
/// TMDB 与 Trakt。biecuile 的服务代理 / 字幕网站 / MDBList /
/// 短剧追更 / Bangumi / 豆瓣登录在 CatFlix 没有对应功能，一律不放，
/// 不做死行。
class AccountManagementPage extends StatefulWidget {
  const AccountManagementPage({super.key});

  @override
  State<AccountManagementPage> createState() => _AccountManagementPageState();
}

class _AccountManagementPageState extends State<AccountManagementPage> {
  @override
  void initState() {
    super.initState();
    TmdbConfig.instance.addListener(_onChanged);
    TraktService.instance.addListener(_onChanged);
  }

  @override
  void dispose() {
    TmdbConfig.instance.removeListener(_onChanged);
    TraktService.instance.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final tmdb = TmdbConfig.instance;
    final trakt = TraktService.instance;
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('账号管理')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Container(
            decoration: BoxDecoration(
              color: context.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              children: [
                _buildRow(
                  color: const Color(0xFF01B4E4),
                  icon: Icons.movie,
                  title: 'TMDB',
                  subtitle: '影片资料、海报与推荐',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        tmdb.hasApiKey ? '已配置' : '未填写',
                        style:
                            TextStyle(fontSize: 13, color: context.text2),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.chevron_right, color: context.text3),
                    ],
                  ),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const TmdbSettingsPage()),
                  ),
                ),
                const Divider(height: 1, indent: 72, endIndent: 0),
                _buildRow(
                  color: AppTheme.pink,
                  icon: Icons.sync,
                  title: 'Trakt 账号',
                  subtitle: '追剧同步与播出日历',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        trakt.isLoggedIn
                            ? (trakt.username ?? '已登录')
                            : '未登录',
                        style:
                            TextStyle(fontSize: 13, color: context.text2),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.chevron_right, color: context.text3),
                    ],
                  ),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const TraktSettingsPage()),
                  ),
                ),
              ],
            ),
          ),
        ],
      )),
    );
  }

  Widget _buildRow({
    required Color color,
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget trailing,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration:
                  BoxDecoration(color: color, shape: BoxShape.circle),
              child: Icon(icon, color: Colors.white, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: context.text2),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            trailing,
          ],
        ),
      ),
    );
  }
}
