# Pixiv ECH 与 TCP 实验

## 发布库与应用验证

[原生库 native-0.1.3](https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/tag/native-0.1.3) 携带 [curl 局部补丁](../../patches/curl-ech-apple-sectrust.patch)。[公网记录](native-0.1.3.json) 的两组 `ech-default-trust` 均由 Apple SecTrust 完成证书校验，返回 HTTP 400。`reuse.new_connections=0` 表示复用已有连接；`fresh.new_connections=1` 和 `fresh_session_resumed=1` 表示新 TCP 连接恢复了 TLS 会话。错误 ECH 配置返回 101。HTTP/3 对照也在同一产物上运行。

```sh
lab=scripts/network-lab/ech
net=Pixiv-SwiftUI/Core/Network
work=$(mktemp -d -t pixiv-ech)
xcrun swiftc -swift-version 6 "$net/PixivDirectDNSMessage.swift" "$net/PixivECHResolver.swift" "$lab/ResolverTests.swift" -o "$work/resolver" && "$work/resolver"
"$lab/validation/run.sh"
ECH_REUSE=1 "$lab/build-and-run.sh" --artifact > "$work/verified.json"
"$lab/build-and-run.sh" --patched > "$work/patched.json"
python3 scripts/network-lab/weak/build.py --live
```

`--artifact` 直接链接发布库；`--patched` 临时编译带补丁的上游 curl。Swift 离线用例覆盖 DNS 编码、过期、共享查询、单个等待者取消、配置拒绝和网络重置。`--live` 通过 Swift 请求协调器和 NativeCurl 直接 POST 到 AliDNS，使用公开 API 和图片验证两种直连模式。配置查询、API、图片均启用证书校验。

本地 `validation/run.sh` 使用临时 CA 和 Go TLS 服务，检查未受信任的根、过期证书、错误域名、错误 ECH 配置、连接复用和禁用会话缓存后的新连接。单独执行 `ECH_CASE=resumption scripts/network-lab/ech/validation/run.sh` 可复现 Go 服务端与 OpenSSL 客户端恢复 ECH 会话时的互操作错误：服务端报告 `tls: error decoding message`，客户端返回 curl 35。上游原版和补丁版均出现此现象，公网结果见[发布库记录](native-0.1.3.json)。

## 早期实验（native-0.1.2）

`native-comparison.json` 记录 2026-12-29 02:52:35 UTC 的直接连接：两组 IP 使用同一公开请求 `GET https://app-api.pixiv.net/v2/search/autocomplete?word=cat`，证书链和主机名校验均开启。临时编译的 curl 负责 TCP，项目现有 NativeCurl 负责 HTTP/3。

| 地址 | 普通 TCP | 严格 ECH / TCP | 项目 HTTP/3 |
| --- | --- | --- | --- |
| 104.18.10.118 | TLS 错误 35，连接重置 | ECH accepted、证书验证通过、HTTP 400 | 证书验证通过、HTTP/3、HTTP 400 |
| 104.18.11.118 | TLS 错误 35，连接重置 | ECH accepted、证书验证通过、HTTP 400 | 证书验证通过、HTTP/3、HTTP 400 |

ECH 使用 `hard`、指定 ECHConfigList 和 TLS 1.3。curl 的 OpenSSL 后端报告 `ECH: result 'succeeded'`，OpenSSL 验证链，curl 校验内层主机名；结果中的 `verify_result=0`、`openssl_verified=true` 和 `ech_status_succeeded=true` 对应这些条件。HTTP/3 使用 `CURL_HTTP_VERSION_3ONLY`，由 Apple SecTrust 验证，结果中的协议值 `30` 代表 HTTP/3。TCP 的协议值 `2` 代表 HTTP/1.1。

修改 ECH config ID 的对照返回 `CURLE_ECH_REQUIRED`（101），严格握手失败。默认信任配置对照返回错误 35，并报告 `ECH: result 'bad name (unexpected)'`。完整数据包含各请求的目标 IP、配置摘要、计时和缓存状态；HTTP 400 的具体原因需要依据响应内容另行确认。每种情况各一次，计时属于单次观察。`go-app-comparison.json` 使用 Go 独立复核两组 IP：ECH 与证书校验成功，HTTP 400；错误配置被拒绝。

## 复现

需要 macOS arm64、Go 1.24 或更新版本、CMake、Ninja、Perl、C 编译器以及仓库现有 macOS NativeCurl artifact：

```sh
# 合成 DNS 响应与缓存自检
go run scripts/network-lab/ech/main.go -mode offline

# 构建临时 curl 并运行 App API 对照
scripts/network-lab/ech/build-and-run.sh > /tmp/pixiv-ech-native.json

# 加入服务端到客户端方向的延迟对照
ECH_DELAY=1 scripts/network-lab/ech/build-and-run.sh > /tmp/pixiv-ech-delay.json

# Go 实现的 App API TCP 对照
go run scripts/network-lab/ech/main.go -mode run -host app-api.pixiv.net > /tmp/pixiv-ech-go.json
```

构建脚本创建独立临时目录，下载并校验项目 `scripts/build_native_curl.sh` 固定的 curl 8.24.0 与 OpenSSL 4.1.1 源码 SHA-256。curl 以 `USE_ECH=ON` 编译；OpenSSL 源码用于生成匹配的头文件，链接时先使用新 curl 静态库，再使用项目 artifact 中的 OpenSSL 和其他依赖。实验性 curl 的网络协议配置仅启用本实验所需的 TCP；HTTP/3 对照直接链接现有项目 artifact。项目二进制和源码均保持原样。编译结果默认随临时目录清理；设置 `ECH_KEEP=1` 可保留，设置 `ECH_SOURCE_CACHE` 为包含两个原始压缩包的目录可复用下载，脚本仍校验 SHA-256。源代码下载使用当前网络环境的代理设置。

DNS 和 Pixiv 请求均直接连接。程序通过 `https://223.5.5.5/dns-query` 发送 RFC 8484 二进制查询，验证该 IP 的 TLS 证书，获取 `cloudflare-ech.com` 的 HTTPS 记录和 ECHConfigList；Pixiv 请求固定表中两个地址，并以 `app-api.pixiv.net` 作为内层名称和证书校验名称。HTTP 响应只记录状态，实验使用公开请求。证书验证、主机名验证、严格 ECH 与 HTTP/3-only 均由相应传输明确设置。每次传输使用独立进程，连接、握手和 DoH 均有超时。

TCP 实验使用本机 `/etc/ssl/cert.pem` 作为 OpenSSL CA 文件；`ECH_CA_BUNDLE` 可指定受信任的 CA 文件。HTTP/3 对照使用现有项目的 Apple SecTrust 配置，两种信任策略的配置范围可能不同。环境变量 `ECH_DEBUG=1` 可向标准错误输出相关 TLS/ECH 诊断。

## 延迟对照

`ECH_DELAY=1` 在原有直连样本后追加 12 次请求。每个 IP 分别测 0、200、600 ms 额外下行延迟，两 IP 交换协议顺序。每次创建独立回环端口，向固定的公网 IP:443 转发原始加密流量。TCP 按顺序转发字节，UDP 保持数据报；以接收时刻加指定延迟安排下行交付。TLS 仍由原生客户端与远端协商，配置来自同一套缓存。

带 `inbound_delay_ms` 字段的记录中，`ip` 是出站目标，`remote_ip_matches` 检查 curl 套接字连接到回环主机，`total_us` 计入转发和公网请求时间，排除获取 ECH 配置和创建探针进程。TCP 的本地握手和对外握手分开完成，TCP ACK 由内核即时处理，QUIC ACK 受下行延迟影响。该实验测量客户端推迟收到加密数据的代价，完整链路的丢包、拥塞与 RTT 变化需要独立测量。

[追加实测](delay-comparison.json)：每格为两个 IP 的 `total_us` 换算成毫秒，按 `104.18.10.118`、`104.18.11.118` 排列。前两行分别为直连和经过回环但无额外延迟的对照。所有列出的请求均通过证书校验并返回 HTTP 400，ECH 组全部确认被接受。

| 路径 | 严格 ECH / TCP，ms | HTTP/3，ms |
|---|---:|---:|
| 公网直连 | 487 / 502 | 444 / 357 |
| 回环，0 ms | 510 / 2755 | 1303 / 380 |
| 回环，200 ms | 900 / 814 | 1549 / 1548 |
| 回环，600 ms | 1634 / 1686 | 1883 / 1538 |

零延迟组最快与最慢相差约 2.4 秒。两种协议在附加延迟下均完成了传输，长期速度排序需要多时段配对样本。

## 信任路径与接入

`native-0.1.2` 中的 curl 8.24.0 / OpenSSL 4.1.1 对 `CURLOPT_ECH` 返回 `CURLE_NOT_BUILT_IN`（4），见 `native-result.txt`。当时的脚本采用 curl 的 `USE_ECH` 默认关闭配置。临时版本开启 ECH 后，`hard` 和 `ecl:` 设置均成功，见 `experimental-native-result.txt`。

OpenSSL 4.1.1 的 ECH 状态同时考虑 ECH 接受结果和 `SSL_get_verify_result`。在本机默认 Apple SecTrust 路径，curl 在 SecTrust 校验前检查该状态，实验观察到 `bad name`；指定 CA 文件后，OpenSSL 完成链验证，ECH 状态变为 `succeeded`。这说明接入需要明确选择并验证信任路径；其他设备的信任库、证书策略及连接复用行为需要单独验证。

当前构建为五个目标架构启用 ECH。应用与脚本对新的 easy handle 先设置 `hard` 再设置 `ecl:<base64 ECHConfigList>`，逐项检查返回值。curl 将 ECH 标记为实验性功能。

## DNS 缓存与其他数据

缓存保存在进程内，有效期为 HTTPS 记录 TTL 减 HTTP `Age`，并受 HTTP `max-age` 限制；`no-store` 和 `no-cache` 响应供当前请求使用。计时从 DoH 请求开始，同时比较单调钟和墙钟。离线自检覆盖 TTL 10 秒、Age 3 秒时的复用与第 7 秒过期、时间跳跃、HTTP 缓存指令、过期响应和截断响应，输出见 `offline-result.txt`。解析器支持本实验使用的 HTTPS 服务模式；AliasMode、其他服务目标和 `mandatory` 参数会返回明确错误。

`result.json` 记录另一组 Go 实验：目标为 `www.pixiv.net`，两组地址的严格 ECH 和证书验证成功，HTTP 200；普通 TCP 握手被重置。数据记录 ECHConfigList 的摘要，原始配置仅用于内存中的当前请求。

参考：[curl 8.24.0 ECH 构建说明](https://github.com/curl/curl/blob/curl-8_24_0/docs/ECH.md)、[CURLOPT_ECH](https://github.com/curl/curl/blob/curl-8_24_0/docs/libcurl/opts/CURLOPT_ECH.md)、[Go crypto/tls](https://pkg.go.dev/crypto/tls#Config.EncryptedClientHelloConfigList)。
