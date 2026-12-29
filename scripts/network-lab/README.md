# Pixiv 网络实验工具

[结论与决策依据](../../docs/performance/network-lab.md) · [本地弱网](weak/README.md) · [官方图床](images/README.md) · [五个候选地址](edges/README.md) · [ECH 与 TCP](ech/README.md)

所有命令从仓库根目录执行。工具独立于应用构建目标，临时编译 C、Swift 或 Go 程序，使用公开请求或本地服务。公网实验会访问对应站点，保留证书链和主机名校验，无需登录。运行时请使用新的输出文件名，保留各轮结果和时间。原始样本随各工具保存。

## 环境

实测环境为 Apple Silicon Mac、Xcode 命令行工具、Swift 6、项目 NativeCurlCore（curl 8.24.0、OpenSSL 4.1.1）。本地弱网使用 `uv` 管理 Python 3.12 及 `aioquic==1.2.0`；读取 CSV 和探测候选地址可用 Python 3.9+。ECH 另需 Go 1.24+、CMake、Ninja、Perl、make。

默认路径为 `NativeCurl/Artifacts/NativeCurlCore.xcframework`。已有 SwiftPM 下载产物时，设置 `NATIVE_CURL_XCFRAMEWORK` 指向 `.xcframework` 目录。干净工作区可按 [NativeCurl 包定义](../../NativeCurl/Package.swift) 下载本次使用的版本，校验成功后解压到临时目录：

```sh
work=$(mktemp -d -t pixiv-network)
archive="$work/NativeCurlCore.xcframework.zip"
curl -fL https://github.com/Eslzzyl/Pixiv-SwiftUI/releases/download/native-0.1.3/NativeCurlCore.xcframework.zip -o "$archive" &&
  printf '%s  %s\n' d3f9624765ce34d7ffa8748bfd38dc297b07a823e6b4197c79f4f003b38ad580 "$archive" | shasum -a 256 -c - &&
  unzip -q "$archive" -d "$work" &&
  export NATIVE_CURL_XCFRAMEWORK="$work/NativeCurlCore.xcframework"
```

## 使用

```sh
lab=scripts/network-lab
out=$(mktemp -d -t pixiv-results)

# 离线查看现有数据
python3 "$lab/weak/report.py" "$lab/weak/results.csv" --cases normal stall slow-origin
python3 "$lab/weak/report.py" "$lab/weak/followup.csv" --request after
go run "$lab/ech/main.go" -mode offline

# 本地两节点，首次执行需要获取 Python 依赖
uv run --python 3.12 "$lab/weak/run.py" --cases normal stall partial --policies current hedge:1000 --output "$out/local.csv"
python3 "$lab/weak/report.py" "$out/local.csv"

# 公网实验，各项可单独执行
"$lab/edges/probe.py" --rounds 3 --seed 2026 --output "$out/edges.jsonl"
"$lab/images/run.sh" > "$out/images.txt"
"$lab/ech/validation/run.sh"
ECH_REUSE=1 "$lab/ech/build-and-run.sh" --artifact > "$out/ech.json"
```

## 复测时如何判断

- 升级 NativeCurl：保留旧产物，分别指定新旧框架路径，运行相同矩阵，比较各阶段的成功率、等待时间、实际到达服务端的请求数和连接数。
- 现场卡顿：在同一网络的正常和异常时段分别跑地址对照，保留 UTC 时间；将握手、发送、响应头、HTTP 状态分别对齐。出现共同失败时，再看额外地址是否成功。估计故障相关性需要包含失败的配对样本。
- 图床：核对完整文件 SHA-256、尺寸、Range、取消后其余请求及实际 HTTP 协议。`first_image` 计到收完首张有效图片，屏幕渲染需由真机测量。
- ECH：同时检查 `ech_status_succeeded`、`transfer_and_verify_ok`、`http_status` 和错误配置对照。传输成功与 API 业务成功分开统计。
