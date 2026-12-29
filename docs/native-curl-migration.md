# HTTP/3 原生库迁移与维护

## 迁移目的

项目的 HTTP/3 直连原先使用 Swift 维护 HTTP/3 帧、QPACK、连接管理等实现。迁移后，HTTP/3 和 QUIC 的协议处理交由 libcurl、nghttp3、ngtcp2 及其 TLS 依赖完成；应用保留 Pixiv 特有的域名解析、节点选择、请求时限和重试策略。直连传输固定使用 HTTP/3，连接失败时在总时限内切换候选 IP，并按现有次数限制重试。

这项迁移减少了项目自行维护的协议代码，使项目能够通过更新依赖获得上游的协议兼容性和安全修复。受控测量显示，新传输在 Pixiv 热门标签接口上的请求耗时较短。

## 实测结果

2026-12-21 在同一台 Mac 上，对 Pixiv 登录态热门标签接口进行了两轮顺序 HTTP/3 测量。请求绕过本机代理，两版各发起 20 次请求，每轮由旧版和新版先发的次数各占一半。应用以 Debug 配置构建。

| 轮次 | 两版成功次数 | 旧版耗时中位数 | 新版耗时中位数 | 响应内容一致的配对 | 内容一致配对的耗时差中位数 |
|---|---:|---:|---:|---:|---:|
| 第一轮 | 各 20/20 | 310.0 ms | 242.7 ms | 18/20 | −58.9 ms |
| 第二轮 | 各 20/20 | 313.5 ms | 249.9 ms | 15/20 | −38.7 ms |

耗时差为新版减旧版。两轮测量中，新版耗时中位数分别减少 67.3 ms 和 63.6 ms；内容一致的配对也显示新版耗时较短。用户在设备上试用新版时未发现明显问题。

## 组成与职责

- `Pixiv-SwiftUI/Core/Network/PixivDirectConnection.swift`：将应用请求交给 libcurl，管理连接复用、流式接收、取消、时限和节点状态。
- `Pixiv-SwiftUI/Core/Network/PixivDirectDNSResolver.swift`：维护直连所需的 DNS 解析逻辑。
- `NativeCurl/Sources/NativeCurl/`：Swift 可调用的 C 接口与适配层。
- libcurl 负责 HTTP 请求和传输接口；nghttp3、ngtcp2 分别提供 HTTP/3 和 QUIC 实现；OpenSSL 提供 TLS 支持，nghttp2 提供 HTTP/2 支持。
- `scripts/build_native_curl.sh`：下载固定版本的上游源码、验证 SHA-256，编译并合并 Apple 平台静态库。
- `.github/workflows/build-native-curl.yml`：构建各平台切片、检查链接、组装 XCFramework 并发布开发用 Release。
- `NativeCurl/Package.swift`：固定 Release 资产 URL 和 SwiftPM checksum；Xcode 解析依赖时下载对应 ZIP。

当前上游版本以构建脚本中的下载地址和 SHA-256 为准。`native-x.y.z` 是项目原生库发布版本；每个 Release 的说明记录上游库版本。

自 `native-0.1.3` 起，构建脚本为各架构从已校验的压缩包提取独立 curl 源码，应用 [Apple SecTrust 补丁](../scripts/patches/curl-ech-apple-sectrust.patch)。OpenSSL 4.1.1 接受 ECH 且内层域名匹配、证书链仍需系统验证时，curl 继续执行主机名和 SecTrust 校验。升级 curl 或 OpenSSL 时需复核 `SSL_ECH_STATUS_BAD_NAME` 的含义、TLS 认证顺序以及 [ECH 正反例](../scripts/network-lab/ech/README.md)。补丁内容参与本地构建缓存键，应用补丁或检查编译特性失败会终止构建。

## 构建与发布

GitHub Actions 编译原生库并发布 XCFramework。主包通过 `Package.swift` 指向的 GitHub Release 下载二进制，SwiftPM 使用 checksum 校验下载结果。全新环境使用 Xcode 解析项目依赖即可接入原生库。

工作流支持推送 `native-x.y.z` 标签发布，也支持手动指定已有标签。矩阵分别构建 macOS arm64、macOS x86_64、iOS arm64、iOS Simulator arm64 和 iOS Simulator x86_64；各切片通过链接检查后合并为 XCFramework，Release 同时包含 ZIP、SHA-256 文件和双语说明。

源码压缩包和编译缓存由 Actions 缓存管理，缓存内容仍需经过源码哈希校验。GitHub Actions 缓存受 ref 作用域约束；不同标签之间的缓存命中取决于默认分支缓存是否存在。已有 Release 资产和标签应保持固定：SwiftPM 的 checksum 与发布 ZIP 对应。

## 维护迭代

1. 检查 libcurl、nghttp2、nghttp3、ngtcp2 和 OpenSSL 的版本、兼容关系及安全公告。更新脚本中的版本、下载 URL、SHA-256 和对应源码目录名；需要时同步调整构建选项。
2. 检查应用使用的 curl API、证书校验、HTTP/3 与候选 IP 切换、响应流、取消、连接复用和非幂等请求的重试行为。升级 TLS 或 QUIC 实现时尤其需要检查这些路径。
3. 提交构建脚本和 workflow 后，为该提交创建新的 `native-x.y.z` 标签并推送；等待五个切片的构建、链接检查与 Release 发布完成。发布失败时修正原因，再通过新的版本发布。
4. 使用发布 ZIP 对应的 URL 和 SHA-256 更新 `NativeCurl/Package.swift`，从干净的 SwiftPM 缓存解析依赖，构建 macOS、iOS 真机和模拟器目标。确认各目标从 Release 获取预期二进制。
5. 在设备上检查登录、常用 API、图片加载、网络切换和直连节点切换；需要比较性能时，在相同请求和网络条件下记录耗时、成功率及资源占用。完成验证后提交主包依赖更新。

缓存、构建工具、上游源码和二进制资产都属于维护范围。升级时保留依赖版本、产物 checksum 和验证结果，便于定位问题及选择已验证的版本。
