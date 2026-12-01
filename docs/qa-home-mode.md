# QA 验证报告：首页模式切换（豆瓣首页 / TMDB 首页）

| 项目 | 内容 |
| --- | --- |
| 验证人 | 严过关（Yan）· QA 工程师 |
| 输入 | `docs/prd-home-mode.md`、`docs/arch-home-mode.md`、新增 5 文件 + `HomeView.swift` 改动 |
| 环境 | Linux 沙箱，**无 Swift/Xcode 工具链**；未执行编译、未执行单元测试、未运行真机 |
| 方法 | 静态审查 + grep 符号核验 + 逻辑走查 + 括号/语法结构静态检查 |
| 轮次 | Round 1（静态层完成，无源码 Bug 需返工） |
| 智能路由 | **NoOne** |

> 说明：本报告只记录真实执行的静态验证。真机编译、CI 构建、覆盖安装与交互验证属于待办，不作为 Bug 计入。

---

## 1. 核验结果总表

| # | 核验项 | 结果 | 证据 |
| --- | --- | --- | --- |
| 1.1 | HomeView.swift 三违禁符号零出现 | **通过** | `grep -nE 'ApiService\.fetchList\|NodeCatClient\|NodeRunner\.ensureStarted\|ensureStarted\|ApiService\|NodeRunner' HomeView.swift` → 零匹配 |
| 1.2 | `label:` 冒号无遗漏 | **通过** | HomeView.swift 9 处 `label:` 全带冒号（L85/107/130/146/155/167/177/248/357）；DoubanHomeView.swift 4 处 `Button{ } label:{ }` 全带冒号（L40/106/128/152） |
| 2.1 | AppTheme 色板 8 个符号 | **通过** | Theme.swift L58 ink / L59 secondary / L60 accent / L62 chipFill / L64 stroke / L67 pink / L68 orange / L84 placeholder |
| 2.2 | EmptyStateView 签名 | **通过** | Theme.swift L451：`systemImage:String, title:String, message:String, buttonTitle:String?=nil, action:(()->Void)?=nil`，与两处调用一致，尾随闭包绑定 action |
| 2.3 | VideoItem / VodClass 字段 | **通过** | Models.swift L38-40 `type_id/type_name`；L75-81 `vod_id/vod_name/vod_pic/vod_remarks?/type_name?/vod_year?`；均 `Identifiable` |
| 2.4 | NodeCatClient.Site memberwise init | **通过** | NodeCatClient.swift L51-57：`key:String, name:String, type:Int, api:String, searchable:Int?, filterable:Int?`；ViewModel L149-154 标签与类型逐一匹配（Int→Int? 隐式注入合法） |
| 2.5 | home / category / fetchSites 签名 | **通过** | L67 `fetchSites() async throws -> [Site]`；L79 `home(site:) async throws -> (items:[VideoItem], classes:[VodClass]?)`；L84 `category(site:cateId:page:) async throws -> 同元组`。ViewModel 调用标签与解构正确 |
| 2.6 | SourceManager / SelectionManager / AppRoute / MaoSource | **通过** | SourceManager L21 sources / L29 active / L95 setActive；Store L157 `.detail(VideoItem)` / L188 nextNavigationSerial / L194 commit(_:for:)；Models L23 `nodeSite:(key,apiPath)?` |
| 2.7 | 单例存在性 | **通过** | `NodeCatClient.shared` L23、`SourceManager.shared` L19、`NodeRunner.shared` L31、`ensureStarted()` L135 均存在 |
| 2.8 | project.yml 目录 glob | **通过** | `sources: path: CatFlix, excludes: Info.plist/*.md`，5 个新 `.swift` 自动纳入，零改动 |
| 3.1 | `.onChange` 单参数闭包 | **通过** | HomeView.swift L65 `.onChange(of: category) { _ in heroIndex = 0 }` |
| 3.2 | @AppStorage 枚举 RawRepresentable String | **通过** | DoubanHomeMode.swift L5 `enum HomeMode: String`；HomeView L14 `@AppStorage(DoubanHomeModeKeys.homeMode)` |
| 3.3 | iOS 16+ API / `@unknown` | **通过** | 新文件与 HomeView 中 `@unknown`、NavigationStack、scrollContentBackground 等零命中 |
| 3.4 | 并发捕获 var 风险 | **通过** | ViewModel 全部公开/私有异步方法标注 `@MainActor`；无逃逸闭包捕获局部 var；`Task{}` 仅捕获对象引用 |
| 3.5 | `Menu{ Section{ } if{ ForEach } }` 结构 | **静态通过（编译待确认）** | Section + 条件分支 + ForEach 均为 MenuBuilder 可接受结构；无越界/悬挂括号 |
| 3.6 | 泛型 header 传参 | **静态通过（编译待确认）** | `DoubanHomeView<Header: View>` 持 `let header: Header`；HomeView L51 `DoubanHomeView(header: topControls)` 可由参数推导泛型 |
| 3.7 | 括号配平 | **通过** | 6 个文件 `{}`/`()`/`[]` 计数全部相等（脚本粗略剥离字符串与注释后统计） |
| 4.1 | 懒加载 / 冷启动不触发 Node | **通过** | `effectiveMode` 初值恒 `.tmdb`（L15），首帧走 TMDB 分支；DoubanHomeView 仅在 `.douban` 分支构造，`.task` → `loadIfNeeded()` → `ensureSite()` → `home()` 才触达 Node |
| 4.2 | 站点匹配容错 | **通过** | DoubanSiteResolver L8-11 全角 `｜`→半角 + trim；L16-26 / L29-38 优先级「精确 豆瓣\|首页 > 含首页 > 任意含豆瓣」，`first` 保持 /config 原序，过滤配置页与 searchable=0 |
| 4.3 | 三 tab cateID 与降级 | **通过** | L42-52 按 keywords 优先级取首个非空 type_id，未命中返回 nil；ViewModel L125-132 用 home 默认列表且 hasMore=false |
| 4.4 | 详情链路与同源 | **通过（主路径）** | ViewModel L145-155 命中 MaoSource 即 `setActive(source.key)`；DoubanHomeView L165-168 `nextNavigationSerial()` + `commit(.detail(item), for:)`；Store L157 / ContentView L70 既有路由 |
| 4.5 | generation 防串台 | **通过** | L33 代次字段；L103/114/119/134、L165/174/195 在每个 await 后校验；L57/L66 切 tab 与刷新递增代次 |
| 4.6 | 无数据 / 崩溃漏洞 | **无阻断项** | 空态/错误态/重试齐备；仅见下方 3 项非阻断观察 |
| 5.1 | 覆盖安装 key 独立 | **通过** | 新增 `catflix_home_mode_v1`（DoubanHomeMode.swift L40），全工程仅 HomeView L14 读写；默认 `.tmdb`；未触碰 `catflix_tmdb_enabled`/`catflix_active_key`/`catflix_user_sources`/`selectedTabV3`/`appearanceMode` |

---

## 2. Bug 列表

**阻断性源码 Bug：0 项。** 无需返工 Engineer。

### 非阻断观察项（不路由，需实机/产品确认）

| ID | 位置 | 现象 | 定性 |
| --- | --- | --- | --- |
| O1 | `DoubanHomeViewModel.swift:156-158` | `sources` 未命中时走 `/config` 降级拿到 `Site`，但无 `MaoSource` 可 `setActive`；此时点详情的 `sourceKey` 可能指向其他源 | 架构文档 §8#4 已列为「待主理人拍板」的开放项，非实现偏离；建议真机覆盖该分支 |
| O2 | `DoubanHomeViewModel.swift:49-58` | 切 tab 清空 `items` 但未置 `isLoading=true`；网络返回前 `DoubanHomeView:82-90` 会短暂显示「暂时没有内容」空态与「重新加载」按钮 | 体验瑕疵，不影响最终数据与稳定性 |
| O3 | `DoubanHomeViewModel.swift:192` | `hasMore` 以 `result.items.count >= 20` 判定，若站点每页少于 20 条会提前停止分页 | 与架构约定的启发式一致，需用真实 /config 样本校准 |

---

## 3. 智能路由判定

**Send To: NoOne**（静态验证全部通过，0 阻断源码 Bug，0 测试脚本 Bug）。

- 非源码问题：无。
- 真机编译失败风险（Section-in-Menu、泛型 header 推导）属于「静态无法证伪」项，列入待办，不按 Bug 路由。
- 上限 2 轮：本轮 Round 1 已完成静态验证；若后续 CI 反馈编译错误，按 Engineer 路由另起一轮，本 QA 不再追加第 3 轮静态走查。

---

## 4. 真机验证待办清单（CI + 覆盖安装）

1. **CI 编译**：XcodeGen 生成工程后 archive，确认 `Section("首页模式")` 在 `Menu` 内、`DoubanHomeView(header:)` 泛型推导、`.refreshable` 在 iOS 15.3 SDK 下无编译错误。
2. **冷启动红线**：全新安装 + 覆盖安装两种场景，抓包/日志确认启动期只有 TmdbService 请求，无 `/config`、Node 引擎启动（注意排除既有 5s prewarm 造成的干扰）。
3. **模式切换**：胶囊展开可见「首页模式」分组，勾选态随切换即时更新；TMDB↔豆瓣来回切换无残影、无错版。
4. **懒加载触发时机**：切到豆瓣态后才出现 Node/猫源请求；切回 TMDB 不再新发豆瓣请求。
5. **站点匹配**：用真实订阅 `/config` 样本验证全角 `｜`、精确/含首页/含豆瓣三级优先、原序首个、配置站点被过滤。
6. **三 tab**：热门电影 / 最新电影 / 豆瓣 Top250 各自出数据；class 名称与关键词表不一致时正确降级到 home 默认列表。
7. **详情同源**：每个 tab 点海报进入 `DetailView`，确认 `sourceKey` 与被点条目所属豆瓣站点一致，播放链路可用；重点覆盖 O1 降级分支。
8. **刷新/分页/失败**：下拉刷新、加载更多、断网重试，确认 generation 防串台（快速连点 tab + 刷新不错版）。
9. **覆盖安装**：升级后订阅、配置中心 WebView、`/config` 站点顺序与名称无损；`catflix_home_mode_v1` 缺失时回落 TMDB。
10. **0.4s 延迟切态**：持久化豆瓣态后冷启动，确认先 TMDB 骨架再切豆瓣，无闪跳/卡死。

---

> 本报告不包含任何虚构的编译或单元测试结果。所有结论均可在上述静态检查命令中复现。
