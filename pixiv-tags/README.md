# Pixiv 标签工作台

从侧栏进入采集、搜索、追踪、翻译或审核。各项操作在自己的页面显示进度和结果，侧栏会标明正在运行的功能。

## 启动

需要 [just](https://github.com/casey/just)、[uv](https://docs.astral.sh/uv/)、Node.js 22.12+ 和 [pnpm](https://pnpm.io/)。

```sh
cd pixiv-tags
cp -n .env.example .env
just start
```

打开 <http://127.0.0.1:26202>。`just start` 安装锁定的依赖，同时启动页面与 API；`Ctrl+C` 停止两者。默认 API 端口为 `26203`，可用 `PIXIV_TAGS_WEB_PORT`、`PIXIV_TAGS_API_PORT` 环境变量修改。服务监听本机回环地址。

在 `.env` 配置 `REFRESH_TOKEN` 后即可使用 Pixiv 采集、主题搜索和补全。批量翻译需要 `OPENAI_API_KEY`，可用 `OPENAI_MODEL_NAME` 指定模型，缺省为 `gpt-4o-mini`。兼容服务可填写 `OPENAI_BASE_URL`。配置修改后重启服务。本地词库、审核和数据交换支持离线使用。

## 页面操作

| 操作 | 行为 |
| --- | --- |
| 推荐流抓取 | 从推荐作品取得第 0 层标签，沿本次新增标签按深度优先顺序搜索。深度取 `MAX_DEPTH`，缺省为 3；请求上限可留空。页面区分新增标签、已有标签和重复作品。 |
| 主题搜索 | 按作品发布时间从近到远搜索，默认部分匹配，可切换精确匹配。页数留空会跟随 Pixiv 游标直至结束。结果按标签列出最近出现时间和样本作品数。 |
| 定时追踪 | 按指定间隔抓取主题的最近几页，显示本轮与上轮的差异和下次查询时间。 |
| Pixiv 标签联想 | 通过 Pixiv 自动补全查看标签与官方译名。 |
| 批量翻译 | 默认处理全部缺少中文译文且待审核的标签。可切换英文或设定数量，译文生成期间的人工修改会保留。 |
| 标签库 | 搜索原文和译文并查看标签详情。 |
| 人工审核 | 按语言审核，可按 `Ctrl/Cmd+Enter` 保存并继续。 |
| 导入与导出 | 使用 `{"timestamp":"…","tags":{"标签":{"zh":"译文","en":"Translation"}}}` 格式。导入补充当前语言的已审核译文并保留已有审核结果；导出包含已审核的非空译文。 |

推荐流每次搜索标签前等待 1 秒；主题搜索及追踪在翻页前等待 1 秒。收到 Pixiv 429 后使用 `PIXIV_429_WAIT_TIME`（默认 300 秒）和 `PIXIV_429_MAX_RETRIES`（默认 3 次）等待和重试。达到重试上限的请求会立即报错。

各功能的进度和最近一次结果随服务进程保存。服务重启后需手动启动定时追踪；已经写入 SQLite 的词库数据会保留。

## 数据与开发

- `pixiv_tags/`：FastAPI、后台任务、SQLite 与外部 API。
- `frontend/`：pnpm 管理的网页项目。
- `data/pixiv_tags.db`：既有 SQLite 文件，首次启动时原地升级。也可通过 `.env` 的 `SQLITE_DB_PATH` 选用本机上的其他路径。
- SQLite 使用 WAL 与短写入事务。同一作品里的同一标签在各个任务间累计一次；历史频次保留，作品级去重从升级后开始记录。最近出现时间来自作品发布时间，缺少日期时显示空值。同一标签的中英文各有独立版本，过期编辑会提示重新读取。
- `just export` 将已审核译文导出到上层 Swift 项目的 `Resources/tags.json`；自定义路径可用 `uv run python -m pixiv_tags export --output PATH`。
- `just check` 运行后端测试和前端构建。
