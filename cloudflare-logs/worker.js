/**
 * CatFlix 日志接收端（Cloudflare Workers, ES module）
 *
 * 端点：
 *   POST /ingest   接收日志批次并写入 Workers KV
 *   GET  /query    按设备 + 时间窗口查询日志
 *   GET  /health   健康检查（不触碰 KV）
 *   GET  /         文本说明页
 *   OPTIONS *      CORS 预检
 *
 * 设计约定：
 *   - KV binding 名固定为 LOG_KV（部署时由 wrangler.toml 绑定）。
 *   - INGEST_TOKEN / QUERY_TOKEN 为 secret（env.INGEST_TOKEN / env.QUERY_TOKEN）。
 *     !! 生产环境必须配置这两个 secret !!
 *     未配置时采取“放行 + 响应警告头”的策略，仅用于本地/首版调试。
 *   - App 端已由 Dart 的 AppLogger.redact 脱敏，Worker 不做二次脱敏，
 *     但限制 message 长度与单批条数，防止滥用。
 */

const CORS_HEADERS = Object.freeze({
  'Access-Control-Allow-Origin': '*',
  // 在要求的基础上补充 X-Query-Token，否则浏览器端无法携带查询令牌
  'Access-Control-Allow-Headers': 'Content-Type, X-Ingest-Token, X-Query-Token',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
});

const MAX_BATCH_LOGS = 200;
const MAX_MESSAGE_CHARS = 4000;
const MAX_SCREEN_CHARS = 200;
const MAX_OPERATION_CHARS = 200;
const MAX_STACK_CHARS = 12000;
const MAX_QUERY_HOURS = 168; // 7 天，防止参数滥用导致大量 KV 读请求
const DEFAULT_QUERY_LIMIT = 200;
const MAX_QUERY_LIMIT = 1000;
const MAX_INDEX_KEYS = 10000; // 单个小时索引最多保留的 log key 数
const KV_GET_CHUNK = 100; // KV 批量读取的分片大小
const VALID_LEVELS = new Set(['error', 'warn', 'info']);

/** 合并 CORS 头与自定义头。 */
function corsHeaders(extra = {}) {
  return { ...CORS_HEADERS, ...extra };
}

/** 构造 JSON 响应（始终带 CORS 头）。 */
function jsonResponse(data, status = 200, extra = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: corsHeaders({
      'Content-Type': 'application/json; charset=utf-8',
      ...extra,
    }),
  });
}

/** 构造纯文本响应（始终带 CORS 头）。 */
function textResponse(body, status = 200, extra = {}) {
  return new Response(body, {
    status,
    headers: corsHeaders({
      'Content-Type': 'text/plain; charset=utf-8',
      ...extra,
    }),
  });
}

/** 当前 UTC ISO 时间。 */
function nowIso() {
  return new Date().toISOString();
}

/** 生成小时索引后缀：YYYY-MM-DD-HH（UTC）。 */
function hourKeyOf(date) {
  return date.toISOString().slice(0, 13).replace('T', '-');
}

/** 校验并规整 deviceId；返回 null 表示非法。 */
function normalizeDeviceId(value) {
  if (typeof value !== 'string') return null;
  const id = value.trim();
  // 冒号是 KV key 的分隔符，必须拒绝；换行会破坏日志格式，一并拒绝。
  if (!id || id.length > 128 || id.includes(':') || /[\r\n]/.test(id)) return null;
  return id;
}

/** 转字符串并截断到指定长度。 */
function toBoundedString(value, maxChars) {
  if (value === null || value === undefined) return '';
  const text = typeof value === 'string' ? value : String(value);
  return text.length > maxChars ? text.slice(0, maxChars) : text;
}

/**
 * 规整单条日志。
 * ts 非法时回退到接收时间；level 非法时回退为 info。
 * message 超过 4000 字符按“截断”处理（写清楚：截断，不拒绝）。
 */
function normalizeLog(raw, fallbackIso) {
  const src = raw && typeof raw === 'object' && !Array.isArray(raw) ? raw : {};

  let ts = fallbackIso;
  if (typeof src.ts === 'string') {
    const parsed = new Date(src.ts);
    if (!Number.isNaN(parsed.getTime())) ts = parsed.toISOString();
  }

  return {
    ts,
    level: VALID_LEVELS.has(src.level) ? src.level : 'info',
    screen: toBoundedString(src.screen, MAX_SCREEN_CHARS),
    operation: toBoundedString(src.operation, MAX_OPERATION_CHARS),
    message: toBoundedString(src.message, MAX_MESSAGE_CHARS),
    stack: toBoundedString(src.stack, MAX_STACK_CHARS),
    receivedAt: fallbackIso,
  };
}

/** 构造唯一 log key：log:{deviceId}:{ISO}:{seq}。 */
function makeLogKey(deviceId, iso, seq) {
  return `log:${deviceId}:${iso}:${seq}`;
}

/** 读取索引数组，坏数据按空数组处理。 */
async function readIndexArray(kv, key) {
  const raw = await kv.get(key);
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch (_) {
    return [];
  }
}

/** secret 未配置时的警告头（ASCII，避免 HTTP 头编码问题）。 */
function tokenWarning(name) {
  return {
    'X-CatFlix-Warning':
      `${name} is NOT configured; access is OPEN (dev only). Set it as a production secret.`,
  };
}

/** 405 响应。 */
function methodNotAllowed(allow) {
  return jsonResponse({ ok: false, error: 'Method not allowed' }, 405, { Allow: allow });
}

/** 文本说明页。 */
function handleRoot() {
  const body = [
    'CatFlix Logs Service',
    '',
    'Endpoints:',
    '  POST /ingest   - ingest a batch of logs (X-Ingest-Token or body.token)',
    '  GET  /query    - query logs by deviceId + time window (X-Query-Token)',
    '  GET  /health   - health check (no KV access)',
    '  OPTIONS *      - CORS preflight',
    '',
    'See README.md for details.',
  ].join('\n');
  return textResponse(body);
}

/** 健康检查，不触碰 KV。 */
function handleHealth() {
  return jsonResponse({ ok: true, service: 'catflix-logs', ts: nowIso() });
}

/**
 * POST /ingest
 * 鉴权 -> 校验 -> 逐条写 KV -> 按小时合并索引 -> 返回 stored 数。
 */
async function handleIngest(request, env) {
  let body;
  try {
    body = await request.json();
  } catch (_) {
    return jsonResponse({ ok: false, error: 'Invalid JSON body' }, 400);
  }
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return jsonResponse({ ok: false, error: 'Body must be a JSON object' }, 400);
  }

  // 生产必配 INGEST_TOKEN；未配置时放行并在响应中给出警告头。
  const hasIngestToken =
    typeof env.INGEST_TOKEN === 'string' && env.INGEST_TOKEN.length > 0;
  const providedToken =
    request.headers.get('X-Ingest-Token') ||
    (typeof body.token === 'string' ? body.token : '');
  const warn = hasIngestToken ? {} : tokenWarning('INGEST_TOKEN');

  if (hasIngestToken && providedToken !== env.INGEST_TOKEN) {
    return jsonResponse({ ok: false, error: 'Unauthorized' }, 401, warn);
  }

  // 校验：deviceId 必填；logs 必须是数组；单批最多 200 条（超出直接拒绝）。
  const deviceId = normalizeDeviceId(body.deviceId);
  if (!deviceId) {
    return jsonResponse(
      {
        ok: false,
        error: 'deviceId is required (non-empty string, <=128 chars, no colon or newline)',
      },
      400,
      warn,
    );
  }
  if (!Array.isArray(body.logs)) {
    return jsonResponse({ ok: false, error: 'logs must be an array' }, 400, warn);
  }
  if (body.logs.length > MAX_BATCH_LOGS) {
    return jsonResponse(
      { ok: false, error: `logs exceeds ${MAX_BATCH_LOGS} entries per batch` },
      400,
      warn,
    );
  }

  const receivedAt = nowIso();
  const byHour = new Map(); // hourKey -> logKey[]
  let stored = 0;

  for (let i = 0; i < body.logs.length; i += 1) {
    const entry = normalizeLog(body.logs[i], receivedAt);
    const seq = `${Date.now().toString(36)}-${String(i).padStart(3, '0')}-${crypto.randomUUID().slice(0, 8)}`;
    const logKey = makeLogKey(deviceId, entry.ts, seq);
    const hour = hourKeyOf(new Date(entry.ts));

    await env.LOG_KV.put(logKey, JSON.stringify(entry));

    if (!byHour.has(hour)) byHour.set(hour, []);
    byHour.get(hour).push(logKey);
    stored += 1;
  }

  // 合并索引。KV 最终一致性：并发批次的读-改-写可能导致索引短暂不一致，可接受。
  for (const [hour, keys] of byHour) {
    const idxKey = `idx:${deviceId}:${hour}`;
    const existing = await readIndexArray(env.LOG_KV, idxKey);
    const merged = existing.concat(keys);
    const kept =
      merged.length > MAX_INDEX_KEYS
        ? merged.slice(merged.length - MAX_INDEX_KEYS)
        : merged;
    await env.LOG_KV.put(idxKey, JSON.stringify(kept));
  }

  return jsonResponse({ ok: true, stored }, 200, warn);
}

/**
 * GET /query
 * 鉴权 -> 解析时间窗（上限 168h）-> 遍历小时索引 -> 批量取日志 -> 过滤/排序/截断。
 */
async function handleQuery(request, env) {
  const url = new URL(request.url);

  // 生产必配 QUERY_TOKEN；未配置时放行并在响应中给出警告头。
  const hasQueryToken =
    typeof env.QUERY_TOKEN === 'string' && env.QUERY_TOKEN.length > 0;
  const providedToken = request.headers.get('X-Query-Token') || '';
  const warn = hasQueryToken ? {} : tokenWarning('QUERY_TOKEN');

  if (hasQueryToken && providedToken !== env.QUERY_TOKEN) {
    return jsonResponse({ ok: false, error: 'Unauthorized' }, 401, warn);
  }

  const deviceId = normalizeDeviceId(url.searchParams.get('deviceId'));
  if (!deviceId) {
    return jsonResponse({ ok: false, error: 'deviceId is required' }, 400, warn);
  }

  const now = Date.now();
  let to = now;
  let from = now - 24 * 60 * 60 * 1000; // 默认最近 24 小时

  const fromRaw = url.searchParams.get('from');
  const toRaw = url.searchParams.get('to');
  if (fromRaw) {
    const parsed = new Date(fromRaw);
    if (Number.isNaN(parsed.getTime())) {
      return jsonResponse({ ok: false, error: 'invalid from (expected ISO time)' }, 400, warn);
    }
    from = parsed.getTime();
  }
  if (toRaw) {
    const parsed = new Date(toRaw);
    if (Number.isNaN(parsed.getTime())) {
      return jsonResponse({ ok: false, error: 'invalid to (expected ISO time)' }, 400, warn);
    }
    to = parsed.getTime();
  }
  if (from > to) {
    return jsonResponse({ ok: false, error: 'from must be <= to' }, 400, warn);
  }

  // 时间窗上限：超过 168 小时则把 from 收紧到 to - 167h，并在响应中标记。
  let hours = Math.ceil((to - from) / (60 * 60 * 1000)) + 1;
  let hoursClamped = false;
  if (hours > MAX_QUERY_HOURS) {
    hours = MAX_QUERY_HOURS;
    from = to - (MAX_QUERY_HOURS - 1) * 60 * 60 * 1000;
    hoursClamped = true;
  }

  let limit = DEFAULT_QUERY_LIMIT;
  const limitRaw = url.searchParams.get('limit');
  if (limitRaw !== null && limitRaw !== '') {
    const parsed = Number.parseInt(limitRaw, 10);
    if (!Number.isFinite(parsed) || parsed < 1) {
      return jsonResponse({ ok: false, error: 'invalid limit' }, 400, warn);
    }
    limit = Math.min(parsed, MAX_QUERY_LIMIT);
  }

  const level = url.searchParams.get('level');
  if (level && !VALID_LEVELS.has(level)) {
    return jsonResponse(
      { ok: false, error: 'level must be one of error|warn|info' },
      400,
      warn,
    );
  }

  // 遍历 from..to 覆盖的每个 UTC 小时，收集索引中的 log key。
  const idxKeys = [];
  const cursor = new Date(from);
  cursor.setUTCMinutes(0, 0, 0);
  const endMs = to;
  while (cursor.getTime() <= endMs && idxKeys.length < hours) {
    idxKeys.push(`idx:${deviceId}:${hourKeyOf(cursor)}`);
    cursor.setTime(cursor.getTime() + 60 * 60 * 1000);
  }

  const logKeys = new Set();
  if (idxKeys.length > 0) {
    const indexValues = await env.LOG_KV.get(idxKeys);
    if (indexValues instanceof Map) {
      for (const raw of indexValues.values()) {
        if (!raw) continue;
        let arr;
        try {
          arr = JSON.parse(raw);
        } catch (_) {
          continue;
        }
        if (!Array.isArray(arr)) continue;
        for (const key of arr) {
          if (typeof key === 'string') logKeys.add(key);
        }
      }
    }
  }

  // 分片批量读取日志正文，按精确时间窗 + level 过滤。
  const allKeys = Array.from(logKeys);
  const logs = [];
  for (let i = 0; i < allKeys.length; i += KV_GET_CHUNK) {
    const chunk = allKeys.slice(i, i + KV_GET_CHUNK);
    const values = await env.LOG_KV.get(chunk);
    if (!(values instanceof Map)) continue;
    for (const raw of values.values()) {
      if (!raw) continue;
      let entry;
      try {
        entry = JSON.parse(raw);
      } catch (_) {
        continue;
      }
      if (!entry || typeof entry !== 'object' || Array.isArray(entry)) continue;
      const tsMs = new Date(entry.ts).getTime();
      if (Number.isNaN(tsMs) || tsMs < from || tsMs > to) continue;
      if (level && entry.level !== level) continue;
      logs.push(entry);
    }
  }

  // 按时间倒序（最新在前），便于优先看到故障发生时的日志。
  logs.sort((a, b) => new Date(b.ts).getTime() - new Date(a.ts).getTime());
  const result = logs.slice(0, limit);

  return jsonResponse(
    {
      ok: true,
      deviceId,
      from: new Date(from).toISOString(),
      to: new Date(to).toISOString(),
      hours: idxKeys.length,
      hoursClamped,
      count: result.length,
      logs: result,
    },
    200,
    warn,
  );
}

export default {
  /**
   * @param {Request} request
   * @param {{ LOG_KV: KVNamespace, INGEST_TOKEN?: string, QUERY_TOKEN?: string }} env
   * @param {ExecutionContext} ctx 保留标准签名；本实现全部 await，不使用 waitUntil。
   */
  async fetch(request, env, ctx) {
    void ctx;
    try {
      const url = new URL(request.url);
      const path = url.pathname.replace(/\/+$/, '') || '/';

      if (request.method === 'OPTIONS') {
        return new Response(null, { status: 204, headers: corsHeaders() });
      }

      if (path === '/' && request.method === 'GET') return handleRoot();
      if (path === '/health' && request.method === 'GET') return handleHealth();

      if (path === '/ingest') {
        if (request.method !== 'POST') return methodNotAllowed('POST');
        return await handleIngest(request, env);
      }
      if (path === '/query') {
        if (request.method !== 'GET') return methodNotAllowed('GET');
        return await handleQuery(request, env);
      }

      return jsonResponse({ ok: false, error: 'Not found' }, 404);
    } catch (_) {
      // 统一兜底：不向客户端暴露堆栈或内部错误细节。
      return jsonResponse({ ok: false, error: 'Internal server error' }, 500);
    }
  },
};
