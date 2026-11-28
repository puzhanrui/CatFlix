# RexCat — iOS 15 兼容的 REX 风格猫源播放器

一个用**纯原生 SwiftUI** 写的猫源影视播放器，界面参考 REX 聚合媒体播放器：
顶部胶囊导航、沉浸式剧照首页、横向海报墙、详情页播放大按钮、观影统计卡片。
**关键**：代码只使用了 iOS 15 就存在的 API，**没有**用任何 iOS 16 专属组件
（没有 `NavigationStack` / `Grid` / `AnyLayout` / `PresentationDetent`），
所以能在 **iOS 15.3 的巨魔设备**上正常运行——这正是原来 ReelFlow 在 15.3 闪退的原因。

## 功能
- 目录：剧照轮播首页 + 多分类横向海报墙 + 分类目录网格
- 清单：收藏、待看、观影统计、类型分布、观看历史
- 播放器：继续观看、进度记录、系统 `AVPlayer`（mp4 / m3u8）
- 搜索：全屏搜索页，结果海报墙
- 详情：全屏剧照、简介、线路切换、选集、收藏/待看
- 源管理：粘贴 JSON、单个 `.js`/`.js.md5`/接口地址、订阅地址导入；切换/删除
- 外观：跟随系统 / 浅色 / 深色
- 已关闭 ATS（`NSAllowsArbitraryLoads`），可直接访问 http 的猫源接口

## 猫源格式
App 自动识别两种猫源（按 `api` 地址后缀判断）：

### 1) 苹果CMS v10 接口源（JSON HTTP 接口）
`api` 指向 `.../api.php/provide/vod` 这类地址。形如：
```json
{
  "key": "mysrc",
  "name": "我的猫源",
  "api": "https://你的域名/api.php/provide/vod",
  "searchable": 1
}
```
App 会自动拼接三个接口：
- 列表：`{api}?ac=list&t={分类}&pg={页码}`
- 详情：`{api}?ac=detail&ids={id}`
- 搜索：`{api}?ac=search&wd={关键词}&pg=1`

> 注意：只支持标准苹果CMS v10 直链源。需要 JS 爬虫 / spider / drpy 解析的源
> （返回的是加密或需要本地解析的地址）本版暂不支持，播放地址必须是
> `mp4` / `m3u8` 这类系统能直接播放的链接。

### 2) JS 爬虫源（猫影视 / 影视仓系，`.js` / `.js.md5`）
`api` 指向一个 JS 文件（如 `https://域名/cat/index.js` 或 `...index.js.md5`）。
App 会用 iOS 原生 **JavaScriptCore** 引擎下载并运行该脚本，调用标准的
CatVod / drpy 接口：`homeContent()` / `categoryContent()` / `detailContent()` /
`searchContent()` / `playerContent()`，宿主向 JS 注入：`print` / `request`(同步) /
`fetch` / `base64` / `md5`。

```json
{"key":"jssrc","name":"JS猫源","api":"https://域名/path/index.js"}
```

> 这类源**无需后端 API 公开暴露**，脚本在手机本地执行，靠 `request`/`fetch` 去抓目标站。
> 但要求脚本是**能在 JS 引擎里跑的正规小爬虫**（影视仓/猫影视分享的那种）。
> 若脚本本身是 **Node.js 服务端程序**（依赖 `process`/`Buffer`/`require` 等 Node 内置），
> 则无法在手机上运行——参见下面的「关于 kstore 源」。

## 关于 kstore 源（重要）
`https://9280.kstore.vip/cat/index.js.md5` 这类链接，下载到的 `index.js` 是
**一整套 Node.js 服务端聚合程序**（导出 `start/stop`、依赖 `process`/`Buffer`/
`require`、内含 B站解析与 undici/ajv/fastify）。它**不是**客户端爬虫，无法在
iOS 的 JavaScriptCore 中执行；它内部的 `/api/mw-movie/...` 接口后端也没有挂在该
公开主机上（全部 404）。所以这类「Node 服务端源」目前**无法**在 CatFlix 中使用。
请使用正规的、能在 JS 引擎跑的猫源爬虫脚本（通常只有几十 KB，而非几 MB 的 Node 包）。

## JS 源的已知限制
- 宿主只注入了 `request`/`fetch`/`print`/`base64`/`md5`。依赖 drpy 的
  `pdfh`/`pdfa`/`pdfl` HTML 解析助手的脚本暂不支持（需后续补充 HTML 解析器）。
- 播放依赖系统 `AVPlayer`，`playerContent` 返回的地址必须是 `mp4`/`m3u8` 等原生格式。

## 如何编译成 IPA（需要一台 Mac + Xcode 14/15）
1. 把整个 `CatFlix` 文件夹拷到 Mac。
2. 双击 `CatFlix.xcodeproj` 用 Xcode 打开。
   - 如果生成的工程在你的 Xcode 版本打不开（极少数情况），用下面的「手动建工程」兜底。
3. 选中 `CatFlix` target → **Signing & Capabilities**：
   - 选一个 Team（没有付费账号就用免费 Apple ID，能签 7 天）。
   - 把 `Bundle Identifier` 改成你自己的，比如 `com.yourname.catflix`。
4. 顶部设备选 **Any iOS Device (arm64)**（或插上你的手机）。
5. 菜单 **Product → Archive** → 成功后 **Distribute App → Development / Ad Hoc** → 导出 `.ipa`。
6. 把 `.ipa` 用 **TrollStore** 安装即可（TrollStore 无视签名，随便装）。

### 没有 Mac / 不想 Archive 的更简单方式
- 用数据线把手机连上 Mac，Xcode 里直接选你的设备 → **Product → Run** 就能装上去跑
  （免费账号签名的 App 每 7 天需重签，适合测试）。
- 想长期用就走上面的 Archive → TrollStore 路线。

## 手动建工程（兜底，100% 可用）
如果自动生成的 `CatFlix.xcodeproj` 在你那边有问题，手动来一遍也很快：
1. Xcode → New Project → iOS → App，Interface 选 **SwiftUI**，Language 选 **Swift**。
2. 把 `CatFlix/` 目录下的 11 个 `.swift` 和 `Info.plist` 拖进工程。
3. Target → General → Minimum Deployments 设为 **15.0**。
4. Target → Build Settings → `Info.plist File` 指向你拖进来的 `Info.plist`，
   并关闭 `Generate Info.plist File`。
5. 设好 Bundle ID 和签名，编译即可。

## 代码说明
| 文件 | 作用 |
|---|---|
| `CatFlixApp.swift` | 程序入口，注入 `SourceManager` |
| `Models.swift` | 数据模型 + `parsePlayUrl` 解析播放地址 |
| `SourceManager.swift` | 猫源的增删改查 + UserDefaults 持久化 |
| `ApiService.swift` | 封装 list / detail / search 三个接口 |
| `ContentView.swift` | 底部四个 Tab |
| `HomeView.swift` | 首页分类 + 海报网格 |
| `DetailView.swift` | 详情 + 选集 + 拉起播放器 |
| `PlayerView.swift` | 包 `AVPlayerViewController` |
| `SearchView.swift` | 搜索页 |
| `SourcesView.swift` | 源管理（粘贴 JSON 添加） |
| `SettingsView.swift` | 设置页 |

## 已知限制
- 只支持苹果CMS v10 直链源；加密/爬虫类源需后续加 spider 支持。
- 播放依赖系统 `AVPlayer`，某些特殊协议（如私有加密 m3u8）可能播不了。
- 没有内置解码器（不像 ReelFlow 带 mpv），但系统能播的格式都 OK。
