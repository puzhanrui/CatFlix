import 'package:flutter/material.dart';

import '../../widgets/theme.dart';
import '../home/home_page.dart' show kDiagVersion;
import '../../widgets/glass_surface.dart';

/// R33 修订版：用户协议静态页（biecuile 设置页「关于」组下的
/// 「用户协议」行）。
///
/// 纯静态文本，CatFlix 自己的措辞，不抄 biecuile 的协议内容；只陈述
/// 本应用真实的做法：不内置任何猫源与内容、不上传观看数据、源配置
/// 页来自用户订阅的源本身。
class UserAgreementPage extends StatelessWidget {
  const UserAgreementPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('用户协议')),
      body: AmbientPage(topInset: true, child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        children: [
          Text(
            'CatFlix $kDiagVersion',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),
          _section('一、服务说明',
              'CatFlix 是一款本地播放工具：把你自己订阅的猫源（JS / JSON / PY）解析为可浏览、可搜索、可播放的媒体列表，并提供 TMDB / 豆瓣公开榜单作为首页参考。'),
          _section('二、内容来源',
              'CatFlix 不内置任何猫源、影片、剧集或播放地址。所有可播内容均来自你自行添加的订阅源，或 TMDB / 豆瓣的公开榜单数据；源站的可用性、内容质量与版权状况由源站负责。'),
          _section('三、账号与隐私',
              'CatFlix 不设账号体系，不收集、不上传你的观看记录与搜索历史。搜索历史、播放进度与脚本缓存只保存在本机，可在「设置 → 数据与存储」中清除。源自带的配置页（如网盘登录）在源引擎提供的本地网页内完成，账号信息由源站处理，不经过 CatFlix 的服务器——CatFlix 没有服务器。'),
          _section('四、合理使用',
              '请仅观看你有权观看的内容，并遵守当地法律法规与源站的使用条款。不要把他人的订阅地址、密钥或账号凭证分享给无关人员。'),
          _section('五、免责',
              'CatFlix 按现状提供，不对第三方源站的中断、失效、内容变更或数据丢失负责。因源站、网络或设备原因造成的播放失败，请先检查订阅源状态与运行日志。'),
          const SizedBox(height: 8),
          Text(
            '继续使用 CatFlix 即表示你已阅读并同意以上条款。',
            style: TextStyle(fontSize: 13, color: context.text2),
          ),
        ],
      )),
    );
  }

  Widget _section(String title, String body) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style:
                  const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Text(body, style: const TextStyle(fontSize: 14, height: 1.6)),
        ],
      ),
    );
  }
}
