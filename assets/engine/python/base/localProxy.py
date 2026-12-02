class Proxy:
    """本机代理的地址。端口由宿主在启动时写入。"""

    port = 9978

    @classmethod
    def getPort(cls):
        return cls.port

    @classmethod
    def getUrl(cls, local=True):
        return 'http://127.0.0.1:%d/proxy' % cls.port
