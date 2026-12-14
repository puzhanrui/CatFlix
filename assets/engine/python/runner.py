# -*- coding: utf-8 -*-
# 宿主与 Python 源之间的一层薄封装：按文件加载源、转发调用、把结果统一成 JSON 字符串。
import hashlib
import http.server
import importlib.util
import inspect
import json
import logging
import os
import re
import runpy
import sys
import threading
import time
import traceback
import urllib.parse

from base.localProxy import Proxy

_spiders = {}
_lock = threading.Lock()
_init_locks = {}
_recent = None


def _platform(ext):
    if isinstance(ext, str) and ext.lstrip().startswith('{'):
        try:
            ext = json.loads(ext)
        except Exception:
            return ''
    return str(ext.get('__aggregatePlatform') or '') if isinstance(ext, dict) else ''


def _headers(value):
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except Exception:
            value = {}
    if not isinstance(value, dict):
        return {}
    return {str(k): str(v) for k, v in value.items() if v is not None}


def _hls_redirect(url, headers):
    """让宿主 HLS 中转接管 Python 源返回的 m3u8。

    Python 源的 localProxy 协议只约定返回上游 URL，很多源不会自己改写
    相对分片。直接把列表原样交给播放器会让后续分片落到 127.0.0.1，
    因此统一转到已有的 Kotlin HlsProxy，由它解析相对地址和请求头。
    """
    query = urllib.parse.urlencode({
        'url': str(url),
        'h': json.dumps(headers, ensure_ascii=False),
    })
    location = 'http://127.0.0.1:%d/hls/index.m3u8?%s' % (Proxy.getPort(), query)
    return [302, 'text/plain', b'', json.dumps({'Location': location})]


def set_port(port):
    Proxy.port = int(port)


def set_proxy(url):
    # requests、urllib 每次请求都会读这些环境变量；本机地址不走代理
    for key in ('HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy'):
        if url:
            os.environ[key] = url
        else:
            os.environ.pop(key, None)
    os.environ['NO_PROXY'] = os.environ['no_proxy'] = '127.0.0.1,localhost'


def _module(path, name):
    # 源文件里常见 sys.path.append('..')、相对自身目录找依赖
    folder = os.path.dirname(path)
    if folder not in sys.path:
        sys.path.append(folder)
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def load_dependence(name):
    for folder in list(sys.path):
        path = os.path.join(folder, name + '.py')
        if os.path.isfile(path):
            return _module(path, name)
    raise ImportError('找不到依赖的源：' + name)


def _spider(key, path, ext):
    global _recent
    platform = _platform(ext)
    # 同一个聚合文件展开的虚拟平台共用实例和子站缓存。
    cache_key = ('aggregate|' if platform else key + '|') + os.path.abspath(path)
    spider = _spiders.get(cache_key)
    if spider is None:
        # 每个实例一把初始化锁：不同源可以同时 init（init 常要联网），
        # 以前整个解释器一把锁，搜索时几十个源只能逐个初始化。
        with _lock:
            init_lock = _init_locks.setdefault(cache_key, threading.Lock())
        with init_lock:
            spider = _spiders.get(cache_key)
            if spider is None:
                name = 'pysrc_' + hashlib.md5((key + path).encode('utf-8')).hexdigest()
                module = _module(path, name)
                spider_class = getattr(module, 'Spider', None)
                # Pyramid/CatVod 通常提供 Spider 类；T4 规范也允许只导出模块级函数。
                spider = spider_class() if spider_class is not None else module
                # 让 getProxyUrl() 在多个 Python 源同时存在时回到正确实例。
                try:
                    spider._site_key = cache_key
                except Exception:
                    pass
                init = getattr(spider, 'init', None)
                if init is not None:
                    _invoke(init, ext)
                _spiders[cache_key] = spider
    with _lock:
        _recent = cache_key
        return spider


def _text(value):
    if value is None:
        return ''
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode('utf-8', 'replace')
    if isinstance(value, str):
        return value
    return json.dumps(value, ensure_ascii=False, default=str)


def _fn(spider, name, alias=None):
    fn = getattr(spider, name, None)
    if fn is None and alias:
        fn = getattr(spider, alias, None)
    if fn is None:
        raise AttributeError('源没有实现 ' + name)
    return fn


def _invoke(fn, *args):
    """兼容旧源少一个参数的写法，同时不吞掉函数体里的异常。"""
    try:
        count = len(inspect.signature(fn).parameters)
    except (TypeError, ValueError):
        count = len(args)
    return fn(*args[:count])


def call(key, path, ext, method, args_json):
    spider = _spider(key, path, ext)
    args = json.loads(args_json) if args_json else []
    platform = _platform(ext)

    def arg(i, default=None):
        return args[i] if i < len(args) and args[i] is not None else default

    # 聚合源把子平台放在 SITES 中。宿主将它们展开后，这里把
    # 标准 TVBox 调用转给选中平台，并补上聚合源自己的 id/封面包装。
    if platform:
        if not hasattr(spider, 'call') or not hasattr(spider, 'wrap'):
            raise AttributeError('该 Python 源不支持平台展开')
        if method == 'home':
            home = spider.site_home(platform) if hasattr(spider, 'site_home') else {}
            return _text({'class': home.get('class', []),
                          'filters': home.get('filters', {})})
        if method == 'homeVideo':
            data = spider.call(platform, 'homeVideoContent') or {}
            return _text({'list': spider.wrap(platform, data.get('list', []))})
        if method == 'category':
            data = spider.call(platform, 'categoryContent', str(arg(0, '')),
                               str(arg(1, '1')), bool(arg(2, True)), arg(3, {}) or {}) or {}
            data = dict(data)
            data['list'] = spider.wrap(platform, data.get('list', []))
            return _text(data)
        if method == 'search':
            data = spider.call(platform, 'searchContent', arg(0, ''),
                               bool(arg(1, False)), str(arg(2, '1'))) or {}
            data = dict(data)
            data['list'] = spider.wrap(platform, data.get('list', []))
            return _text(data)
        # detail/player/localProxy 使用 wrap 后的 `平台@@id`，聚合器本身已能路由。

    if method == 'init':
        return ''
    if method == 'home':
        return _text(_invoke(_fn(spider, 'homeContent', 'getHomeContent'), bool(arg(0, True))))
    if method == 'homeVideo':
        return _text(_invoke(_fn(spider, 'homeVideoContent', 'getHomeVideoContent')))
    if method == 'category':
        return _text(_invoke(_fn(spider, 'categoryContent', 'getCategoryContent'),
                             str(arg(0, '')), str(arg(1, '1')), bool(arg(2, True)), arg(3, {}) or {}))
    if method == 'detail':
        return _text(_invoke(_fn(spider, 'detailContent', 'getDetailContent'), [arg(0, '')]))
    if method == 'search':
        key_word, quick, page = arg(0, ''), bool(arg(1, False)), str(arg(2, '1'))
        return _text(_invoke(_fn(spider, 'searchContent', 'getSearchContent'), key_word, quick, page))
    if method == 'player':
        return _text(_invoke(_fn(spider, 'playerContent', 'getPlayerContent'),
                             arg(0, ''), arg(1, ''), arg(2, []) or []))
    if method == 'live':
        return _text(_invoke(_fn(spider, 'liveContent'), arg(0, '')))
    if method == 'download':
        return _text(_invoke(_fn(spider, 'download'), str(arg(0, '')), str(arg(1, ''))))
    if method == 'isVideoFormat':
        return _text(spider.isVideoFormat(str(arg(0, ''))))
    if method == 'manualVideoCheck':
        return _text(spider.manualVideoCheck())
    if method == 'getName':
        return _text(spider.getName())
    if method == 'getDependence':
        return _text(spider.getDependence())
    if method == 'action':
        return _text(spider.action(arg(0, '')))
    raise ValueError('unknown method ' + str(method))


def proxy(params_json):
    """转给最近用过的源的 localProxy，返回 (状态码, 类型, 内容字节, 响应头 JSON)。"""
    params = json.loads(params_json)
    key = params.get('siteKey') or _recent
    spider = _spiders.get(key)
    if spider is None and key:
        spider = next((value for cache_key, value in _spiders.items()
                       if cache_key.startswith(str(key) + '|')), None)
    if spider is None:
        return [404, 'text/plain', b'no spider', '{}']
    result = spider.localProxy(params)
    if not result:
        return [404, 'text/plain', b'', '{}']
    if hasattr(result, 'status_code') and hasattr(result, 'content'):
        return [int(result.status_code), result.headers.get('Content-Type', 'application/octet-stream'),
                bytes(result.content), json.dumps(dict(result.headers), default=str)]
    # PyramidStore Python 源通常返回协议字典，而不是 jar 风格的
    # [status, mime, body, headers]。把它统一转成代理响应，保证 m3u8/分片
    # 地址与自定义请求头都能工作。
    if isinstance(result, dict):
        if not (result.get('url') or params.get('url')) and 'body' in result:
            body = result.get('body') or b''
            if isinstance(body, str):
                body = body.encode('utf-8')
            return [int(result.get('status', 200)), result.get('mime', 'application/octet-stream'),
                    bytes(body), json.dumps(result.get('headers') or {}, default=str)]
        url = result.get('url') or params.get('url') or ''
        if not url:
            return [404, 'text/plain', b'', '{}']
        headers = _headers(result.get('header') or result.get('headers') or params.get('header') or {})
        # 代理请求自带的 Range/Referer 等头优先级高于源默认头。
        for key in ('range', 'referer', 'user-agent', 'origin', 'cookie'):
            if params.get(key):
                headers[key.title() if key != 'user-agent' else 'User-Agent'] = params[key]
        kind = str(result.get('type') or params.get('type') or '').lower()
        if kind in ('m3u8', 'hls', 'playlist') or re.search(r'\.m3u8(?:$|\?)', str(url), re.I):
            return _hls_redirect(url, headers)
        request_params = result.get('param') or result.get('params')
        if isinstance(request_params, str):
            request_params = dict(urllib.parse.parse_qsl(request_params.lstrip('?'), keep_blank_values=True))
        if not isinstance(request_params, dict):
            request_params = None
        import requests
        response = requests.get(url, params=request_params, headers=headers, timeout=30, stream=False)
        mime = response.headers.get('Content-Type', 'application/octet-stream')
        out_headers = {k: v for k, v in response.headers.items()
                       if k.lower() in ('content-length', 'content-range', 'accept-ranges', 'location')}
        return [response.status_code, mime, response.content, out_headers]
    if not isinstance(result, (list, tuple)):
        return [500, 'text/plain', str(result).encode('utf-8'), '{}']
    status = int(result[0])
    mime = result[1] or 'application/octet-stream'
    body = result[2] if len(result) > 2 else b''
    headers = result[3] if len(result) > 3 else None
    if body is None:
        body = b''
    elif isinstance(body, str):
        body = body.encode('utf-8')
    elif not isinstance(body, (bytes, bytearray)):
        # requests 的响应对象等
        body = getattr(body, 'content', None) or str(body).encode('utf-8')
    if isinstance(headers, str):
        try:
            headers = json.loads(headers)
        except Exception:
            headers = {}
    # 列表式协议也允许 [status, mime, body, headers]。只有在源明确
    # 返回空 body 且把播放地址放在请求参数里时才走 HLS 重定向，避免
    # 改写源已经自行生成的 m3u8 内容。
    if (not body) and str(mime).lower().startswith(('application/vnd.apple.mpegurl', 'application/x-mpegurl')):
        target = params.get('url') or ''
        if target:
            return _hls_redirect(target, _headers(headers or params.get('header') or {}))
    return [status, str(mime), bytes(body), json.dumps(headers if isinstance(headers, dict) else {}, default=str)]


def release(key):
    with _lock:
        matches = [k for k in _spiders if k == key or k.startswith(key + '|')]
        spiders = [_spiders.pop(k) for k in matches]
    for spider in spiders:
        try:
            destroy = getattr(spider, 'destroy', None)
            if destroy is not None:
                destroy()
        except Exception:
            pass


# ================================================================
# R75：服务型 PY 直播源宿主。
#
# 有一类 .py 源不是 Spider，而是独立 HTTP 服务脚本：自己
# argparse 收端口、ThreadingHTTPServer + serve_forever，对外
# 提供 /health 与 /all.m3u 聚合订阅（频道清单分片直连上游
# CDN）。App 兼容这种源的方式是「改播放器/宿主、不改源」：
# 在本宿主进程内以线程方式按 __main__ 语义运行脚本原件
# （runpy + sys.argv 注入端口与脚本自带开关），再把它的
# /all.m3u 注册进 App 现有直播体系。源文件内容一字不改。
#
# 停服难点：server 对象由脚本 main() 内部创建，宿主拿不到
# 引用。故启动前临时把 http.server.ThreadingHTTPServer /
# HTTPServer 换成捕获子类，脚本 `from http.server import
# ThreadingHTTPServer` 拿到的就是捕获子类，实例一创建即
# 登记进 record，停服时对它 shutdown()+server_close()。
# 捕获到实例（或线程先死）后立即恢复原类与 sys.argv，宿主
# 全局状态污染窗口只覆盖脚本启动期。脚本若不用这两个类
# 起服务（如自写 socket），捕获不到实例，停服只能标记
# stopRequested 并如实回报 stopped=False——Python 线程
# 无法强杀，这一点不假装。
_services = {}
_services_lock = threading.Lock()
_service_start_lock = threading.Lock()
_stdout_tee_installed = False


class _ServiceLogTee:
    """脚本 print 的去向：原样透传原 stdout 的同时，把最近
    若干行收进当前服务 record 的环形缓冲，svcStatus 带回
    Dart 记日志。宿主/蜘蛛的 print 也会经过这里，只进最近
    一个服务的缓冲（诊断用途，不影响透传）。"""

    def __init__(self, original):
        self._original = original
        self._partial = ''

    def write(self, text):
        try:
            if self._original is not None:
                self._original.write(text)
        except Exception:
            pass
        try:
            self._partial += str(text)
            while '\n' in self._partial:
                line, self._partial = self._partial.split('\n', 1)
                line = line.strip()
                if not line:
                    continue
                _append_service_log(line)
        except Exception:
            pass
        return len(str(text))

    def flush(self):
        try:
            if self._original is not None:
                self._original.flush()
        except Exception:
            pass

    def isatty(self):
        return False


def _append_service_log(line):
    # R94：环形缓冲 300 行带递增序号，svcLogs 增量取；
    # 单行截 500 字，脱敏在 Dart 侧统一做。
    line = str(line).strip()
    if not line:
        return
    with _services_lock:
        records = list(_services.values())
    if not records:
        return
    record = records[-1]
    seq = int(record.get('log_seq') or 0) + 1
    record['log_seq'] = seq
    tail = record.setdefault('log_tail', [])
    tail.append([seq, line[:500]])
    del tail[:-300]


class _ServiceLogHandler(logging.Handler):
    """R94：脚本用 logging 输出时同样收进环形缓冲。"""

    def emit(self, record):
        try:
            _append_service_log(self.format(record))
        except Exception:
            pass


def _install_stdout_tee():
    global _stdout_tee_installed
    if _stdout_tee_installed:
        return
    _stdout_tee_installed = True
    try:
        sys.stdout = _ServiceLogTee(sys.stdout)
        sys.stderr = _ServiceLogTee(sys.stderr)
        handler = _ServiceLogHandler()
        handler.setLevel(logging.DEBUG)
        logging.getLogger().addHandler(handler)
    except Exception:
        pass


def _service_status(record):
    thread = record.get('thread')
    alive = bool(thread is not None and thread.is_alive())
    if record.get('error'):
        state = 'failed'
    elif alive and record.get('server') is not None:
        state = 'running'
    elif alive:
        state = 'starting'
    elif record.get('stop_requested'):
        state = 'stopped'
    else:
        state = 'exited'
    return {
        'state': state,
        'alive': alive,
        'port': int(record.get('bound_port') or record.get('port') or 0),
        'captured': record.get('server') is not None,
        'error': record.get('error') or '',
        'logTail': [item[1] for item in
                    list(record.get('log_tail') or [])[-20:]],
        'logSeq': int(record.get('log_seq') or 0),
    }


def service_start(key, path, argv):
    """以线程方式按 __main__ 运行服务型脚本原件。

    argv 由 Dart 按脚本自带约定拼好（[脚本路径, 端口, 脚本
    自带开关…]），这里只注入不改写。同一 key 已有活服务
    直接回报现状（幂等，Dart 侧决定是否重启）。阻塞等待
    捕获 server 实例/线程死亡最长 8 秒——脚本顶层若先联网
    预热才建 server，超时后回报 starting，Dart 继续轮询
    /health 与 svcStatus 判定就绪，不在此死等。
    """
    with _service_start_lock:
        with _services_lock:
            existing = _services.get(key)
        if existing is not None:
            status = _service_status(existing)
            if status['alive']:
                return status
        _install_stdout_tee()
        record = {
            'key': key,
            'path': path,
            'argv': list(argv or []),
            'port': 0,
            'bound_port': 0,
            'server': None,
            'thread': None,
            'error': '',
            'stop_requested': False,
            'log_tail': [],
            'log_seq': 0,
        }
        # argv 里第一个纯数字参数即 Dart 选定的端口（位置参数
        # 或 --port 值两种拼法都命中），仅作状态回报兜底，
        # 真实绑定端口以捕获实例的 server_address 为准。
        for item in record['argv'][1:]:
            if str(item).isdigit():
                record['port'] = int(item)
                break
        folder = os.path.dirname(os.path.abspath(path))
        if folder not in sys.path:
            sys.path.append(folder)

        def capturing(base):
            class _Captured(base):
                def __init__(self, *args, **kwargs):
                    super().__init__(*args, **kwargs)
                    record['server'] = self
                    try:
                        record['bound_port'] = int(self.server_address[1])
                    except Exception:
                        pass
            return _Captured

        original_threading = http.server.ThreadingHTTPServer
        original_plain = http.server.HTTPServer
        http.server.ThreadingHTTPServer = capturing(original_threading)
        http.server.HTTPServer = capturing(original_plain)
        saved_argv = sys.argv

        def run_service():
            try:
                runpy.run_path(path, run_name='__main__')
            except SystemExit as exit_error:
                code = exit_error.code
                if code not in (None, 0):
                    record['error'] = '脚本退出 SystemExit(%s)' % (code,)
            except BaseException:  # noqa: B902 脚本异常原样回读
                record['error'] = traceback.format_exc(limit=8)[-2000:]

        thread = threading.Thread(
            target=run_service, name='pysvc-' + str(key)[:24], daemon=True)
        record['thread'] = thread
        with _services_lock:
            _services[key] = record
        sys.argv = list(record['argv']) or [path]
        try:
            thread.start()
            deadline = time.time() + 8
            while time.time() < deadline:
                if record.get('server') is not None or not thread.is_alive():
                    break
                time.sleep(0.05)
        finally:
            # 恢复宿主全局：脚本已拿到捕获子类对象，argparse
            # 也已在建 server 前解析完 argv，恢复不影响服务。
            http.server.ThreadingHTTPServer = original_threading
            http.server.HTTPServer = original_plain
            sys.argv = saved_argv
        return _service_status(record)


def service_status(key):
    with _services_lock:
        record = _services.get(key)
    if record is None:
        return {'state': 'none', 'alive': False, 'port': 0,
                'captured': False, 'error': '', 'logTail': [],
                'logSeq': 0}
    return _service_status(record)


def service_logs(key, since=0):
    """R94：增量取服务脚本日志（print/logging 捕获）。

    since 为上次拿到的最大序号；返回 seq>since 的行
    （最多 120 行）与当前最大序号。无记录回空。
    """
    with _services_lock:
        record = _services.get(key)
    if record is None:
        return {'lines': [], 'seq': 0}
    try:
        since = int(since or 0)
    except Exception:
        since = 0
    items = [item for item in list(record.get('log_tail') or [])
             if int(item[0]) > since][-120:]
    return {'lines': [item[1] for item in items],
            'seq': int(record.get('log_seq') or 0)}


def service_stop(key):
    """停服：捕获到 server 实例则 shutdown+close 并等线程
    退出（有界 4 秒）；捕获不到则只标记并如实回报
    stopped=False（线程无法强杀，端口可能仍被占，Dart
    换端口重试的依据）。"""
    with _services_lock:
        record = _services.pop(key, None)
    if record is None:
        return {'stopped': True, 'state': 'none', 'error': ''}
    record['stop_requested'] = True
    server = record.get('server')
    thread = record.get('thread')
    if server is None:
        alive = bool(thread is not None and thread.is_alive())
        return {'stopped': not alive,
                'state': 'starting' if alive else 'exited',
                'error': '未捕获到 server 实例，无法主动停服' if alive else ''}
    try:
        # shutdown 必须在 serve_forever 线程之外调用（本桥
        # 线程满足）；poll_interval 默认 0.5s，阻塞有界。
        server.shutdown()
        server.server_close()
    except Exception as error:  # noqa: BLE001
        return {'stopped': False, 'state': 'running',
                'error': '%s: %s' % (type(error).__name__, error)}
    if thread is not None:
        thread.join(timeout=4)
    alive = bool(thread is not None and thread.is_alive())
    return {'stopped': not alive,
            'state': 'running' if alive else 'stopped',
            'error': 'shutdown 后脚本线程仍未退出' if alive else ''}
