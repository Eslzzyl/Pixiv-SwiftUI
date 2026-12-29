# HTTP/3 弱网实验

使用 macOS 上的项目 NativeCurlCore、Swift 6、`uv` 和 Python 3.12。先按[总入口](../README.md)准备依赖。首次获取 Python 包后可加 `uv run --offline`，`run.py` 的流量始终发往回环地址。另有显式公网命令 `python3 scripts/network-lab/weak/build.py --live`，通过 Swift 协调器验证 ECH 与 HTTP/3，要求无凭据 API 返回 400、官方缩略图哈希匹配、Range 返回 206 且前 1024 字节一致。

## 复现

在仓库根目录执行。输出使用新路径，已有文件会被保留。

```sh
lab=scripts/network-lab/weak
uv run --python 3.12 "$lab/run.py" --jobs 9 --output /tmp/pixiv-delivery.csv \
  --cases normal deadline stall both-stall stale flip partial cancel typing slow-origin down both-down cross-drop early-503 late-503 \
  --policies current interactive
uv run --python 3.12 "$lab/run.py" --jobs 6 --output /tmp/pixiv-controls.csv \
  --cases slow-origin stall stale --policies range post no-retry single
uv run --python 3.12 "$lab/run.py" --cases normal stall slow-origin \
  --policies current short:2000 hedge:1000 --jobs 6 --output /tmp/pixiv-small.csv
python3 "$lab/report.py" /tmp/pixiv-small.csv

uv run --python 3.12 "$lab/run.py" --campaign --jobs 12 --repeats 3 --output /tmp/pixiv-main.csv
uv run --python 3.12 "$lab/run.py" --followup --jobs 8 --repeats 3 --output /tmp/pixiv-extra.csv
uv run --python 3.12 "$lab/run.py" --cases normal down stall both-stall slow-origin rtt1500 \
  --policies budget:2000 budget:3000 budget:5000 current --jobs 10 --repeats 3 --output /tmp/pixiv-budget.csv
```

现成数据可直接查询：

```sh
python3 "$lab/report.py" "$lab/results.csv" --cases down stall partial stale --request q0
python3 "$lab/report.py" "$lab/followup.csv" --cases flip stale --request after
python3 "$lab/report.py" "$lab/followup.csv" --cases cross-normal cross-drop --request q1
```

[主实验](results.csv)覆盖 24 种场景、102 个场景和策略组合，各 3 轮；[追加实验](followup.csv)覆盖 16 个组合，各 3 轮。种子从 2026 起逐轮递增，偶数轮反向调度。各组独立 Swift 进程、连接池和两个 UDP 端口；`--jobs` 控制同时运行的组数，设为 1 可研究低竞争下的 CPU 指标。多进程会互相竞争 CPU，重传包数、Swift 退避抖动和事件循环唤醒时间也会变化。同一随机种子复用每条路径的丢包判定序列，重传和包序仍由真实 QUIC 实现决定。

## 应用策略复测

[常规与联想请求](delivery.csv)共 30 组，[重放限制与旧连接](controls.csv)共 12 组，每个组合 1 轮，使用 `native-0.1.3`。以下为本机受控延迟，单位毫秒。

| 场景 | 普通 GET | 搜索联想 GET |
|---|---:|---:|
| A 收到请求后挂起 | 10842 | 1244 |
| A 在握手前中断 | 3714 | 1231 |
| 节点反转后的下一次请求 | 10943 | 1107 |
| 两端正常，服务端处理 2.6 秒 | 2815 | 2815 |

慢服务端场景中，联想向两端各发一次请求，普通 GET 发一次。`partial` 同时挂起的两条流中，一条获得竞争名额，在 1249 ms 完成，另一条按原时限重试，耗时 10511 ms。`single` 的失效连接为 A1，重试建立 A2，下一次请求在 A2 上用时 107 ms。`deadline` 两次都在 500 ms 总时限附近返回超时。`typing` 取消前三次请求，最后一次完成。`post` 在服务器收到请求后挂起，服务器记录为一次。

## 实验实现

- `build.py` 从工作区读取 `PixivTransferCoordinator.send/run`、直连传输、候选评分、curl multi、传输回调、重试分类和退避代码，在临时目录编译命令行客户端。启动前校验源码锚点。保留应用的 3.5 秒连接超时、每轮 10 秒响应头时限和默认 1 次外层重试。实验分支通过临时源码适配注入，工作区的应用源文件保持原样。
- 实验固定 API 直连，跳过设置、路径监控和 URLSession 分支；用 A、B 和两个本地端口替代公网 DoH 与 IP，`CONNECT_TO` 指向 `127.0.0.1`，域名限定为 `api.lab.test`、`image.lab.test`。临时 CA 用于本次进程的 `CAINFO`，验证证书链和域名，系统钥匙串保持原样。`cross-*` 的第二域名也走 API 直连，模拟图片与 API 共用传输层的情形。
- `network.py` 在 aioquic 1.2.0 的 UDP 收发处延迟或丢弃完整报文；默认单向延迟 50 ms。HTTP/3 服务端另可控制响应头何时返回。成功要求状态 200、响应体与请求路径一致、响应节点可在服务端记录中找到。每批先单独验证正常连接。脚本检查预热、正常并发、断网与主动取消是否符合场景设定。
- `Probe.swift` 发出短 GET，竞争以整个响应完成并校验为准，取消其余任务。慢响应模拟服务端停顿，实验没有模拟大文件流式传输、真实账号或 iOS 后台调度。所有候选的地址名、客户端尝试和实际到达服务端的请求分开记录。

## 场景

| 参数 | 故障与操作 |
|---|---|
| `normal`、`home`、`fanout` | 冷连接，分别发送 1、3、4 个同域请求 |
| `rtt500/1000/1500` | 每个方向各增加半个指定 RTT 的延迟，单位 ms，替换默认延迟 |
| `loss1/3/5/10` | 每个收发报文按对应百分比随机丢弃 |
| `burst1000/3000/5000` | 从首包起同时阻断两个节点指定毫秒数；3 秒组追加 `after` |
| `down`、`both-down` | A 或双节点在握手前丢弃所有 UDP 报文 |
| `stall`、`both-stall` | A 或双节点收到 HTTP 请求后持续挂起响应 |
| `slow-origin` | 两个节点均延迟 2.6 秒响应 |
| `stale` | `warm` 预热，150 ms 后丢弃原客户端 UDP 地址的流量；客户端预热完成后等 250 ms，依次发 `q0`、`after`；新连接仍可用 |
| `partial` | 预热后并发 4 个请求，A 挂起 `q0`、`q2`，其余流正常 |
| `flip` | 预热后，A 挂起 `q0`，B 挂起下一请求 `after`，模拟可用节点反转 |
| `typing` | 预热后每 250 ms 取消前一请求并发起新请求，共 4 个，服务端延迟 700 ms |
| `cancel` | 预热后并发 4 个挂起请求，250 ms 后全部取消，再发 `after` |
| `idle` | 预热后空闲 32 秒再请求 |
| `deadline` | 两端挂起，设置 500 ms 总时限，验证后台定时器取消和超时返回 |
| `early-503`、`late-503` | A 立即或延迟 1.2 秒返回 503，分别检查顺序重试与已经发出的 B 请求 |
| `cross-normal`、`cross-drop` | 两个域名指向相同目标端口，`q1` 比 `q0` 晚 40 ms 启动；后者场景丢弃 A 的首个客户端端口的所有报文 |

## 策略

| 参数 | 实验变量 |
|---|---|
| `current` | 工作区的普通 GET 策略；归档的 `results.csv`、`followup.csv` 和 `budget.csv` 记录修改前的基线 |
| `interactive` | 使用实际联想接口路径，把允许的 API 主机映射到测试域名；检查两地址预算、主备切换和 503 恢复 |
| `range/post/no-retry` | 对联想请求分别设置 Range、POST 或零次外层重试，验证慢响应时没有竞争请求 |
| `single` | 限定一个地址，`stale` 中检查新连接和下一次请求的连接复用 |
| `short:2000/3000/5000` | 调整每轮共享响应头时限，原有连接超时和进度回调检查频率保持原样 |
| `budget:2000/3000/5000` | [独立计时实验](budget.csv)：进入每个候选时重新分配响应头时间，受总时限约束，每地址最多一次，外层重试次数为 0 |
| `hedge:500/1000/1500/2000` | A 先发，指定毫秒后 B 竞争，各一路，外层重试次数为 0 |
| `adaptive` | 竞争延迟为当前进程既有成功耗时排序后中间偏高值的 3 倍，限制在 500–2000 ms，无历史时 1050 ms |
| `reuse/fresh/switch/both` | 每轮限定一个候选；重试依次为原地址允许复用、原地址强制新建、换址允许复用、换址强制新建 |
| `distinct` | 保留原有时限和首轮排序，外层重试优先选择该逻辑请求未尝试过的地址 |
| `leader` | 1 秒竞争，优先上一次成功的节点 |
| `split/limit-one/no-pipewait` | 第二域名使用独立 multi、单主机连接上限改为 1、关闭 PIPEWAIT；三个独立对照 |

例如 3% 丢包的参数是 `loss3`，3 秒时限是 `short:3000`。`--help` 列出全部选项。

## 数据字典

`requests` 每项形如 `q0:B:1287:AB`，代表逻辑请求 q0 经 A、B 两次尝试，在 1287 ms 收到 B 的有效响应。`timedOut` 为应用时限，`curlTimeout` 为 libcurl 操作超时，`cancelled` 为主动取消。`received` 中 `q0:A1` 表示 A 的第 1 条服务端 QUIC 连接收到了请求头；记录按节点汇集，跨节点顺序以客户端尝试为准。

`connections` 是服务端创建的 QUIC 连接数，`udp_bytes` 和 `packets` 统计双向报文，含注入丢弃的部分，`dropped` 是丢弃数。`cpu_ms` 是 Swift 客户端实验阶段的进程 CPU 时间。进程退出时仍在模拟延迟队列里的报文会释放。

报表中的 `n` 排除预热和主动取消；`within_*` 是该时限内成功的请求数，分母为 `n`。`end_ms` 统计所有完成或失败的等待中位数，`ok_ms`、P95、P99 统计成功耗时，分位点取最近秩。`attempts` 和 `server_requests` 分别统计客户端尝试和服务端实际收到的 HTTP 请求。按 `--request` 筛选时连接、字节和 CPU 仍是完整实验的中位数。每组 3 轮的高分位数通常就是最大值，长期尾延迟研究应增加轮数。
