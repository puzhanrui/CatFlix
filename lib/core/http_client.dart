import 'dart:io';

import '../api/douban_service.dart';

/// R40 P1：全局 HttpClient 默认 UA。
///
/// 根因（R40 海报审计 curl 实测坐实）：dart:io 的 HttpClient 在请求创建时
/// 就用 `headers.set()` 预置了 `User-Agent: Dart/<ver> (dart:io)`，而
/// Flutter 的 NetworkImage 用 `headers.add()` 追加 UA——追加不是替换，
/// 线上实际发出的是一行折叠双值 UA
/// `Dart/3.12 (dart:io),Mozilla/5.0 (iPhone; …)`，豆瓣图床 WAF 见 Dart
/// 即拒（img9→418，img3/img2→403，响应头自认 `denied by UA ACL = blacklist`）。
/// R38 在 `Image.network(headers:)` 里传 UA 修不到这一步。
///
/// 修法：把 HttpClient 的默认 UA 本身换成与 feed 抓取同一串 iPhone Safari UA
///（DoubanService.userAgent，一字不改）。HttpOverrides.global 对所有经
/// `HttpClient()` 工厂创建的 client 生效，NetworkImage 的内置静态共享
/// client 也是 `HttpClient()` 创建的，因此它预置的 UA 从源头就是干净的
/// iPhone UA；此后 `picHeadersFor`/`_picHeaders` 只留 Referer（Referer 是
/// 必要条件：无 Referer 时任何 UA 都 418，实测证实）。
///
/// 放在 core 层、新文件：douban_service.dart 只依赖 core/config、core/logging、
/// core/models，不反向依赖 core/http_client.dart，无 import 环。
/// main() 第一行执行 `HttpOverrides.global = CatFlixHttpOverrides();`。
class CatFlixHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..userAgent = DoubanService.userAgent;
  }
}
