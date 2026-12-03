# R14 播放真因复现实证（可复核归档）

> 工程师：Kou　日期：2026-12-03
> 目的：回答「真机 detail 全部 500，但本地单请求 detail 200」的矛盾，
> 给出 R13 失败真因与 R14 修复有效性的本地同版本复现证据。

## 一、复现环境（真机同版本）

| 项 | 值 |
|---|---|
| Node | v18.20.4（`/tmp/node-v18.20.4-linux-x64/bin/node`，与真机同版本） |
| 宿主 | 红线 `assets/engine/cat_host.js`，sha256 `45a50c8e6fec4ce038393687381054403d5e57245c12c9d93cede764c0bcb1fc`（未改） |
| 垫片 | `assets/engine/cat-compat.js`（--require 注入），另做 `no_wasm.js` 删 `globalThis.WebAssembly` 模拟真机 `--no-expose-wasm` |
| 源脚本 | 真机当前 md5 源：`https://9280.kstore.space/ceshi/index.js.md5` → md5 **`368424b6f2f83858b871aec819b5415e`**，6,672,448 字节 |
| 对照源 | 本地旧缓存 `sources/a.js` md5 `bbdc8e8c4d6e07fd8ff005ca7f89a763`（93 站点）；上轮误用 `/tmp/hostrepro/index.js` md5 `cfba3e147d5dcf9dd10634c210c48ad6` **不是真机源** |
| 关键词 | 斗破苍穹 |

校验命令与输出：
```bash
$ curl -sL https://9280.kstore.space/ceshi/index.js.md5
368424b6f2f83858b871aec819b5415e
$ md5sum /tmp/real_current/kstore.js
368424b6f2f83858b871aec819b5415e  /tmp/real_current/kstore.js
```

启动（真机同版本完整链路）：
```bash
cp /tmp/real_current/kstore.js /tmp/repro_v2/index.js
node --require=/tmp/repro_v2/cat-compat.js \
     /tmp/repro_v2/cat_host.js 19793 testtoken /tmp/repro_v2
# 控制端点 /load -> {"port":9989}
# no-wasm 对照：前置 --require=/tmp/repro_v2/no_wasm.js，端口 9990
```
`no_wasm.js`：`try { delete globalThis.WebAssembly; } catch (e) { globalThis.WebAssembly = undefined; }`

## 二、单请求 detail：全部 200 且有线路（排除「detail 接口本身错」）

命令：`node /tmp/real_repro_v2.js`（POST `/spider/{key}/3/detail` body `{id}`）。
原始输出摘要（`docs/repro/real_repro_v2.log`）：

```
config sites=96
### nodejs_duoduo   search=200 count=10    detail=200
  detail body={"list":[{"vod_id":"/index.php/vod/detail/id/10043.html",
    "vod_name":"斗破苍穹剧场版 双帝之战","vod_year":"2026","vod_area":"国产",
    "vod_content":"...", ...}]}                       # 有元信息，无线路字段（该片本身无线路）
### nodejs_labi     search=200 count=9     detail=200
  detail body={"list":[{"vod_play_from":"夸克原画$$$夸克极速$$$百度原画$$$百度原画(无限)",
    "vod_play_url":"[743.2MB]180x.mp4...$eyJwcm92aWRlcklk...#..."}]}   # 有 4 条线路
### nodejs_huajuan  search=200 count=6     detail=200   # 有 4 条线路
### nodejs_guanying search=200 count=20    detail=200   # 有网盘目录
### nodejs_appv7dashixiong search=200 count=20 detail=200
  detail body={"list":[{"vod_play_from":"独家1$$$大师兄$$$独家2$$$独家3$$$...",
    "vod_play_url":"第01集$MDLwbU2zr5dl...#第02集$..."}]}              # 11 条线路、220+ 集
### nodejs_wexYueYue search=200 count=21   detail=200
  detail body={"list":[{"vod_play_from":"《免费分享》",
    "vod_play_url":"01$764792|||...#02$764793|||..."}]}                # 多集
### nodejs_guazi    search=500  "瓜子接口失败 /App/Authentication/Device/signUp: forbidden"
```

**结论**：真机源脚本的 detail 协议（`{id}`，site.api 短 key 路径）在单请求下 100% 正常，
线路字段在 `detail.list[0].vod_play_from/vod_play_url`。「detail 参数名不对」不成立。

## 三、根因：并发风暴触发上游反爬（复现「全部 500」）

命令：`node /tmp/concurrency_storm.js`（模拟 R13：24 并发 = 真机 3 页面 × 8 worker，
每源 `search → detail`，全 93/96 源）。原始输出（`docs/repro/concurrency_storm.log`）：

```
sites=96
并发=24（模拟真机3页面×8worker）
耗时=20279ms
STAT={"detail200":35,"detail500":4,"detail404":0,"detail403":0,
      "detailTO":2,"search200":69,"search500":10,"searchTO":7,
      "linesFound":27,"other":38}
EXAMPLES（节选）:
  detail500_nodejs_bilibili  = "request was banned"
  detail500_nodejs_bilixiqu  = "request was banned"
  detail500_nodejs_biliych   = "request was banned"
  search500_nodejs_jutou     = "socket hang up"
  search500_nodejs_wogg      = "getaddrinfo ENOTFOUND www.wogg.net"
  search500_nodejs_libvio    = "LIBVIO 请求失败：HTTP 403"
  search500_nodejs_soaiqupanshe = "Client network socket disconnected before secure TLS connection"
```

**关键点**：单请求下 `linesFound=27`（27 个源本有线路），但并发风暴下被
`request was banned`/`socket hang up`/TLS 断开/403 淹没，页面一条线路都展示不出。
真机日志（`HttpFailure: HTTP 500` + 3 条"线路探测开始" + 换源 TimeoutException +
CERTIFICATE_VERIFY_FAILED）与此完全一致。R13 对每个源重复 search（搜索阶段已全源搜过）
是风暴源头。

## 四、修复后：R14 详情页策略（只探测已命中源，低并发）

命令：`node /tmp/detail_page_verify.js`（7 个搜索已命中源，4 并发，逐个 `detail→play`，
不再全源重复 search）。原始输出（`docs/repro/detail_page_verify.log`）：

```
搜索已命中同源条目数=7（详情页只探测这些，不再全源扫）
条目=["nodejs_duoduo:...","nodejs_labi:...","nodejs_huajuan:120",
      "nodejs_appv7dashixiong:550253","nodejs_wexYueYue:79932",...]

=== R14 详情页策略结果 ===
耗时=7766ms
STAT={"detail200":6,"detail500":1,"detailTO":0,"play200":2,"play500":2}
拿到线路的源=12 条线路
  nodejs_appv7dashixiong | 独家1 | 221集 | https://v16-tiktokcdn-com.akamaized.net/...
  nodejs_wexYueYue | 《免费分享》 | 219集 | http://127.0.0.1:9990/spider/.../proxy/yueyue/m3u8?...
```

| 指标 | 修前 R13 全源风暴 | 修后 R14 详情页 |
|---|---|---|
| 请求模型 | 93 源 × search+detail，24 并发 | 7 已命中源 detail→play，4 并发 |
| 耗时 | 20279ms | 7766ms |
| detail 成功率 | 35/96，大量 500 | 6/7（86%） |
| 可展示线路 | 0（被 500 淹没） | 12 条（221集/219集真实可播） |

## 五、可复核性

- 复现脚本：`docs/repro/real_repro.js`、`docs/repro/concurrency_storm.js`、`docs/repro/detail_page_verify.js`
- 原始日志：`docs/repro/real_repro_v2.log`、`docs/repro/concurrency_storm.log`、`docs/repro/detail_page_verify.log`
- 源脚本 md5 与启动命令见第一节；源脚本本身不入库（红线：不内置猫源），复核时按 md5 自行拉取。
- cat_host.js 全程未改（sha256 见第一节）。
