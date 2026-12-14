# -*- coding: utf-8 -*-
# iOS 版的 Python 源宿主。安卓由 Chaquopy 直接调用 runner.py，电脑版是标准输入 / 输出的子进程（desktop_host.py）；
# iOS 不能起子进程，解释器嵌在应用里（serious_python），这里通过它自带的进程内 bridge 收发 JSON。
# 打包时 runner.py 和 base/ 从 android/app/src/main/python 复制过来，两边用同一份。
import os


def _startup_status(value):
    path = os.environ.get('BCL_PY_STATUS')
    if not path:
        return
    try:
        with open(path, 'w', encoding='utf-8') as output:
            output.write(value)
            # R52：flush+fsync 落盘。旧版只 write 就 close，状态推进
            # （尤其「已注册」一档）可能滞留在缓冲/页缓存里，Dart 侧
            # 读到的状态停在上一档，误判卡点。失败仍不抛。
            output.flush()
            os.fsync(output.fileno())
    except Exception:  # noqa: BLE001
        pass


_startup_status('加载 Python 标准库')

import json
import sys
import threading
import traceback

try:
    import dart_bridge
except BaseException:  # noqa: B902
    _startup_status('dart_bridge 导入失败:\n' + traceback.format_exc())
    raise

_startup_status('dart_bridge 已导入，注册中')

# R52：这一段旧版无 try 保护、失败不写状态——真机状态恰好停在上一档
# 「dart_bridge 已导入，注册中」，无法区分是卡死在这里还是更后面。
# 现在异常写状态 traceback 后 re-raise；__file__ 未定义（嵌入式宿主
# 不保证注入）时用 sys.argv[0]/cwd 兜底，不因 NameError 崩。
try:
    _script = globals().get('__file__') or (sys.argv[0] if sys.argv else '')
    _script_dir = (os.path.dirname(os.path.abspath(_script))
                   if _script else os.getcwd())
    sys.path.insert(0, _script_dir)

    _home = os.environ.get('BCL_PY_HOME')
    if _home:
        os.makedirs(_home, exist_ok=True)
        os.chdir(_home)
except BaseException:  # noqa: B902
    _startup_status('sys.path/chdir 失败:\n' + traceback.format_exc())
    raise

_startup_status('sys.path/chdir 完成 script_dir=%s cwd=%s'
                % (_script_dir, os.getcwd()))

_runner_module = None
_runner_lock = threading.Lock()


def _runner():
    """延迟加载宿主和第三方依赖，让 bridge 先就绪并能把导入异常传回 Dart。"""
    global _runner_module
    if _runner_module is not None:
        return _runner_module
    with _runner_lock:
        if _runner_module is None:
            # iOS 上 OpenSSL 读不到系统证书：urllib 等也用 certifi 那份。
            try:
                import certifi
                os.environ.setdefault('SSL_CERT_FILE', certifi.where())
                os.environ.setdefault('REQUESTS_CA_BUNDLE', certifi.where())
            except Exception:  # noqa: BLE001
                pass
            import runner as loaded  # noqa: E402
            _runner_module = loaded
    return _runner_module


def _handle(request):
    op = request.get('op')
    if op == 'ping':
        return sys.version.split()[0]
    runner = _runner()
    if op == 'call':
        return runner.call(request['key'], request['path'], request.get('ext', ''),
                           request['method'], request.get('args', '[]'))
    if op == 'proxy':
        import base64
        rs = runner.proxy(request['params'])
        headers = rs[3] if len(rs) > 3 else '{}'
        if not isinstance(headers, str):
            headers = json.dumps(headers or {}, default=str)
        return {
            'status': int(rs[0]),
            'mime': str(rs[1]),
            'body': base64.b64encode(bytes(rs[2] or b'')).decode('ascii'),
            'headers': headers,
        }
    if op == 'port':
        runner.set_port(request['port'])
        return ''
    if op == 'netProxy':
        runner.set_proxy(request.get('url', ''))
        return ''
    if op == 'release':
        runner.release(request['key'])
        return ''
    # R75：服务型 PY 直播源（独立 HTTP 服务脚本）启停/状态，
    # 见 runner.service_start。argv 由 Dart 按脚本自带约定拼。
    if op == 'svcStart':
        return runner.service_start(request['key'], request['path'],
                                    request.get('argv', []))
    if op == 'svcStop':
        return runner.service_stop(request['key'])
    if op == 'svcStatus':
        return runner.service_status(request['key'])
    if op == 'svcLogs':
        return runner.service_logs(request['key'],
                                   request.get('since', 0))
    raise ValueError('unknown op %s' % op)


try:
    _bridge_port = int(os.environ['BCL_PY_BRIDGE_PORT'])
except BaseException:  # noqa: B902 环境变量未注入时把原因写进状态文件
    _startup_status('BCL_PY_BRIDGE_PORT 读取失败:\n' + traceback.format_exc())
    raise

# R52：写实际 port 值，与 Dart 日志的 bridge.port 对照——两边不一致
# 即环境变量注入/转发出了问题（重复 run 只转发已知变量名等）。
_startup_status('port=%d' % _bridge_port)


def _reply(message):
    data = json.dumps(message, ensure_ascii=False).encode('utf-8')
    dart_bridge.send_bytes(_bridge_port, data)


def _work(request):
    try:
        _reply({'id': request['id'], 'ok': True, 'result': _handle(request)})
    except BaseException as error:  # noqa: B902 源里什么异常都可能抛
        try:
            _reply({'id': request.get('id'), 'ok': False,
                    'error': '%s: %s' % (type(error).__name__, error)})
        except Exception:  # noqa: BLE001
            pass


def _receive(payload):
    try:
        request = json.loads(bytes(payload).decode('utf-8'))
    except Exception:  # noqa: BLE001
        return
    threading.Thread(target=_work, args=(request,), daemon=True).start()


def main():
    # R52：注册调用前后各写一档。官方 C 源码里 set_enqueue_handler_func
    # 只插链表、返回 None、无锁不阻塞——若状态停在「调用注册」不推进，
    # 说明卡在 native 调用本身（与官方语义矛盾，指向二进制/链接问题）；
    # 推进到「已注册」而 Dart send 仍 false，则指向两半注册表分裂。
    _startup_status('调用注册 port=%d' % _bridge_port)
    dart_bridge.set_enqueue_handler_func(_bridge_port, _receive)
    _startup_status('已注册 port=%d python=%s'
                    % (_bridge_port, sys.version.split()[0]))
    threading.Event().wait()


try:
    main()
except BaseException:  # noqa: B902 注册失败把 traceback 写进状态文件供 Dart 读回
    _startup_status('main 启动失败:\n' + traceback.format_exc())
    raise
