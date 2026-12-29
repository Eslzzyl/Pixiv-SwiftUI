# 官方图床 HTTP/3 与 URLSession 对照

在仓库根目录执行。依赖和二进制路径见[实验入口](../README.md)。

```sh
scripts/network-lab/images/run.sh
LAB_LIMIT_ONE=1 scripts/network-lab/images/run.sh
```

每轮测一个无凭据的 API 请求、两份相同的公开插画缩略图和同一文件的前 1024 字节。样本来自仓库 `SpotlightRelatedSection.swift` 预览，路径为 `i.pximg.net/c/260x260_80/img-master/img/2025/06/19/17/30/01/131734918_p0_square1200.jpg`。临时程序退出时清理，图片保存在进程内存。两条路径均设置 Pixiv Referer，保留 TLS 证书及主机名校验，关闭显式代理。

- URLSession 对图片采用项目路由：`s.pximg.net`、`Host: i.pximg.net`、`assumesHTTP3Capable=false`，临时会话，macOS 15.4 起启用经典加载。基线中的无认证 API 同样走 URLSession；应用直连时 API 走 NativeCurl。图片协议以 `transactions` 的实际协商结果为准。
- NativeCurl 保留原始 URL，强制 HTTP/3。先测系统 DNS，再以 `CURLOPT_CONNECT_TO` 逐个指定五个目标地址。`shared` 共用一个 multi；`separate` 用一个 API multi 和一个图片 multi。默认使用项目上限：总连接 24，单主机 6，每连接并发流 6，缓存 16，开启 `PIPEWAIT`。`LAB_LIMIT_ONE=1` 将单主机上限改成 1，用于研究排队。工具每 10 ms 驱动 multi，应用使用事件轮询。
- 最后一组在 100 ms 时取消编号 1；URLSession 调用 `cancel()`，NativeCurl 移除 easy handle，并以 `curl=42` 标记主动取消。其余任务照常执行。

## 读数

`request=0/1/2/3` 依次为 API、完整图片、完整图片、Range。`first` 包括错误与取消；`first_image` 为首份 HTTP 200 且 ImageIO 能打开的图片接收时间，缺失记作 −1；`all` 为整批完成时间。完整图片另记录 SHA-256 与解码尺寸。`range_matches=yes` 要求状态 206、1024 字节并与同批完整图片前缀一致。`version=30` 为 HTTP/3，`curl=28` 为超时。`connections` 为各 easy handle 的新建连接数之和。`cpu` 为进程累计 CPU 秒数，包含启动与图像处理。URLSession 事务编号从 1 开始，`reused` 表示连接复用。

## 2026-12-29 实测

[默认六连接参数](results-six.txt)：URLSession 使用 HTTP/2。五个候选 IP、两种 multi 布局共 10 批，全部通过 HTTP/3 取得两份 260×260 缩略图，完整文件 21820 字节，SHA-256 与 URLSession 一致，10 次 Range 均匹配。每批共建两条连接。系统 DNS 下两个 HTTP/3 组都在约 4 秒连接超时。三种取消实验中第二张完整图片和 Range 均成功。无认证 API 返回 HTTP 400。

| 受控因素 | 共享池首图中位数 | 分池首图中位数 | 每组样本 |
|---|---:|---:|---:|
| [CONNECT_TO，单主机上限 6](results-six.txt) | 421 ms | 364 ms | 五个 IP 各一次 |
| [CONNECT_TO，单主机上限 1](results-connect.txt) | 685 ms | 336 ms | 五个 IP 各一次 |

单主机上限 1 时，两个域名共用相同连接目标会产生额外等待；[离线跨域实验](../weak/README.md)独立控制了该因素。公网采样顺序固定，CPU、时延与池布局的因果关系请以受控对照评估。

[资源复测](results-resources.txt)使用六连接上限。`peak_rss_bytes` 来自 Darwin `getrusage`，统计整个进程峰值，包括运行库。URLSession 的 `cancel_callback_ms` 从调用取消前计到 completion 入口；NativeCurl 的 `cancel_remove_ms` 包含移除 handle、读取状态和打印，两个指标终点不同。该轮 URLSession 首图耗时 1529 ms，上一轮为 533 ms，说明公网对照需要多轮交替测量。

| 路径 | 首图 ms | 整批 ms | CPU ms | 峰值 RSS MiB | 主动取消 ms |
|---|---:|---:|---:|---:|---:|
| URLSession | 1529 | 1987 | 27 | 18.34 | 2.895 |
| 共享 multi | 359 | 389 | 42 | 18.25 | 0.872 |
| 独立 multi | 368 | 453 | 50 | 18.23 | 0.373 |

前四列使用常规组，NativeCurl 取五个 IP 的中位数，URLSession 为一次；取消列取各自单次取消组。

[早期缩略图记录](results.txt)使用 `CURLOPT_RESOLVE` 与单主机上限 1；[头像记录](results-initial.txt)为 `i.pximg.net` 头像和 `s.pximg.net` 默认头像，五个候选地址均可用 HTTP/3 获取。早期 `independent` 指每请求一个 multi。所有实测使用公开小图；大图吞吐、长时间滚动、移动网络与设备功耗属于其他测量项目。
