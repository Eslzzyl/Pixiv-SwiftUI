# Pixiv API HTTP/3 候选地址对照

从仓库根目录运行，需要 macOS、Xcode 命令行工具、Python 3 和 [NativeCurlCore](../README.md)。

```sh
scripts/network-lab/edges/probe.py --rounds 3 --seed 2026 --output /tmp/pixiv-edges.jsonl
```

工具会保留已有文件，请选择新的输出路径。省略 `--output` 则打印 JSONL。每轮对五个 IPv4 各发一次公开 GET，按种子打乱顺序、逐个执行，每次新建连接。默认三轮，上限四轮。请求为 `https://app-api.pixiv.net/v2/search/autocomplete?word=cat`，无账户凭据。保留目标 URL、SNI 和证书校验，禁用代理与跳转，强制 HTTP/3，连接和总时限分别为 3、5 秒。响应体和可执行文件在临时目录中，运行结束时删除。

整组开始和结束时各查一次 `app-api.pixiv.net` 的 A 记录，分别通过两个应用内置 IP 访问 `cloudflare-dns.com`。使用 HTTP/3、DNS 二进制报文和 `application/dns-message`，固定查询 ID 便于复现，处理别名并最多保留四个有效地址。应用的 DoH 查询会错峰启动，这里的两个时间点用来观察答案变化。额外返回的地址列入 `doh_only_unprobed_ips`，测试集合始终固定。

`curl_code` 表示传输结果；`http_status`、`http_version`、`actual_ip` 记录实际响应和对端；`tls_verify_result` 在握手完成或进入发送阶段后记录。`tls_handshake_us`、`first_byte_us`、`total_us` 从请求起点计时，空值表示缺少该阶段记录。`send_phase_reached` 来自 curl 发送前回调，用于区分建连/握手超时、等待响应超时和收到首字节后的超时。`joint` 分开统计同一轮的传输失败、HTTP 状态异常和 API 内容检查失败。只读请求的 HTTP 400 可以完成传输，`api_sanity_ok` 则要求 HTTP/3、200 和有效的 `tags` JSON。

## 2026-12-29 实测

[原始记录](results.jsonl)：02:38:37–02:38:45 UTC，arm64、libcurl 8.24.0、OpenSSL 4.1.1、ngtcp2 1.27.0，首行包括静态库 SHA-256。三轮 15 次均连到指定地址，通过 TLS 校验并收到 HTTP/3 响应。全部返回 HTTP 400。02:39:40 UTC 对首个地址另做一次内容核验，错误为 OAuth `invalid_request`，要求检查 Access Token；这条 `content_check` 独立于配对统计。

| 地址 | 握手中位数 ms | 收完 400 中位数 ms | 来源 |
| --- | ---: | ---: | --- |
| 104.18.42.239 | 150.678 | 355.348 | 应用内置、DoH、PixEz |
| 172.64.145.17 | 142.760 | 351.344 | 应用内置、DoH |
| 172.64.145.1 | 151.611 | 370.056 | PixEz |
| 104.18.10.118 | 156.303 | 362.142 | PixEz |
| 104.18.11.118 | 145.666 | 385.560 | PixEz |

两次 DoH 的地址集合都与应用内置集合相同，TTL 分别为 295 和 299 秒。本次观察到三个额外可达候选。样本中传输失败为零，故障相关系数没有定义；是否能在两个内置地址同时超时时提供帮助，需要在故障时段配对测量。
