# luci-app-mitmproxy

在 OpenWrt 25.12（`aarch64_generic`，musl，Python 3.13）上运行 mitmproxy，并用 LuCI 页面查看 HTTP/HTTPS 请求。

默认关闭。启动后可以：

- 显式代理：客户端把 HTTP 代理设为 `路由器地址:8088`
- 透明代理：把进入 `br-lan` 的 TCP 80/443 重定向到 mitmproxy
- 下载 CA 证书，安装到自己的客户端后解密 HTTPS
- 在「服务 → HTTPS 抓包」查看最近请求、请求头和正文

记录写在 `/tmp/mitmproxy`，重启后清空。证书在 `/etc/mitmproxy`。

## 构建 apk

先完成本仓库的 OpenWrt 构建，使 `build/work/openwrt` 里有 host `apk` 和 musl 工具链。然后：

```bash
./scripts/build-mitmproxy-apk.sh
```

产物：

```text
dist/luci-app-mitmproxy-1.0.0-r1.apk
```

构建机会下载 mitmproxy 及其依赖的 musllinux aarch64 wheel，并用 Rust 1.95 交叉编译 `mitmproxy-rs`。PyPI 不提供这个扩展的 musl wheel。

## 安装

把 apk 拷到路由器后：

```bash
apk add --allow-untrusted /tmp/luci-app-mitmproxy-1.0.0-r1.apk
```

在内存根文件系统的测试环境里，如果 apk 提示软件包会在重启后丢失，再加上 `--force-non-repository`。实体路由器的根文件系统是持久的，不需要这个参数。

```bash
# only for a RAM-root test image
apk add --allow-untrusted --force-non-repository /tmp/luci-app-mitmproxy-1.0.0-r1.apk
```

`apk` 会按依赖安装 `python3-openssl`、`python3-ctypes` 等模块。装好后打开 LuCI 的「服务 → HTTPS 抓包」。

本包提供显式代理和透明代理。mitmproxy 的本机进程截获模式没有打包。

透明代理会和 OpenClash / Mihomo 的转发规则冲突，两者不要同时接管 80/443。
