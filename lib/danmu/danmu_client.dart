import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/logging/app_logger.dart';
import 'danmu_store.dart';

/// R73：弹弹play 兼容弹幕 API 客户端（LogVar 弹幕服务器 /
/// 弹弹play 开放平台共用同一形态）。
///
/// 链路（与 biecuile 测速说明一致：匹配 + 取整集弹幕）：
/// 1. GET {根}/api/v2/search/anime?keyword=片名 → 番剧列表；
/// 2. GET {根}/api/v2/bangumi/{animeId} → 集列表；
/// 3. GET {根}/api/v2/comment/{episodeId}?withRelated=true
/// → 整集弹幕（时间/模式/颜色/文本）。
///
/// 不同服务器（尤其自建 LogVar 类）的字段形态可能有出入，
/// 解析一律宽容：多别名、多层包装（{animes} / {data:{animes}}
/// / {data:[...]} / 裸数组）都认；认不出来就诚实报错，
/// 绝不编造弹幕。源地址含 token：日志只记 host + 条数，
/// 不记地址全文、不记片名。
///
/// stage 日志（verify_app_flow_end_to_end）：
/// - danmu-match：单个源匹配结果（host + 集数命中与否）；
/// - danmu-load：整集弹幕取回（host + 条数）；
/// - danmu-error：单个源失败（host + 失败种类）。
/// 一次真机播放即可从日志看出链停在哪个源、哪一阶段。

/// 一条弹幕。[timeSec] 为片内时间（秒）；[mode] 沿用弹弹play
/// 编号：1–3 滚动、4 底部固定、5 顶部固定、6 逆向滚动
/// （渲染层按滚动处理）；[colorRgb] 为 0xRRGGBB。
class DanmuComment {
const DanmuComment({
required this.timeSec,
required this.mode,
required this.colorRgb,
required this.text,
});

final double timeSec;
final int mode;
final int colorRgb;
final String text;

bool get isTop => mode == 5;
bool get isBottom => mode == 4;
bool get isScroll =>!isTop &&!isBottom;
}

/// 单个源一次完整获取的结果（播放匹配与测速共用）。
class DanmuFetchResult {
const DanmuFetchResult({
required this.source,
required this.comments,
required this.elapsed,
this.matchedLabel,
});

final DanmuSource source;
final List<DanmuComment> comments;
final Duration elapsed;

/// R74：实际匹配到的「番剧名 · 集名」（弹幕面板「选择弹幕」
/// 行副文案展示当前匹配；取不到集名时只有番剧名）。
final String? matchedLabel;
}

/// R74 手动选择：单个源搜索到的一条番剧结果。
class DanmuAnimeOption {
const DanmuAnimeOption({
required this.source,
required this.animeId,
required this.title,
});

final DanmuSource source;
final String animeId;
final String title;
}

/// R74 手动选择：一条番剧下的一集（点选即加载该集弹幕）。
class DanmuEpisodeOption {
const DanmuEpisodeOption({
required this.source,
required this.animeTitle,
required this.episodeId,
required this.episodeTitle,
this.number,
});

final DanmuSource source;
final String animeTitle;
final String episodeId;
final String episodeTitle;
final int? number;

/// 面板副文案/选中回显用的展示名。
String get label =>
episodeTitle.isEmpty ? animeTitle : '$animeTitle · $episodeTitle';
}

/// 面向用户的失败原因（源管理页测速/保存试探、播放页小提示
/// 直接展示 [message]；不含地址全文）。
class DanmuException implements Exception {
const DanmuException(this.message);

final String message;

@override
String toString() => message;
}

class DanmuClient {
DanmuClient({http.Client? client}): _client = client?? http.Client();

final http.Client _client;

static final DanmuClient instance = DanmuClient();

/// 测速固定片目（与 biecuile 说明文案一致）。
static const String speedTestTitle = '凡人修仙传';
static const int speedTestEpisode = 1;

static const Duration _searchTimeout = Duration(seconds: 8);
static const Duration _commentTimeout = Duration(seconds: 30);

/// 内存缓存：同一集重复进播放不重复请求。key 含片名+集数+
/// 已启用源根地址指纹（源增删/改地址/开关变化即失效）；
/// 只存内存、不落盘、不进日志。容量封顶，超了丢最旧。
static final Map<String, DanmuFetchResult> _cache =
<String, DanmuFetchResult>{};
static const int _cacheCap = 8;

static String _cacheKey(
String title, int episode, List<DanmuSource> sources,
{String? altTitle}) {
final fingerprint = sources.map((s) => s.root).join('|').hashCode;
return '$title#${altTitle ?? ''}#$episode#$fingerprint';
}

/// 按源顺序依次匹配、匹配到即停止（biecuile 语义）。
/// 返回 null = 所有已启用源都没匹配到（或匹配到但无弹幕）；
/// 单个源报错不中断，继续试下一个源，失败原因记日志。
/// [episode] 为集号（电影传 1，取匹配番剧的第一集）。
Future<DanmuFetchResult?> fetchForPlayback({
required String title,
required int episode,
String? altTitle,
}) async {
final sources = DanmuStore.instance.enabledSources;
if (sources.isEmpty || title.trim().isEmpty) return null;
final key = _cacheKey(title, episode, sources, altTitle: altTitle);
final cached = _cache[key];
if (cached!= null) {
AppLogger.instance.info(
'[danmu-load] cache hit count=${cached.comments.length}',
screen: '播放',
operation: 'danmu-load',
);
return cached;
}
// R171：日志实证串行试源时一个超时(20s)+一个 502 就
// 全军覆没、根本走不到匹配。改为多源并行竞速：先拿到
// 非空弹幕的源胜出，其余结果忽略；单源失败只记日志。
final completer = Completer<DanmuFetchResult?>();
var remaining = sources.length;
for (final source in sources) {
() async {
try {
final result = await fetchFromSource(
source,
title: title,
episode: episode,
altTitle: altTitle,
);
if (result.comments.isNotEmpty) {
if (!completer.isCompleted) completer.complete(result);
return;
}
AppLogger.instance.info(
'[danmu-match] host=${source.host} matched but 0 comments, next',
screen: '播放',
operation: 'danmu-match',
);
} on DanmuException catch (e) {
AppLogger.instance.warn(
'[danmu-error] host=${source.host} ${e.message}',
screen: '播放',
operation: 'danmu-error',
);
} catch (_) {
// 非预期异常不拖垮竞速，按该源失败处理。
}
remaining--;
if (remaining == 0 && !completer.isCompleted) {
completer.complete(null);
}
}();
}
final winner = await completer.future;
if (winner != null) {
_cache[key] = winner;
while (_cache.length > _cacheCap) {
_cache.remove(_cache.keys.first);
}
}
return winner;
}

/// 单个源跑完整链路（搜索 → 选番 → 选集 → 取弹幕）。
/// 匹配不到番剧/集数时抛 [DanmuException]（message 为
/// 「未匹配到…」类），网络/格式问题抛对应原因。
Future<DanmuFetchResult> fetchFromSource(
DanmuSource source, {
required String title,
required int episode,
String? altTitle,
}) async {
final stopwatch = Stopwatch()..start();
// R134：片名清洗重试——源站标题常带【电视剧】/年份/季集
// 后缀，LogVar 类服务器拿脏标题搜直接返回 0 条（实测
// 「凡人修仙传【电视剧】」0 条、清洗后 7 条）。依次试
// 原名→清洗名，搜到非空即停；日志只记变体序号与条数。
var animes = <_AnimeRef>[];
// R175：标题可能是 YouTube 式完整长标题，或播放列表式
// 通用标题（「播放列表（共208集）」），剧名只在集名里。
// 主标题与集名两边的清洗变体合并去重逐个试。
final variants = <String>[];
for (final v in <String>[
...titleVariants(title, episode: episode),
if (altTitle != null && altTitle.trim().isNotEmpty)
...titleVariants(altTitle, episode: episode),
]) {
if (!variants.contains(v)) variants.add(v);
}
var matchedVariant = variants.isEmpty ? title : variants.first;
for (var i = 0; i < variants.length; i++) {
matchedVariant = variants[i];
animes = await _searchAnime(source, variants[i]);
AppLogger.instance.info(
'[danmu-search] host=${source.host} variant=$i/${variants.length} '
'stripped=${variants.length > 1} '
'results=${animes.length}',
screen: '播放',
operation: 'danmu-search',
);
if (animes.isNotEmpty) break;
}
// R157：同名多版本（动漫/电视剧）不能只取第一个——
// 凡人修仙传动漫 203 集曾匹配到电视剧版。候选按
// 标题贴合+类型+集数可达性评分排序，逐个试集列表，
// 集数对不上的版本跳过；都不行宁可未匹配不挂错。
final candidates = _rankAnimes(animes, matchedVariant, episode);
if (candidates.isEmpty) {
throw const DanmuException('未匹配到该片');
}
_AnimeRef? anime;
_EpisodeRef? picked;
var lastEpisodeCount = 0;
for (final candidate in candidates.take(6)) {
final episodes = await _fetchEpisodes(source, candidate.id);
lastEpisodeCount = episodes.length;
final ep = _pickEpisode(episodes, episode);
if (ep != null) {
anime = candidate;
picked = ep;
break;
}
}
if (anime == null || picked == null) {
throw DanmuException(
'未匹配到该集（想要第$episode集，源里共$lastEpisodeCount集）');
}
AppLogger.instance.info(
'[danmu-match] host=${source.host} matched episodes=$lastEpisodeCount',
screen: '播放',
operation: 'danmu-match',
);
final comments = await _fetchComments(source, picked.id);
stopwatch.stop();
AppLogger.instance.info(
'[danmu-load] host=${source.host} count=${comments.length} '
'elapsedMs=${stopwatch.elapsedMilliseconds}',
screen: '播放',
operation: 'danmu-load',
);
return DanmuFetchResult(
source: source,
comments: comments,
elapsed: stopwatch.elapsed,
matchedLabel: picked.title.isEmpty
? anime.title
: '${anime.title} · ${picked.title}',
);
}

/// R74 手动选择第一步：单个源按关键词搜番剧（面板逐个
/// 已启用源调用、逐源列出；单源失败抛 [DanmuException]，
/// 面板在该源名下展示原因，不中断其它源）。
/// 日志只记 host + 条数，不记关键词、不记地址全文。
Future<List<DanmuAnimeOption>> searchAnimeForManual(
DanmuSource source,
String keyword,
) async {
final animes = await _searchAnime(source, keyword);
AppLogger.instance.info(
'[danmu-manual-search] host=${source.host} results=${animes.length}',
screen: '播放',
operation: 'danmu-manual-search',
);
return animes
.map((a) => DanmuAnimeOption(
source: source, animeId: a.id, title: a.title))
.toList();
}

/// R74 手动选择第二步：取一条番剧的集列表。
Future<List<DanmuEpisodeOption>> fetchEpisodesForManual(
DanmuAnimeOption anime,
) async {
final episodes = await _fetchEpisodes(anime.source, anime.animeId);
AppLogger.instance.info(
'[danmu-manual-episodes] host=${anime.source.host} '
'episodes=${episodes.length}',
screen: '播放',
operation: 'danmu-manual-episodes',
);
return episodes
.map((e) => DanmuEpisodeOption(
source: anime.source,
animeTitle: anime.title,
episodeId: e.id,
episodeTitle: e.title,
number: e.number,
))
.toList();
}

/// R74 手动选择第三步：加载选中集的整集弹幕替换当前。
Future<DanmuFetchResult> fetchEpisodeForManual(
DanmuEpisodeOption episode,
) async {
final stopwatch = Stopwatch()..start();
final comments =
await _fetchComments(episode.source, episode.episodeId);
stopwatch.stop();
AppLogger.instance.info(
'[danmu-manual-pick] host=${episode.source.host} '
'count=${comments.length} '
'elapsedMs=${stopwatch.elapsedMilliseconds}',
screen: '播放',
operation: 'danmu-manual-pick',
);
return DanmuFetchResult(
source: episode.source,
comments: comments,
elapsed: stopwatch.elapsed,
matchedLabel: episode.label,
);
}

/// R74：手动选中的结果回填自动匹配缓存——同一集退出再进
/// 仍是手动选的那条，不被自动匹配覆盖（源列表变化后
/// 指纹失效，自动重新匹配）。
void rememberManualPick({
required String title,
required int episode,
required DanmuFetchResult result,
}) {
final sources = DanmuStore.instance.enabledSources;
if (sources.isEmpty || result.comments.isEmpty) return;
_cache[_cacheKey(title, episode, sources)] = result;
while (_cache.length > _cacheCap) {
_cache.remove(_cache.keys.first);
}
}

/// 保存前试探（编辑弹幕源页）：调一次搜索接口确认可用。
/// 成功返回 null；失败返回面向用户的错误文案（不保存）。
/// 搜索结构可解析即算可用（哪怕结果为空——服务器活着、
/// 形态对，片目匹配是播放时的事）。
Future<String?> probe(String root) async {
final probeSource = DanmuSource(
id: 'probe',
name: '',
root: root,
type: DanmuSourceType.logvar,
);
try {
await _searchAnime(probeSource, speedTestTitle);
return null;
} on DanmuException catch (e) {
return e.message;
}
}

// ---- 三个接口 ----

Future<List<_AnimeRef>> _searchAnime(
DanmuSource source, String title) async {
final uri = Uri.parse('${source.root}/api/v2/search/anime')
.replace(queryParameters: <String, String>{'keyword': title});
final decoded = await _getJson(uri, _searchTimeout);
final list = _extractList(decoded, const <String>['animes', 'anime']);
if (list == null) {
throw const DanmuException('返回格式无法识别');
}
final refs = <_AnimeRef>[];
for (final item in list) {
if (item is! Map) continue;
final id = _pickString(item, const <String>['animeId', 'id', 'bangumiId']);
if (id == null || id.isEmpty) continue;
final name =
_pickString(item, const <String>['animeTitle', 'title', 'name'])??
'';
refs.add(_AnimeRef(id: id, title: name));
}
return refs;
}

Future<List<_EpisodeRef>> _fetchEpisodes(
DanmuSource source, String animeId) async {
final uri = Uri.parse(
'${source.root}/api/v2/bangumi/${Uri.encodeComponent(animeId)}');
final decoded = await _getJson(uri, _searchTimeout);
// 形态：{bangumi:{episodes:[...]}} / {episodes:[...]} /
// {data:{episodes:[...]}} / {data:[...]} / 裸数组。
var list = _extractList(decoded, const <String>['episodes', 'episode']);
if (list == null && decoded is Map) {
for (final wrapKey in const <String>['bangumi', 'data']) {
final inner = decoded[wrapKey];
if (inner is Map) {
list = _extractList(inner, const <String>['episodes', 'episode']);
if (list!= null) break;
}
}
}
if (list == null) {
throw const DanmuException('返回格式无法识别');
}
final refs = <_EpisodeRef>[];
for (final item in list) {
if (item is! Map) continue;
final id =
_pickString(item, const <String>['episodeId', 'id', 'commentId']);
if (id == null || id.isEmpty) continue;
final title = _pickString(
item, const <String>['episodeTitle', 'title', 'name'])??
'';
final number = _pickInt(
item, const <String>['episodeNumber', 'number', 'episode']);
refs.add(_EpisodeRef(id: id, title: title, number: number));
}
return refs;
}

Future<List<DanmuComment>> _fetchComments(
DanmuSource source, String episodeId) async {
final uri = Uri.parse(
'${source.root}/api/v2/comment/${Uri.encodeComponent(episodeId)}')
.replace(queryParameters: const <String, String>{
'withRelated': 'true',
});
final decoded = await _getJson(uri, _commentTimeout);
final list =
_extractList(decoded, const <String>['comments', 'comment', 'data']);
if (list == null) {
throw const DanmuException('返回格式无法识别');
}
final comments = <DanmuComment>[];
for (final item in list) {
final comment = _parseComment(item);
if (comment!= null) comments.add(comment);
}
comments.sort((a, b) => a.timeSec.compareTo(b.timeSec));
return comments;
}

/// 单条弹幕宽容解析。弹弹play 原生形态：
/// {"p":"时间,模式,颜色,用户id","m":"文本"}；
/// 部分自建服务器用展开字段 time/mode/color/text（或
/// content/message）。两种都认，认不出返回 null 跳过。
DanmuComment? _parseComment(Object? item) {
if (item is! Map) return null;
final text =
_pickString(item, const <String>['m', 'text', 'content', 'message']);
if (text == null || text.trim().isEmpty) return null;
double? timeSec;
var mode = 1;
var colorRgb = 0xFFFFFF;
final p = item['p'];
if (p is String && p.isNotEmpty) {
final parts = p.split(',');
if (parts.isNotEmpty) timeSec = double.tryParse(parts[0].trim());
if (parts.length > 1) {
mode = int.tryParse(parts[1].trim())?? mode;
}
if (parts.length > 2) {
colorRgb = int.tryParse(parts[2].trim())?? colorRgb;
}
}
timeSec??= _pickDouble(
item, const <String>['time', 'timeSec', 'progress', 'offset']);
if (timeSec == null || timeSec < 0) return null;
mode = _pickInt(item, const <String>['mode', 'type'])?? mode;
colorRgb = _pickInt(item, const <String>['color', 'colorRgb'])?? colorRgb;
return DanmuComment(
timeSec: timeSec,
mode: mode,
colorRgb: colorRgb & 0xFFFFFF,
text: text,
);
}

// ---- 匹配挑选 ----

/// 选番：标题规范化后完全相等优先，其次互相包含，最后
/// 取第一个（服务器已按关键词相关性排序）。空列表 null。
_AnimeRef? _pickAnime(List<_AnimeRef> animes, String title) {
if (animes.isEmpty) return null;
final wanted = _normalizeTitle(title);
for (final anime in animes) {
if (_normalizeTitle(anime.title) == wanted) return anime;
}
for (final anime in animes) {
final candidate = _normalizeTitle(anime.title);
if (candidate.isNotEmpty &&
(candidate.contains(wanted) || wanted.contains(candidate))) {
return anime;
}
}
return animes.first;
}

/// R157 候选评分：标题完全相等最高、包含次之；集数大
/// （>60）时动漫/动画加分、电视剧/真人/综艺扣分，
/// 集数小反之不扣；年份新不加分（电视剧版常带新年份
/// 排前面）。同分保持服务器原序。
List<_AnimeRef> _rankAnimes(
List<_AnimeRef> animes, String title, int episode) {
final wanted = _normalizeTitle(title);
int score(_AnimeRef a) {
final candidate = _normalizeTitle(a.title);
var value = 0;
if (candidate == wanted) {
value += 100;
} else if (candidate.contains(wanted) || wanted.contains(candidate)) {
value += 60;
}
if (episode > 60) {
if (a.title.contains('动漫') || a.title.contains('动画')) value += 40;
if (a.title.contains('电视剧') ||
a.title.contains('真人') ||
a.title.contains('综艺')) {
value -= 80;
}
}
return value;
}
final indexed = <(int, _AnimeRef)>[
for (var i = 0; i < animes.length; i++) (i, animes[i]),
];
indexed.sort((a, b) {
final byScore = score(b.$2).compareTo(score(a.$2));
return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
});
return indexed.map((e) => e.$2).toList();
}

/// 选集：集号字段相等 → 集标题里解析出的集号相等 →
/// 列表下标 episode-1（集列表通常按集序）→ 只有一集时
/// 用那一集（电影）。都不行返回 null（诚实未匹配，
/// 不拿错集弹幕糊弄）。
_EpisodeRef? _pickEpisode(List<_EpisodeRef> episodes, int episode) {
if (episodes.isEmpty) return null;
for (final ep in episodes) {
if (ep.number == episode) return ep;
}
for (final ep in episodes) {
if (parseEpisodeNumber(ep.title) == episode) return ep;
}
if (episode >= 1 && episode <= episodes.length) {
return episodes[episode - 1];
}
if (episodes.length == 1) return episodes.first;
return null;
}

/// 从集名解析集号：「第12集」「EP12」「E12」「12」「第12话」
/// 等。解析不出返回 null（调用方决定兜底）。
static int? parseEpisodeNumber(String? episodeName) {
if (episodeName == null) return null;
final text = episodeName.trim();
if (text.isEmpty) return null;
final patterns = <RegExp>[
RegExp(r'第\s*(\d+)\s*[集话回]'),
RegExp(r'[Ee][Pp]?\s*(\d+)'),
RegExp(r'^(\d+)$'),
RegExp(r'(\d+)\s*$'),
// R157：集名常是「203 4K [2.21GB]」——集号在开头、
// 后面跟画质/大小，旧模式全落空退回列表下标+1，
// 203 集被当第 8 集。取开头独立数字，或画质词前数字。
RegExp(r'^(\d{1,4})(?:\s|[-_·・:：])'),
RegExp(r'(\d{1,4})\s*(?:4K|1080[Pp]|720[Pp]|2160[Pp])'),
];
for (final pattern in patterns) {
final match = pattern.firstMatch(text);
if (match!= null) {
final value = int.tryParse(match.group(1)!);
if (value!= null && value > 0) return value;
}
}
return null;
}

static String _normalizeTitle(String title) => title
.toLowerCase()
.replaceAll(RegExp(r'[\s　·・:：\-—_\[\]()（）]'), '');

/// R134：搜索标题变体（原名优先，清洗名兜底，去重封顶 3）。
/// 清洗：去【…】/[…] 尾缀、(年份)/（…）尾缀、末尾
/// 第X季/第X集/SxxExx/EPx、画质与来源词（4K/国语/中字等）。
static List<String> titleVariants(String title, {int episode = 0}) {
final out = <String>[];
void add(String v) {
final t = v.trim();
if (t.length < 2) return;
// 纯集号/纯数字不是片名，搜了只会白费一次请求。
if (RegExp(r'^(第\s*\d+\s*[集话回]|\d+)$').hasMatch(t)) return;
if (!out.contains(t)) out.add(t);
}

final raw = title.trim();
// R175：YouTube 式长标题「《凡人修仙传》第204话：慕兰之战28
// 【玄幻 | 热血…】」——剧名在《》里，旧清洗只去【】、
// 第X话不在末尾剥不掉，整串搜弹幕库 0 条（2027-01-01
// 日志实证「未匹配到该片」）。《》内剧名优先试。
final book = RegExp(r'《([^》]{2,30})》').firstMatch(raw);
if (book != null) add(book.group(1)!);
// 去【…】/[…] 后，在集号标记处截断：标记前就是剧名
// （「凡人修仙传 第204话：…」「斗破苍穹 EP12 …」）。
var core = raw.replaceAll(RegExp(r'【[^】]*】'), '');
core = core.replaceAll(RegExp(r'\[[^\]]*\]'), '');
final epMark = RegExp(
r'(第\s*\d+\s*[集话回]|[Ee][Pp]\s*\d+|[Ss]\d{1,2}[Ee]\d{1,3})')
.firstMatch(core);
if (epMark != null && epMark.start > 0) {
core = core.substring(0, epMark.start);
}
core = core
.replaceAll(RegExp(r'[《》「」『』]'), '')
.replaceAll(RegExp(r'[\s\-—_·・:：|]+$'), '')
.trim();
add(core);

add(title);
var cleaned = title.trim();
cleaned = cleaned.replaceAll(RegExp(r'【[^】]*】'), '');
cleaned = cleaned.replaceAll(RegExp(r'\[[^\]]*\]'), '');
cleaned = cleaned.replaceAll(
RegExp(r'[（(]\s*(19|20)\d{2}\s*[)）]'), '');
cleaned = cleaned.replaceAll(
RegExp(r'\s*(第\s*[0-9一二三四五六七八九十]+\s*[季集话回]|'
r'[Ss]\d{1,2}([Ee]\d{1,3})?|[Ee][Pp]?\d{1,3})\s*$'),
'');
cleaned = cleaned.replaceAll(
RegExp(r'\s*(4K|1080[Pp]|720[Pp]|国语|粤语|中字|字幕|'
r'蓝光|高清|超清|完结|更新至.*)$'),
'');
// R149：剥离裸集数后缀——源站标题常是「凡人修仙传 203」，
// 带集数搜弹幕库 0 条，纯番名才能搜到，再按集数对集。
// 先剥与当前集号相同的尾数（无分隔符也剥），再剥分隔符
// 后的 1-4 位尾数；番名本身带数字且无分隔符时不动。
if (episode > 0) {
final epStripped = cleaned.replaceAll(
RegExp('\\s*[-_·・:：]?\\s*0*$episode\\s*\$'), '');
if (epStripped.trim().length >= 2) cleaned = epStripped;
}
cleaned = cleaned.replaceAll(
RegExp(r'[\s\-_·・:：]\d{1,4}\s*$'), '');
cleaned = cleaned.replaceAll(RegExp(r'[\s\-—_·・:：]+$'), '');
add(cleaned);
// 含冒号/斜杠的长标题再试主标题段。
final head = cleaned.split(RegExp(r'[:：/]')).first;
add(head);
return out.take(5).toList();
}

// ---- HTTP 与宽容提取 ----

Future<Object?> _getJson(Uri uri, Duration timeout) async {
// R171：5xx/超时多为源站瞬时抖动（日志 502 实证），
// GET 幂等，短等后重试一次再判失败。
try {
return await _getJsonOnce(uri, timeout);
} on DanmuException catch (e) {
final retryable = e.message.contains('HTTP 5') ||
e.message.contains('连接超时');
if (!retryable) rethrow;
await Future<void>.delayed(const Duration(milliseconds: 800));
return _getJsonOnce(uri, timeout);
}
}

Future<Object?> _getJsonOnce(Uri uri, Duration timeout) async {
final http.Response resp;
try {
resp = await _client.get(uri, headers: const <String, String>{
'accept': 'application/json',
}).timeout(timeout);
} on TimeoutException {
throw const DanmuException('连接超时');
} on SocketException {
throw const DanmuException('无法连接到服务器');
} on http.ClientException {
throw const DanmuException('无法连接到服务器');
} on HandshakeException {
throw const DanmuException('无法连接到服务器（证书错误）');
}
if (resp.statusCode == 401 || resp.statusCode == 403) {
throw DanmuException('服务器拒绝访问（HTTP ${resp.statusCode}，地址/token 可能不对）');
}
if (resp.statusCode!= 200) {
throw DanmuException('服务器返回 HTTP ${resp.statusCode}');
}
try {
return jsonDecode(utf8.decode(resp.bodyBytes));
} catch (_) {
throw const DanmuException('返回格式无法识别');
}
}

/// 从多种包装形态里抽列表：裸数组 / {key:[...]} /
/// {data:{key:[...]}} / {data:[...]}。抽不到返回 null
/// （与「抽到空列表」区分：前者是格式问题，后者是没结果）。
List<dynamic>? _extractList(Object? decoded, List<String> keys) {
if (decoded is List) return decoded;
if (decoded is Map) {
for (final key in keys) {
final value = decoded[key];
if (value is List) return value;
}
final data = decoded['data'];
if (data is List) return data;
if (data is Map) {
for (final key in keys) {
final value = data[key];
if (value is List) return value;
}
}
}
return null;
}

String? _pickString(Map<dynamic, dynamic> map, List<String> keys) {
for (final key in keys) {
final value = map[key];
if (value is String && value.isNotEmpty) return value;
if (value is num) return value.toString();
}
return null;
}

int? _pickInt(Map<dynamic, dynamic> map, List<String> keys) {
for (final key in keys) {
final value = map[key];
if (value is int) return value;
if (value is num) return value.toInt();
if (value is String) {
final parsed = int.tryParse(value.trim());
if (parsed!= null) return parsed;
}
}
return null;
}

double? _pickDouble(Map<dynamic, dynamic> map, List<String> keys) {
for (final key in keys) {
final value = map[key];
if (value is num) return value.toDouble();
if (value is String) {
final parsed = double.tryParse(value.trim());
if (parsed!= null) return parsed;
}
}
return null;
}
}

class _AnimeRef {
const _AnimeRef({required this.id, required this.title});

final String id;
final String title;
}

class _EpisodeRef {
const _EpisodeRef({required this.id, required this.title, this.number});

final String id;
final String title;
final int? number;
}
