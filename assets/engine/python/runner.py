# -*- coding: utf-8 -*-
# 宿主与 Python 源之间的一层薄封装：按文件加载源、转发调用、把结果统一成 JSON 字符串。
import hashlib
import importlib.util
import inspect
import json
import os
import re
import sys
import threading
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
