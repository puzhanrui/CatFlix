# 播放失败根因诊断（实测证据）

> 诊断人：主理人齐活林（基于用户提供的两个录屏 + 本地启动猫源实测）
> 日期：2026-11-29
> 结论等级：**确凿**（有 403 vs 200 对照实验）

## 一、背景

用户反馈 v11（TMDB 版）不闪退了，但**播放仍不行**。提供两个录屏：
- 视频1（130s）：「别催了 BieCuiLe」App，展示 TMDB 首页/详情、播放设置（手势/弹幕/倍速/字幕）、猫源配置入口。
- 视频2（83s）：「MiraPlay Pro」，设置页猫源地址为 `https://9280.kstore.spacace/ceshi/index.js.md5`；播放流程为 TMDB 刮削详情（海报/简介/1080P）→ 播放按钮 → 线路「独家1」→ 选集卡片 → 播放。

两款参考 App 都是「TMDB 元数据 + 猫源播放」组合，与 v11 方向一致，差别在**最后一步播放**。

## 二、实测环境

本地用 Node v22 启动猫源 `index.js`（6,643,201 字节，与 App 内嵌同一份），`module.exports={start,stop}`，服务监听 `http://127.0.0.1:9988`。

## 三、关键实测数据

### 3.1 接口路径格式
- 站点 `api` 字段形如 `/spider/libvio/3`（**不带** `nodejs_` 前缀）。
- 正确路径：`POST /spider/{短key}/3/{home|category|detail|search|play}`。
- 带 `nodejs_` 前缀（如 `/spider/nodejs_libvio/3/search`）返回 **404**。
- 结论：`source.key` 带 `nodejs_` 前缀，但 URL 必须用 `site.api`（短 key）。现有代码用 `site.apiPath`，需确认其为短 key 路径。

### 3.2 detail 返回的播放字段（决定性）
以 libvio 站 vod_id=`714893792` 为例：

```
vod_play_from = "BD5播放$$$夸克原画$$$夸克极速$$$迅雷原画"
vod_play_url  = "第01集$libvio:L3cvNzE0ODkzNzkyLTEtMS5odG1s#第02集$...$$$[484.7MB]...mp4$eyJwcm92...$$$..."
```
- 多条线路用 `$$$` 分隔，`from` 与 `url` 一一对应。
- 每条线路内集数用 `#` 分隔，每集格式 `集名$token`。
- token 形如 `libvio:L3cv...`（带站点前缀）或 base64。

### 3.3 play 接口返回（根因所在）
`POST /spider/libvio/3/play` `{flag:"BD5播放", id:"libvio:L3cv..."}` 返回：

```json
{
  "parse": 0,
  "url": "https://v.vimsec.app/2026/fun/10/TANK.CHAIR.S01/TANK.CHAIR.S01E01.mp4",
  "header": {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) ... Chrome/140.0.0.0 ...",
    "Accept": "text/html,...",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
    "Cache-Control": "no-cache",
    "Pragma": "no-cache",
    "Referer": "https://www.libvio.io/",
    "Cookie": "__cdn_verified=1795937109_120036_d169f84cdc203ec45b70ce0d51dc..."
  }
}
```

**关键：返回的 `header`（尤其 Referer=`https://www.libvio.io/` 和 Cookie）是 CDN 防盗链必需的。**

### 3.4 对照实验（铁证）
对同一 URL 发 HEAD 请求：

| 请求 | 结果 |
| --- | --- |
| 不带 header | **403 Forbidden** |
| 带完整 header（Referer+Cookie+UA） | **200，`video/mp4`，Content-Length=508214287** |

## 四、根因结论

现有 Swift 代码存在两处致命缺陷：

1. **`NodeCatClient.playURL()` 只提取 `url`，丢弃了 `header` 字段**（`NodeCatClient.swift:90-101`）。
2. **`PlayerPresenter` 的 Referer 是从播放 URL 的 origin 推导的**（`PlayerPresenter.swift:149-154`，如 `https://v.vimsec.app/`），而非猫源返回的 `https://www.libvio.io/`，且完全没有 Cookie。

结果：播放器直连 CDN 被 403 拒绝 → 黑屏/不能播放。MiraPlay/别催了之所以能播，正是因为它们**把 `/play` 返回的 header 完整透传给了播放器**。

## 五、修复要求（给工程师）

1. **扩展 play 返回模型**：`playURL` 改为返回 `PlayResult { url: String, headers: [String:String] }`，解析 `/play` 响应的 `header` 对象（键名保持原始大小写：User-Agent/Referer/Cookie/Accept 等）。
2. **透传 header 到播放器**：`DetailView.play()` 拿到 `PlayResult` 后，把 headers 一路传到 `PlayerPresenter.present(...)` → `PlayerSession`。
3. **播放器注入 header**：
   - 直连分支：`AVURLAsset(url:options: ["AVURLAssetHTTPHeaderFieldsKey": headers])`，用猫源返回的真实 header（含 Referer/Cookie）。
   - 代理分支：`SecureHLSLoader` 需要支持接收完整 headers（不止 referer），在代理转发请求时注入。
   - **Referer 绝不能再用 URL origin 推导**，优先用猫源返回的 `header.Referer`。
4. **保留容错**：无 header 时回退到现有 UA + origin Referer 行为；header 里的键大小写不敏感匹配。
5. **不改**：engine-boot.js、Node 加载机制、Bundle ID、版本号、显示名（除下述改名）。

## 六、改名要求

- `Info.plist` 的 `CFBundleDisplayName` 从 `catflix` 改回 **`CatFlix`（大写）**。
- **保留** Bundle ID `com.catflix.catflix`（避免与手机上旧版覆盖冲突）。
- 其余版本号（2.0/20）、PRODUCT_NAME（CatFlix）不变。
