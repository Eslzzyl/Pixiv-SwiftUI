import asyncio
import json
import logging
import os
import sqlite3
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Annotated, Literal

from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, ValidationError
from starlette.concurrency import run_in_threadpool
from starlette.middleware.trustedhost import TrustedHostMiddleware

from .files import database_path, export_document
from .jobs import JobConflict, JobContext, Operation, Runs
from .operations import Operations
from .storage import ConflictError, Storage

logger = logging.getLogger(__name__)
Language = Literal["zh", "en"]
Text = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=500)]
Translation = Annotated[str, StringConstraints(max_length=2000)]
IMPORT_MAX_BYTES = 32 * 1024 * 1024
IMPORT_BATCH = 250


class Input(BaseModel):
    model_config = ConfigDict(extra="forbid")


class CrawlParams(Input):
    depth: int | None = Field(default=None, ge=0)
    max_requests: int | None = Field(default=None, ge=1)


class SearchParams(Input):
    query: Text
    pages: int | None = Field(default=None, ge=1)
    exact: bool = False


class LookupParams(Input):
    query: Text


class TranslateParams(Input):
    language: Language = "zh"
    limit: int | None = Field(default=None, ge=1)


class CreateTag(Input):
    name: Text
    language: Language
    translation: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=2000)]


class ReviewTag(Input):
    name: Text
    language: Language
    translation: Translation
    reviewed: bool
    revision: int = Field(ge=0)


class ImportDocument(BaseModel):
    tags: dict[Text, dict[Language, Translation]]


def import_entries(raw: bytearray) -> list[tuple[str, Language, str]]:
    try:
        document = ImportDocument.model_validate_json(raw)
    except ValidationError as exc:
        raise HTTPException(422, "JSON 格式有误。请上传包含 tags 对象的文件，语言键使用 zh 或 en。") from exc
    return [
        (name, language, translation.strip())
        for name, languages in document.tags.items()
        for language, translation in languages.items()
    ]


def create_app(db_path: Path | str | None = None) -> FastAPI:
    storage = Storage(db_path if db_path is not None else database_path())
    runs = Runs()
    crawl_depth = int(os.getenv("MAX_DEPTH") or "3")
    if crawl_depth < 0:
        raise ValueError("MAX_DEPTH 必须为非负整数。")

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        await run_in_threadpool(storage.init)
        app.state.operations = Operations(storage)
        try:
            yield
        finally:
            await runs.close()
            await app.state.operations.close()

    app = FastAPI(title="Pixiv Tags", lifespan=lifespan)
    app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "localhost"])

    @app.middleware("http")
    async def local_origin(request: Request, call_next):
        origin = request.headers.get("origin")
        if request.method in {"POST", "PUT"} and origin and origin != f"{request.url.scheme}://{request.headers.get('host')}":
            return JSONResponse(status_code=403, content={"detail": "请从本服务页面提交请求。"})
        return await call_next(request)

    @app.exception_handler(JobConflict)
    @app.exception_handler(ConflictError)
    async def conflict(_: Request, exc: Exception):
        return JSONResponse(status_code=409, content={"detail": str(exc)})

    @app.exception_handler(sqlite3.OperationalError)
    async def sqlite_error(_: Request, exc: sqlite3.OperationalError):
        if (getattr(exc, "sqlite_errorcode", 0) & 0xFF) in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED):
            return JSONResponse(status_code=503, content={"detail": "数据库正在处理其他写入，请重试。"})
        logger.error("SQLite operation failed", exc_info=exc)
        return JSONResponse(status_code=500, content={"detail": "数据库操作失败，请查看服务日志。"})

    async def state():
        operations: Operations = app.state.operations
        version = runs.catalog_version
        current_runs = runs.payload()
        summary = await run_in_threadpool(storage.summary)
        return {
            "summary": summary,
            "capabilities": {"pixiv": operations.pixiv_configured, "llm": operations.llm_configured},
            "defaults": {"crawl_depth": crawl_depth},
            "operations": current_runs,
            "catalog_version": version,
        }

    @app.get("/api/state")
    async def get_state():
        return await state()

    @app.get("/api/events")
    async def events():
        async def stream():
            while True:
                changed = runs.changed
                yield f"data: {json.dumps(await state(), ensure_ascii=False, separators=(',', ':'))}\n\n"
                while not changed.is_set():
                    try:
                        await asyncio.wait_for(changed.wait(), timeout=12)
                    except TimeoutError:
                        yield ": heartbeat\n\n"

        return StreamingResponse(stream(), media_type="text/event-stream", headers={
            "Cache-Control": "no-cache", "X-Accel-Buffering": "no",
        })

    def start_operation(kind: Operation, params: dict):
        operations: Operations = app.state.operations
        if kind == "translate" and not operations.llm_configured:
            raise HTTPException(400, "请在 .env 中配置 LLM API 后重启服务。")
        if kind != "translate" and not operations.pixiv_configured:
            raise HTTPException(400, "请在 .env 中配置 REFRESH_TOKEN 后重启服务。")

        async def run(ctx: JobContext):
            await operations.run(kind, params, ctx)

        return runs.start(kind, params, run).payload()

    @app.post("/api/crawl/start", status_code=202)
    async def start_crawl(body: CrawlParams):
        params = body.model_dump()
        if body.depth is None:
            params["depth"] = crawl_depth
        return start_operation("crawl", params)

    @app.post("/api/search/start", status_code=202)
    async def start_search(body: SearchParams):
        return start_operation("search", body.model_dump())

    @app.post("/api/lookup/start", status_code=202)
    async def start_lookup(body: LookupParams):
        return start_operation("lookup", body.model_dump())

    @app.post("/api/translate/start", status_code=202)
    async def start_translate(body: TranslateParams):
        return start_operation("translate", body.model_dump())

    @app.post("/api/{kind}/stop")
    async def stop_operation(kind: Operation):
        run = runs.cancel(kind)
        if run is None:
            raise HTTPException(404, "这项操作还没有运行记录。")
        return run.payload()

    @app.get("/api/{kind}/results")
    async def operation_results(
        kind: Literal["crawl", "search", "translate"],
        job_id: str,
        offset: Annotated[int, Query(ge=0)] = 0,
        limit: Annotated[int, Query(ge=1, le=1000)] = 100,
    ):
        job = runs.latest(kind)
        if job is None or job.id != job_id:
            raise HTTPException(404, "任务不存在或已被新的任务替换。")
        items, total = job.result_page(offset, limit) if job.result_page else ([], 0)
        return {"items": items, "total": total, "has_more": offset + len(items) < total}

    @app.get("/api/tags")
    def search_tags(q: Annotated[str, Query(max_length=500)] = "", limit: Annotated[int, Query(ge=1, le=100)] = 30,
                    offset: Annotated[int, Query(ge=0, le=2**63 - 1)] = 0):
        rows = storage.search(q.strip(), limit + 1, offset)
        return {"items": rows[:limit], "has_more": len(rows) > limit}

    def review_payload(tag: dict | None, language: Language) -> dict | None:
        if tag is None:
            return None
        summary = storage.summary()
        reviewed = summary["zh_reviewed"] if language == "zh" else summary["en_reviewed"]
        total = summary["total"]
        return tag | {
            "position": storage.position(tag["name"]),
            "total": total,
            "reviewed": reviewed,
            "pending": max(0, total - reviewed),
            "pending_count": max(0, total - reviewed),
            "percent": round(reviewed * 100 / total, 1) if total else 0.0,
        }

    @app.get("/api/tag")
    def find_tag(name: Text, language: Language = "zh"):
        tag = storage.find(name)
        if tag is None:
            raise HTTPException(404, "未找到该标签。")
        return review_payload(tag, language)

    @app.get("/api/review")
    def review(language: Language = "zh", current: Annotated[str, Query(max_length=500)] = "",
               direction: Literal["prev", "next"] = "next", pending: bool = True, skip_western: bool = False):
        return review_payload(storage.review(language, current or None, direction, pending, skip_western), language)

    @app.put("/api/review")
    async def save_review(body: ReviewTag):
        tag = await run_in_threadpool(
            storage.save_review, body.name, body.language, body.translation.strip(), body.reviewed, body.revision,
        )
        if tag is None:
            raise HTTPException(404, "未找到该标签。")
        runs.publish(True)
        return review_payload(tag, body.language)

    @app.post("/api/tags", status_code=201)
    async def create_tag(body: CreateTag):
        try:
            tag = await run_in_threadpool(storage.create, body.name, body.language, body.translation)
        except ConflictError:
            raise
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        runs.publish(True)
        return tag

    @app.post("/api/import", status_code=202)
    async def import_tags(request: Request):
        if request.headers.get("content-type", "").partition(";")[0].strip().lower() != "application/json":
            raise HTTPException(415, "请选择 JSON 文件。")
        raw = bytearray()
        async for chunk in request.stream():
            if len(raw) + len(chunk) > IMPORT_MAX_BYTES:
                raise HTTPException(413, "文件大小上限为 32 MiB。")
            raw.extend(chunk)
        entries = await run_in_threadpool(import_entries, raw)
        if not entries:
            raise HTTPException(422, "文件中没有可导入的译文。")

        async def run(ctx: JobContext):
            progress = {"processed": 0, "total": len(entries), "imported": 0, "preserved": 0, "skipped": 0}
            ctx.update(progress=progress)
            for start in range(0, len(entries), IMPORT_BATCH):
                ctx.checkpoint()
                batch = entries[start:start + IMPORT_BATCH]
                counts = await run_in_threadpool(storage.import_reviewed, batch)
                progress["processed"] += len(batch)
                progress["imported"] += counts.imported
                progress["preserved"] += counts.preserved
                progress["skipped"] += counts.skipped
                ctx.update(progress=progress, data_changed=bool(counts.imported))
            ctx.update(message="导入完成。")

        return runs.start("import", {"entries": len(entries)}, run).payload()

    @app.get("/api/export")
    def export_tags():
        return JSONResponse(export_document(storage), headers={"Content-Disposition": 'attachment; filename="tags.json"'})

    return app
