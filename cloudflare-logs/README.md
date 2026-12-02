# CatFlix 日志接收端（Cloudflare Workers）

轻量日志上报系统：iOS App 把日志 POST 到 Worker，Worker 写入 Workers KV，主理人按「设备 + 时间」查询，用于排查启动黑屏、点击无反应、搜索 0 源等问题。

- 运行时：Cloudflare Workers（标准 ES module，`export default { async fetch(request, env, ctx) {} }`）
- 存储：Workers KV，binding 名固定为 `LOG_KV`
- 代码不硬编码完整域名，部署后的 workers.dev 地址由主理人确定

---

## 一、文件清单

| 文件 | 说明 |
| --- | --- |
| `worker.js` | Worker 主脚本，包含全部端点逻辑 |
| `wrangler.toml` | Wrangler 配置模板（KV binding + 占位 namespace id） |
| `README.md` | 本说明文档 |

---

## 二、接口说明

所有响应均带 CORS 头：

```
Access-Control-Allow-Origin: *
Access-Control-Allow-Headers: Content-Type, X-Ingest-Token, X-Query-Token
Access-Control-Allow-Methods: GET, POST, OPTIONS
```

> 说明：在约定基础上额外补了 `X-Query-Token`，否则浏览器端无法携带查询令牌。

`OPTIONS` 预检统一返回 `204`（无响应体）。

### 1. `POST /ingest` —— 上报日志批次

**鉴权**：请求头 `X-Ingest-Token` 或 body 中的 `token` 任一等于 `env.INGEST_TOKEN` 即可；不匹配返回 `401`。若 `INGEST_TOKEN` 未配置则放行，并在响应头返回 `X-CatFlix-Warning` 提示（**生产必配**）。

**请求体**：

```json
{
  "deviceId": "A1B2C3D4-XXXX",
  "appVersion": "2.0.0+64",
  "token": "<INGEST_TOKEN>",
  "logs": [
    {
      "ts": "2026-12-03T06:00:00Z",
      "level": "error",
      "screen": "启动",
      "operation": "boot",
      "message": "启动黑屏，window 未生成",
      "stack": "..."
    }
  ]
}
```

**校验策略（写清楚）**：

| 项目 | 规则 | 处理 |
| --- | --- | --- |
| `deviceId` | 必填、非空字符串、≤128 字符、不含冒号/换行 | 非法 → `400` |
| `logs` | 必须是数组 | 非法 → `400` |
| 单批条数 | 最多 200 条 | 超出 → `400`（拒绝整批） |
| `message` | 最长 4000 字符 | 超出 → **截断**到 4000（不拒绝） |
| `ts` | ISO 时间 | 非法 → 回退为服务器接收时间 |
| `level` | `error` / `warn` / `info` | 非法 → 回退为 `info` |
| `screen` / `operation` | 最长 200 字符 | 超出截断 |
| `stack` | 最长 12000 字符 | 超出截断 |

**存储**：

- 每条日志写 KV：`log:{deviceId}:{YYYY-MM-DDTHH:mm:ss.SSSZ}:{seq}`，`seq` 由「毫秒时间戳 + 批内序号 + 随机串」组成，保证唯一。
  - 例：`log:A1B2C3D4-XXXX:2026-12-03T06:00:00.000Z:1k9x2f-000-a1b2c3d4`
- value 为 JSON 字符串，含原始字段 + `receivedAt`（服务器接收时间）。
- 同时维护按设备 + 小时的索引：`idx:{deviceId}:{YYYY-MM-DD-HH}` → JSON 数组（该小时内的 log key 列表），供查询快速定位。
  - 例：`idx:A1B2C3D4-XXXX:2026-12-03-06`
  - 单个索引最多保留 10000 个 key，超出丢弃最早的。
- KV 为**最终一致性**，并发批次读-改-写同一索引时可能短暂不一致，可接受。

**响应**：

```json
{ "ok": true, "stored": 1 }
```

### 2. `GET /query` —— 按设备 + 时间查询

**鉴权**：请求头 `X-Query-Token` 等于 `env.QUERY_TOKEN`；未配置则放行并给警告头（**生产必配**）。

**Query 参数**：

| 参数 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `deviceId` | 是 | — | 设备 ID，与上报时一致 |
| `from` | 否 | 最近 24 小时 | ISO 时间 |
| `to` | 否 | 当前时间 | ISO 时间 |
| `limit` | 否 | 200 | 最大 1000，超出按 1000 处理 |
| `level` | 否 | 全部 | `error` / `warn` / `info` |

**实现要点**：

- 遍历 `from`~`to` 覆盖的每个 UTC 小时索引，批量 `env.LOG_KV.get(keys)` 收集 log key（去重）。
- 再分片（每片 100 个 key）批量读取日志正文，按精确时间窗与 `level` 过滤。
- 按时间**倒序**（最新在前）排序，再按 `limit` 截断。
- 时间窗口上限 **168 小时（7 天）**，超出自动把 `from` 收紧到 `to - 167h`，并在响应中返回 `hoursClamped: true`，防止参数滥用造成大量 KV 读。

**响应**：

```json
{
  "ok": true,
  "deviceId": "A1B2C3D4-XXXX",
  "from": "2026-12-02T06:00:00.000Z",
  "to": "2026-12-03T06:00:00.000Z",
  "hours": 25,
  "hoursClamped": false,
  "count": 1,
  "logs": [
    {
      "ts": "2026-12-03T06:00:00.000Z",
      "level": "error",
      "screen": "启动",
      "operation": "boot",
      "message": "启动黑屏，window 未生成",
      "stack": "...",
      "receivedAt": "2026-12-03T06:00:01.234Z"
    }
  ]
}
```

### 3. `GET /health`

不触碰 KV：

```json
{ "ok": true, "service": "catflix-logs", "ts": "2026-12-03T06:00:00.000Z" }
```

### 4. `GET /`

返回纯文本说明页，列出三个端点。

### 5. 错误响应

所有异常统一 try/catch，返回 `500` 且不暴露堆栈：

```json
{ "ok": false, "error": "Internal server error" }
```

参数错误返回 `400`，鉴权失败返回 `401`，方法不匹配返回 `405`，未知路径返回 `404`。

---

## 三、部署步骤（主理人执行）

以下 `<BASE_URL>` 指部署后的完整地址，例如 `https://catflix-logs.puzhanrui.workers.dev`（以实际为准，代码里不硬编码）。

```bash
cd CatFlix/cloudflare-logs

# 1. 登录 Cloudflare
npx wrangler login

# 2. 创建 KV namespace（记录返回的 id）
npx wrangler kv namespace create "catflix-logs-kv"
# 预览环境可选：
npx wrangler kv namespace create "catflix-logs-kv" --preview

# 3. 编辑 wrangler.toml：把 kv_namespaces 里的占位 id
#    "00000000000000000000000000000000" 替换为第 2 步拿到的实际 id
#    （binding 名必须保持 LOG_KV，不要改）

# 4. 设置两个 secret（生产必配）
npx wrangler secret put INGEST_TOKEN   # 与 App 端上报 token 一致
npx wrangler secret put QUERY_TOKEN    # 排查人员使用

# 5. 部署
npx wrangler deploy
```

部署后先验证：

```bash
curl -s "https://<BASE_URL>/health"
```

应返回 `{"ok":true,"service":"catflix-logs","ts":"..."}`。若响应头出现 `X-CatFlix-Warning`，说明对应 secret 未配置，请回到第 4 步补齐。

---

## 四、调用示例

### 上报（App / 调试用）

```bash
curl -X POST "https://<BASE_URL>/ingest" \
  -H "Content-Type: application/json" \
  -H "X-Ingest-Token: <INGEST_TOKEN>" \
  -d '{
    "deviceId": "A1B2C3D4-XXXX",
    "appVersion": "2.0.0+64",
    "logs": [
      {"ts":"2026-12-03T06:00:00Z","level":"error","screen":"启动","operation":"boot","message":"启动黑屏，window 未生成","stack":"..."}
    ]
  }'
```

### 查询：默认最近 24 小时全部日志

```bash
curl -s "https://<BASE_URL>/query?deviceId=A1B2C3D4-XXXX" \
  -H "X-Query-Token: <QUERY_TOKEN>"
```

### 查询：指定时间窗 + 只看 error + 最多 50 条

```bash
curl -s "https://<BASE_URL>/query?deviceId=A1B2C3D4-XXXX&from=2026-12-03T05:00:00Z&to=2026-12-03T07:00:00Z&level=error&limit=50" \
  -H "X-Query-Token: <QUERY_TOKEN>"
```

### 只看 warn

```bash
curl -s "https://<BASE_URL>/query?deviceId=A1B2C3D4-XXXX&level=warn" \
  -H "X-Query-Token: <QUERY_TOKEN>"
```

> 提示：URL 中的 `:` 在部分 shell / 客户端里需保留原样即可；如用浏览器地址栏直接访问，token 需通过请求头携带，可用 curl 或带自定义头的调试工具。

---

## 五、注意事项

1. **KV binding 名必须是 `LOG_KV`**，与 `wrangler.toml` 和 `worker.js` 中的 `env.LOG_KV` 一致，改 binding 名会导致读写失败。
2. **两个 secret 名固定**：`INGEST_TOKEN`（上报）、`QUERY_TOKEN`（查询）。未配置时虽然放行，但仅适合本地/首版调试，生产必须配置。
3. App 端日志已由 Dart `AppLogger.redact` 脱敏，Worker 端**不做二次脱敏**，只做长度与条数限制。
4. KV 最终一致性可能导致索引短暂滞后；刚上报的日志若没立刻查到，稍后重试即可。
5. 查询时间窗最多 7 天；需要更早的日志请分段查询。
6. 本任务只新增这三个文件，未改动 CatFlix App 端任何代码；App 端上报逻辑由另一个任务处理。
