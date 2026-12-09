# -*- coding: utf-8 -*-
# Python 源的基类，接口与 PyramidStore（CatVod）的 base.spider 保持一致，
# 这样网上流传的 TVBox Python 源不用改就能加载。
import json
import re
import urllib.parse

try:
    import requests
except Exception:  # noqa: BLE001 打包缺失时不让整个基类导入失败
    # R49：requests 在 requirements.txt 里正常打包；万一某轮
    # 打包漏了它，裸 import 会让所有 `from base.spider import
    # Spider` 的源在加载期整片失败（upload.py 有兜底类所以
    # 幸免，多数源没有）。保护后基类可导入，不用 fetch 的源
    # 照常工作，用 fetch 的在调用点报明确错误。
    requests = None

from base.localProxy import Proxy

if requests is not None:
    try:
        requests.packages.urllib3.disable_warnings()
    except Exception:  # noqa: BLE001
        pass


def _require_requests():
    if requests is None:
        raise RuntimeError('requests 未打包进 Python 运行时，无法使用 fetch/post')
    return requests


class Spider(object):

    def __init__(self):
        self.extend = ''

    def init(self, extend=""):
        pass

    def homeContent(self, filter):
        pass

    def homeVideoContent(self):
        pass

    def categoryContent(self, tid, pg, filter, extend):
        pass

    def detailContent(self, ids):
        pass

    def searchContent(self, key, quick, pg="1"):
        pass

    def playerContent(self, flag, id, vipFlags):
        pass

    def liveContent(self, url):
        pass

    def localProxy(self, param):
        pass

    def isVideoFormat(self, url):
        pass

    def manualVideoCheck(self):
        pass

    def action(self, action):
        pass

    def destroy(self):
        pass

    def getName(self):
        pass

    def getDependence(self):
        return []

    def download(self, path, url):
        """PyramidStore 兼容的依赖下载钩子。"""
        response = self.fetch(url, timeout=30, stream=True)
        with open(path, 'wb') as out:
            for chunk in response.iter_content(1024 * 64):
                if chunk:
                    out.write(chunk)
        return ''

    def loadSpider(self, name):
        return self.loadModule(name).Spider()

    def loadModule(self, name):
        import runner
        return runner.load_dependence(name)

    def regStr(self, reg, src, group=1):
        m = re.search(reg, src)
        src = ''
        if m:
            src = m.group(group)
        return src

    def removeHtmlTags(self, src):
        clean = re.compile('<.*?>')
        return re.sub(clean, '', src)

    def cleanText(self, src):
        clean = re.sub('[\U0001F600-\U0001F64F\U0001F300-\U0001F5FF\U0001F680-\U0001F6FF\U0001F1E0-\U0001F1FF]', '',
                       src)
        return clean

    def fetch(self, url, params=None, cookies=None, headers=None, timeout=5, verify=True, stream=False,
              allow_redirects=True):
        rsp = _require_requests().get(url, params=params, cookies=cookies, headers=headers, timeout=timeout, verify=verify,
                           stream=stream, allow_redirects=allow_redirects)
        rsp.encoding = 'utf-8'
        return rsp

    def post(self, url, params=None, data=None, json=None, cookies=None, headers=None, timeout=5, verify=True,
             stream=False, allow_redirects=True):
        rsp = _require_requests().post(url, params=params, data=data, json=json, cookies=cookies, headers=headers,
                            timeout=timeout, verify=verify, stream=stream, allow_redirects=allow_redirects)
        rsp.encoding = 'utf-8'
        return rsp

    def get(self, url, **kwargs):
        """一些旧 Python 源把 get() 当作 fetch() 的兼容别名。"""
        return self.fetch(url, **kwargs)

    def head(self, url, **kwargs):
        return _require_requests().head(url, **kwargs)

    def request(self, method, url, **kwargs):
        rsp = _require_requests().request(method, url, **kwargs)
        rsp.encoding = 'utf-8'
        return rsp

    def html(self, content):
        from lxml import etree
        return etree.HTML(content)

    def str2json(self, str):
        return json.loads(str)

    def json2str(self, str):
        return json.dumps(str, ensure_ascii=False)

    def getProxyUrl(self, local=True):
        site_key = getattr(self, '_site_key', '')
        suffix = f'&siteKey={urllib.parse.quote(site_key)}' if site_key else ''
        return f'{Proxy.getUrl(local)}?do=py{suffix}'

    def postJson(self, url, data=None, headers=None, **kwargs):
        response = self.post(url, json=data, headers=headers, **kwargs)
        try:
            return response.json()
        except Exception:
            return {}

    def getJson(self, url, **kwargs):
        response = self.fetch(url, **kwargs)
        try:
            return response.json()
        except Exception:
            return {}

    def isVideoFormat(self, url):
        return bool(re.search(r'\.(m3u8|mp4|mkv|flv|ts|mov|avi|webm|mpd)(?:\?|$)', str(url), re.I))

    def manualVideoCheck(self):
        return False

    def log(self, msg):
        if isinstance(msg, dict) or isinstance(msg, list):
            print(json.dumps(msg, ensure_ascii=False))
        else:
            print(f'{msg}')

    def getCache(self, key):
        encoded = urllib.parse.quote(str(key), safe='')
        value = self.fetch(f'http://127.0.0.1:{Proxy.getPort()}/cache?do=get&key={encoded}', timeout=5).text
        if len(value) > 0:
            if value.startswith('{') and value.endswith('}') or value.startswith('[') and value.endswith(']'):
                value = json.loads(value)
                if type(value) == dict:
                    if not 'expiresAt' in value or value['expiresAt'] >= int(__import__('time').time()):
                        return value
                    else:
                        self.delCache(key)
                        return None
            return value
        else:
            return None

    def setCache(self, key, value):
        if type(value) in [int, float]:
            value = str(value)
        if len(value) > 0:
            if type(value) == dict or type(value) == list:
                value = json.dumps(value, ensure_ascii=False)
        encoded = urllib.parse.quote(str(key), safe='')
        r = self.post(f'http://127.0.0.1:{Proxy.getPort()}/cache?do=set&key={encoded}', data={"value": value}, timeout=5)
        return 'succeed' if r.status_code == 200 else 'failed'

    def delCache(self, key):
        encoded = urllib.parse.quote(str(key), safe='')
        r = self.fetch(f'http://127.0.0.1:{Proxy.getPort()}/cache?do=del&key={encoded}', timeout=5)
        return 'succeed' if r.status_code == 200 else 'failed'
