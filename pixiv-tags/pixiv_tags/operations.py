"""Async operations backing the pixiv-tags web workbench."""

from __future__ import annotations

import asyncio
import json
import os
import re
from collections import deque
from heapq import nlargest
from datetime import UTC, datetime, timedelta
from typing import Any
from urllib.parse import urlsplit

import httpx

from .pixiv_client import PixivAPIError, PixivClient

_PIXIV_HOST = "app-api.pixiv.net"
_PIXIV_SEARCH_PATH = "/v1/search/illust"
_MAX_RESULT_ENTRIES = 100
_MAX_RECENT_TRANSLATIONS = 100
_TAG_SKIP_RE = re.compile(r"[0-9]+users入り$")


class Operations:
    """Dispatch crawl/search/watch/lookup/translate jobs."""

    def __init__(self, storage):
        self.storage = storage
        self.pixiv_configured = bool(os.getenv("REFRESH_TOKEN"))
        self.llm_configured = bool(os.getenv("OPENAI_API_KEY"))
        self._pixiv: PixivClient | None = None

    @property
    def pixiv(self) -> PixivClient:
        if not self.pixiv_configured:
            raise RuntimeError("Pixiv 未配置：请设置 REFRESH_TOKEN")
        if self._pixiv is None:
            self._pixiv = PixivClient()
        return self._pixiv

    async def close(self) -> None:
        if self._pixiv is not None:
            await self._pixiv.close()
            self._pixiv = None

    async def run(self, kind: str, params: dict, ctx):
        params = params if isinstance(params, dict) else {}
        dispatch = {
            "crawl": self._crawl,
            "search": self._search,
            "watch": self._watch,
            "lookup": self._lookup,
            "translate": self._translate,
        }
        operation = dispatch.get(kind)
        if operation is None:
            raise ValueError(f"Unknown operation: {kind}")
        return await operation(params, ctx)

    @staticmethod
    def _checkpoint(ctx) -> None:
        ctx.checkpoint()

    @staticmethod
    def _update(
        ctx,
        *,
        progress: dict[str, Any] | None = None,
        result: list[dict] | None = None,
        message: str | None = None,
        data_changed: bool = False,
    ) -> None:
        ctx.update(progress=progress, result=result, message=message, data_changed=data_changed)

    async def _storage(self, method: str, *args):
        return await asyncio.to_thread(getattr(self.storage, method), *args)

    @staticmethod
    def _int_param(params: dict, name: str, *, minimum: int, default: int | None = None) -> int:
        value = params.get(name, default)
        try:
            value = int(value)
        except (TypeError, ValueError) as exc:
            raise ValueError(f"{name} must be an integer") from exc
        if value < minimum:
            raise ValueError(f"{name} must be at least {minimum}")
        return value

    @staticmethod
    def _optional_int_param(params: dict, name: str, *, minimum: int, default: int | None = None) -> int | None:
        value = params.get(name, default)
        if value is None:
            return None
        try:
            value = int(value)
        except (TypeError, ValueError) as exc:
            raise ValueError(f"{name} must be an integer or null") from exc
        if value < minimum:
            raise ValueError(f"{name} must be at least {minimum}")
        return value

    @staticmethod
    def _tag_name(tag: dict) -> str | None:
        name = tag.get("name") or tag.get("tag")
        if not isinstance(name, str) or not name.strip():
            return None
        if _TAG_SKIP_RE.search(name):
            return None
        return name

    @staticmethod
    def _illust_time(illust: dict) -> str | None:
        for key in ("create_date", "created_at", "date"):
            value = illust.get(key)
            if value:
                return str(value)
        return None

    @staticmethod
    def _time_key(value: str | None) -> tuple[int, str]:
        if not value:
            return (0, "")
        try:
            normalized = value.replace("Z", "+00:00")
            return (int(datetime.fromisoformat(normalized).timestamp()), value)
        except (TypeError, ValueError, OverflowError):
            return (0, value)

    @staticmethod
    def _utc_now() -> str:
        return datetime.now(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")

    def _observe_illusts(
        self,
        raw_illusts: list[dict],
        aggregate: dict[str, dict],
        seen_ids: set[str],
    ) -> tuple[int, int]:
        unique_works = 0
        duplicate_works = 0
        for illust in raw_illusts:
            if not isinstance(illust, dict):
                continue
            raw_id = illust.get("id")
            if raw_id is None:
                continue
            illust_id = str(raw_id)
            if illust_id in seen_ids:
                duplicate_works += 1
                continue
            seen_ids.add(illust_id)
            unique_works += 1
            last_seen = self._illust_time(illust)
            for tag in illust.get("tags", []) or []:
                if not isinstance(tag, dict):
                    continue
                name = self._tag_name(tag)
                if name is None:
                    continue
                item = aggregate.get(name)
                if item is None:
                    item = aggregate[name] = {
                        "name": name,
                        "official_translation": tag.get("translated_name"),
                        "last_seen_at": last_seen,
                        "count": 0,
                    }
                item["count"] += 1
                official = tag.get("translated_name")
                if official and not item.get("official_translation"):
                    item["official_translation"] = official
                if self._time_key(last_seen) > self._time_key(item.get("last_seen_at")):
                    item["last_seen_at"] = last_seen
        return unique_works, duplicate_works

    @staticmethod
    def _result(aggregate: dict[str, dict]) -> list[dict]:
        results = nlargest(_MAX_RESULT_ENTRIES, aggregate.values(), key=lambda item: (
            Operations._time_key(item["last_seen_at"]), item["count"], item["name"],
        ))
        return [item.copy() for item in results]

    @staticmethod
    def _validate_next_url(next_url: Any) -> str | None:
        if not next_url:
            return None
        if not isinstance(next_url, str):
            raise PixivAPIError("Pixiv 返回了无效的分页地址")
        parts = urlsplit(next_url)
        if (
            parts.scheme != "https"
            or parts.hostname != _PIXIV_HOST
            or parts.port is not None
            or parts.path != _PIXIV_SEARCH_PATH
        ):
            raise PixivAPIError("Pixiv 返回了不安全的分页地址")
        return next_url

    @staticmethod
    def _count_request(times: deque[float]) -> int:
        now = asyncio.get_running_loop().time()
        times.append(now)
        while now - times[0] >= 60:
            times.popleft()
        return len(times)

    @staticmethod
    def _cooldown_callback(ctx, progress: dict[str, Any]):
        async def on_cooldown(seconds: float):
            try:
                seconds = max(0.0, float(seconds))
            except (TypeError, ValueError):
                seconds = 0.0
            progress["phase"] = "rate_limit"
            progress["wait_until"] = (
                datetime.now(UTC) + timedelta(seconds=seconds)
            ).isoformat(timespec="seconds").replace("+00:00", "Z")
            Operations._update(ctx, progress=dict(progress))

        return on_cooldown

    @staticmethod
    def _clear_cooldown(progress: dict[str, Any], phase: str = "search") -> None:
        progress["phase"] = phase
        progress["wait_until"] = None

    async def _pixiv_get(self, endpoint: str, ctx, progress: dict[str, Any], *, params=None):
        try:
            return await self.pixiv.get(
                endpoint, params=params, waiter=ctx.wait, on_cooldown=self._cooldown_callback(ctx, progress),
            )
        finally:
            if progress["wait_until"] is not None:
                self._clear_cooldown(progress)
                ctx.update(progress=progress)

    async def _search_pages(
        self,
        query: str,
        pages: int | None,
        exact: bool,
        ctx,
        *,
        aggregate: dict[str, dict],
        seen_ids: set[str],
        progress: dict[str, Any],
    ) -> dict[str, set[str] | str]:
        target = "exact_match_for_tags" if exact else "partial_match_for_tags"
        next_url: str | None = None
        seen_urls: set[str] = set()
        catalog_new_names: set[str] = set()
        sample_names: set[str] = set()
        sample_ids: set[str] = set()
        stop_reason = "游标耗尽"
        page_index = 0
        request_times: deque[float] = deque()
        while pages is None or page_index < pages:
            self._checkpoint(ctx)
            if page_index:
                await ctx.wait(1)
            progress["phase"] = "search"
            progress["current_tag"] = query
            if next_url is None:
                endpoint = _PIXIV_SEARCH_PATH
                params = {
                    "filter": "for_ios",
                    "merge_plain_keyword_results": "true",
                    "word": query,
                    "sort": "date_desc",
                    "search_target": target,
                    "offset": "0",
                }
                current_url = endpoint + "?" + "&".join(f"{key}={value}" for key, value in sorted(params.items()))
            else:
                endpoint = next_url
                params = None
                current_url = next_url
            if current_url in seen_urls:
                raise PixivAPIError("检测到 Pixiv 分页循环")
            seen_urls.add(current_url)
            response = await self._pixiv_get(endpoint, ctx, progress, params=params)
            illusts = response.get("illusts", [])
            if not isinstance(illusts, list):
                raise PixivAPIError("Pixiv 返回了无效的作品列表")
            record = await asyncio.to_thread(self.storage.record_illusts, illusts)
            observations = record.observations
            catalog_new_names.update(record.new_names)
            _, duplicate_works = self._observe_illusts(illusts, aggregate, seen_ids)
            for illust in illusts:
                if not isinstance(illust, dict) or illust.get("id") is None:
                    continue
                sample_ids.add(str(illust["id"]))
                for tag in illust.get("tags", []) or []:
                    if isinstance(tag, dict):
                        name = self._tag_name(tag)
                        if name:
                            sample_names.add(name)
            page_index += 1
            progress["pages"] = int(progress.get("pages") or 0) + 1
            progress["requests_per_minute"] = self._count_request(request_times)
            progress["works"] = len(seen_ids)
            progress["duplicate_works"] = int(progress.get("duplicate_works") or 0) + duplicate_works
            progress["tags"] = len(aggregate)
            progress["catalog_new_tags"] = len(catalog_new_names)
            if "cycle" not in progress:
                progress["new_tags"] = len(catalog_new_names)
            progress["existing_tags"] = len(aggregate.keys() - catalog_new_names)
            progress["observations"] = int(progress.get("observations") or 0) + observations
            progress["processed"] = progress["works"]
            dates = [self._illust_time(item) for item in illusts if isinstance(item, dict)]
            dates = [item for item in dates if item]
            if dates:
                oldest = min(dates, key=self._time_key)
                newest = max(dates, key=self._time_key)
                if not progress.get("oldest_at") or self._time_key(oldest) < self._time_key(progress["oldest_at"]):
                    progress["oldest_at"] = oldest
                if not progress.get("newest_at") or self._time_key(newest) > self._time_key(progress["newest_at"]):
                    progress["newest_at"] = newest
            next_url = self._validate_next_url(response.get("next_url"))
            if next_url is None:
                stop_reason = "游标耗尽"
            elif pages is not None and page_index >= pages:
                stop_reason = "达到页数上限"
            self._update(ctx, progress=dict(progress), result=self._result(aggregate), data_changed=bool(observations))
            if next_url is None or (pages is not None and page_index >= pages):
                break
        return {
            "ids": sample_ids,
            "tags": sample_names,
            "catalog_new_tags": catalog_new_names,
            "stop_reason": stop_reason,
        }

    async def _search_once(self, params: dict, ctx) -> list[dict]:
        query = params.get("query")
        if not isinstance(query, str) or not query.strip():
            raise ValueError("query must be a non-empty string")
        pages = self._optional_int_param(params, "pages", minimum=1, default=1)
        if pages is not None and pages > 100:
            raise ValueError("pages must be at most 100")
        exact = bool(params.get("exact", False))
        aggregate: dict[str, dict] = {}
        progress: dict[str, Any] = {
            "phase": "search", "current_tag": query.strip(), "depth": None,
            "max_depth_reached": None, "searched": 0, "pending": 0,
            "pages": 0, "works": 0, "duplicate_works": 0, "tags": 0,
            "new_tags": 0, "existing_tags": 0, "observations": 0,
            "requests_per_minute": None, "wait_until": None,
            "oldest_at": None, "newest_at": None,
            "stop_reason": None, "processed": 0, "total": pages,
        }
        seen_ids: set[str] = set()
        details = await self._search_pages(
            query.strip(), pages, exact, ctx,
            aggregate=aggregate, seen_ids=seen_ids, progress=progress,
        )
        progress["tags"] = len(aggregate)
        progress["phase"] = "finished"
        progress["current_tag"] = None
        progress["stop_reason"] = details["stop_reason"]
        self._update(ctx, progress=progress, result=self._result(aggregate), message="搜索完成")
        return self._result(aggregate)

    async def _search(self, params: dict, ctx) -> list[dict]:
        if not self.pixiv_configured:
            raise RuntimeError("Pixiv 未配置：请设置 REFRESH_TOKEN")
        return await self._search_once(params, ctx)

    async def _watch(self, params: dict, ctx) -> list[dict]:
        if not self.pixiv_configured:
            raise RuntimeError("Pixiv 未配置：请设置 REFRESH_TOKEN")
        interval = self._int_param(params, "interval", minimum=0, default=60)
        pages = self._optional_int_param(params, "pages", minimum=1, default=1)
        if pages is None:
            raise ValueError("watch pages must be a bounded integer")
        if pages > 100:
            raise ValueError("pages must be at most 100")
        query = params.get("query")
        if not isinstance(query, str) or not query.strip():
            raise ValueError("query must be a non-empty string")
        previous_ids: set[str] | None = None
        previous_tags: set[str] | None = None
        cycle = 1
        latest: list[dict] = []
        while True:
            self._checkpoint(ctx)
            aggregate: dict[str, dict] = {}
            seen_ids: set[str] = set()
            progress: dict[str, Any] = {
                "phase": "search", "current_tag": query.strip(), "pages": 0,
                "works": 0, "duplicate_works": 0, "tags": 0, "new_tags": 0,
                "existing_tags": 0, "observations": 0, "processed": 0,
                "total": pages, "cycle": cycle, "cycles_completed": cycle - 1,
                "last_run_at": None, "next_run_at": None,
                "new_works": 0, "catalog_new_tags": 0, "wait_until": None,
            }
            details = await self._search_pages(
                query.strip(), pages, bool(params.get("exact", False)), ctx,
                aggregate=aggregate, seen_ids=seen_ids, progress=progress,
            )
            latest = self._result(aggregate)
            current_ids = details["ids"]
            current_tags = details["tags"]
            progress["new_works"] = 0 if previous_ids is None else len(current_ids - previous_ids)
            progress["new_tags"] = 0 if previous_tags is None else len(current_tags - previous_tags)
            progress["catalog_new_tags"] = len(details["catalog_new_tags"])
            progress["cycles_completed"] = cycle
            progress["last_run_at"] = self._utc_now()
            next_run = datetime.now(UTC) + timedelta(seconds=interval)
            progress["next_run_at"] = next_run.isoformat(timespec="seconds").replace("+00:00", "Z")
            progress["phase"] = "waiting"
            progress["stop_reason"] = details["stop_reason"]
            self._update(ctx, progress=progress, result=latest, message="监视周期完成")
            previous_ids = set(current_ids)
            previous_tags = set(current_tags)
            cycle += 1
            self._checkpoint(ctx)
            await ctx.wait(interval)

    async def _lookup(self, params: dict, ctx) -> list[dict]:
        if not self.pixiv_configured:
            raise RuntimeError("Pixiv 未配置：请设置 REFRESH_TOKEN")
        query = params.get("query")
        if not isinstance(query, str) or not query.strip():
            raise ValueError("query must be a non-empty string")
        progress: dict[str, Any] = {"phase": "search", "hits": 0, "translated": 0, "wait_until": None}
        self._checkpoint(ctx)
        response = await self._pixiv_get(
            "/v2/search/autocomplete", ctx, progress,
            params={"merge_plain_keyword_results": "true", "word": query.strip()},
        )
        raw_tags = response.get("tags", [])
        if not isinstance(raw_tags, list):
            raise PixivAPIError("Pixiv 返回了无效的自动补全列表")
        result: list[dict] = []
        seen: set[str] = set()
        for tag in raw_tags:
            if not isinstance(tag, dict):
                continue
            name = self._tag_name(tag)
            if name is None or name in seen:
                continue
            seen.add(name)
            official = tag.get("translated_name")
            result.append({"name": name, "official_translation": official, "last_seen_at": None, "count": 0})
            if official:
                progress["translated"] = int(progress["translated"]) + 1
            if len(result) >= _MAX_RESULT_ENTRIES:
                break
        progress.update(phase="finished", hits=len(result), translated=int(progress["translated"]))
        self._update(ctx, progress=progress, result=result, message="查找完成")
        return result

    async def _crawl(self, params: dict, ctx) -> list[dict]:
        if not self.pixiv_configured:
            raise RuntimeError("Pixiv 未配置：请设置 REFRESH_TOKEN")
        max_depth = self._int_param(params, "depth", minimum=0, default=3)
        max_requests = self._optional_int_param(params, "max_requests", minimum=1, default=None)
        aggregate: dict[str, dict] = {}
        seen_ids: set[str] = set()
        catalog_new_names: set[str] = set()
        progress: dict[str, Any] = {
            "phase": "recommendation", "current_tag": None, "depth": 0,
            "max_depth_reached": 0, "searched": 0, "pending": 0,
            "pages": 0, "works": 0, "duplicate_works": 0, "tags": 0,
            "new_tags": 0, "existing_tags": 0, "observations": 0,
            "requests_per_minute": None, "wait_until": None,
            "stop_reason": None, "processed": 0, "total": max_requests,
        }
        self._checkpoint(ctx)
        seed = await self._pixiv_get(
            "/v1/illust/recommended", ctx, progress,
            params={"filter": "for_ios", "include_ranking_label": "true", "offset": "0", "limit": "30"},
        )
        seed_illusts = seed.get("illusts", [])
        if not isinstance(seed_illusts, list):
            raise PixivAPIError("Pixiv 返回了无效的推荐作品列表")
        record = await asyncio.to_thread(self.storage.record_illusts, seed_illusts)
        observations = record.observations
        stack = [(name, 0) for name in record.new_names]
        catalog_new_names.update(record.new_names)
        request_times: deque[float] = deque()
        _, duplicate_works = self._observe_illusts(seed_illusts, aggregate, seen_ids)
        progress.update(
            pages=1, works=len(seen_ids), duplicate_works=duplicate_works,
            tags=len(aggregate), new_tags=len(catalog_new_names),
            existing_tags=len(set(aggregate) - catalog_new_names), observations=observations,
            processed=len(seen_ids), phase="search", pending=len(stack),
            requests_per_minute=self._count_request(request_times),
        )
        self._update(ctx, progress=dict(progress), result=self._result(aggregate), data_changed=bool(observations))

        stop_reason: str
        if not seed_illusts:
            stop_reason = "推荐结果为空"
        elif not stack:
            stop_reason = "没有新的种子标签"
        else:
            stop_reason = "队列已耗尽"
        while stack:
            if max_requests is not None and int(progress["pages"]) >= max_requests:
                stop_reason = "达到请求上限"
                break
            self._checkpoint(ctx)
            tag_name, tag_depth = stack.pop()
            progress["current_tag"] = tag_name
            progress["depth"] = tag_depth
            progress["max_depth_reached"] = max(int(progress.get("max_depth_reached") or 0), tag_depth)
            progress.update(phase="search", pending=len(stack))
            ctx.update(progress=progress)
            await ctx.wait(1)
            response = await self._pixiv_get(
                _PIXIV_SEARCH_PATH, ctx, progress,
                params={
                    "filter": "for_ios", "merge_plain_keyword_results": "true",
                    "word": tag_name, "sort": "date_desc",
                    "search_target": "partial_match_for_tags", "offset": "0",
                },
            )
            illusts = response.get("illusts", [])
            if not isinstance(illusts, list):
                raise PixivAPIError("Pixiv 返回了无效的作品列表")
            record = await asyncio.to_thread(self.storage.record_illusts, illusts)
            observations = record.observations
            catalog_new_names.update(record.new_names)
            progress["requests_per_minute"] = self._count_request(request_times)
            _, duplicates = self._observe_illusts(illusts, aggregate, seen_ids)
            progress["pages"] = int(progress["pages"]) + 1
            progress["searched"] = int(progress["searched"]) + 1
            progress["works"] = len(seen_ids)
            progress["duplicate_works"] = int(progress["duplicate_works"]) + duplicates
            progress["tags"] = len(aggregate)
            progress["new_tags"] = len(catalog_new_names)
            progress["existing_tags"] = len(set(aggregate) - catalog_new_names)
            progress["observations"] = int(progress["observations"]) + observations
            progress["processed"] = len(seen_ids)
            if tag_depth < max_depth:
                stack.extend((name, tag_depth + 1) for name in record.new_names)
            progress["pending"] = len(stack)
            self._update(ctx, progress=dict(progress), result=self._result(aggregate), data_changed=bool(observations))
        progress.update(
            phase="finished", current_tag=None, pending=len(stack), tags=len(aggregate),
            new_tags=len(catalog_new_names), existing_tags=len(set(aggregate) - catalog_new_names),
            stop_reason=stop_reason, wait_until=None,
        )
        result = self._result(aggregate)
        self._update(ctx, progress=progress, result=result, message="抓取完成")
        return result

    @staticmethod
    def _llm_content(payload: dict) -> str:
        try:
            content = payload["choices"][0]["message"]["content"]
        except (KeyError, IndexError, TypeError) as exc:
            raise PixivAPIError("翻译服务返回了无效响应") from exc
        if isinstance(content, list):
            content = "".join(str(part.get("text", "")) for part in content if isinstance(part, dict))
        if not isinstance(content, str) or not content.strip():
            raise PixivAPIError("翻译服务返回了空响应")
        return content.strip()

    @staticmethod
    def _parse_translations(content: str) -> list[dict]:
        text = content.strip()
        if text.startswith("```"):
            text = re.sub(r"^```(?:json)?\s*|\s*```$", "", text, flags=re.IGNORECASE | re.DOTALL).strip()
        try:
            payload = json.loads(text)
        except json.JSONDecodeError as exc:
            raise PixivAPIError("翻译服务返回了无效 JSON") from exc
        if isinstance(payload, dict):
            payload = payload.get("translations", payload.get("results", []))
        if not isinstance(payload, list):
            raise PixivAPIError("翻译服务返回了无效 JSON")
        return [item for item in payload if isinstance(item, dict)]

    async def _llm_translate_batch(self, language_name: str, prompt_items: list[dict]) -> list[dict]:
        prompt = (
            f"Translate each Pixiv tag into {language_name}. Return ONLY a JSON array of objects "
            f"with exactly name and translation. Give a plain, natural translation, no explanations, "
            f"transliteration, alternatives, or markdown. Translate exactly these {len(prompt_items)} tags:\n"
            + json.dumps(prompt_items, ensure_ascii=False)
        )
        base_url = (os.getenv("OPENAI_BASE_URL") or "https://api.openai.com/v1").rstrip("/")
        timeout = float(os.getenv("OPENAI_TIMEOUT", "60"))
        api_key = os.getenv("OPENAI_API_KEY")
        if not api_key:
            raise RuntimeError("LLM 未配置：请设置 OPENAI_API_KEY")
        headers = {"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"}
        payload = {
            "model": os.getenv("OPENAI_MODEL_NAME") or "gpt-4o-mini",
            "messages": [
                {"role": "system", "content": "You translate tags accurately and output only the requested JSON."},
                {"role": "user", "content": prompt},
            ],
            "temperature": 0,
        }
        try:
            async with httpx.AsyncClient(timeout=timeout, headers=headers) as client:
                response = await client.post(f"{base_url}/chat/completions", json=payload)
                response.raise_for_status()
                body = response.json()
        except httpx.HTTPStatusError as exc:
            status = exc.response.status_code
            error = PixivAPIError(f"翻译服务请求失败（HTTP {status}）")
            setattr(error, "fatal", status in {400, 401, 403, 404, 422})
            raise error from exc
        except (httpx.HTTPError, ValueError) as exc:
            raise PixivAPIError("翻译服务请求失败") from exc
        return self._parse_translations(self._llm_content(body))

    @staticmethod
    def _translation_entry(name: str, official: Any, translation: Any, status: str) -> dict:
        return {
            "name": name,
            "official_translation": official,
            "translation": translation,
            "status": status,
        }

    async def _translate(self, params: dict, ctx) -> list[dict]:
        if not self.llm_configured:
            raise RuntimeError("LLM 未配置：请设置 OPENAI_API_KEY")
        language = params.get("language")
        if language not in {"zh", "en"}:
            raise ValueError("language must be 'zh' or 'en'")
        limit = self._optional_int_param(params, "limit", minimum=1, default=None)
        candidates = await self._storage("translation_candidates", language, limit)
        if not isinstance(candidates, list):
            raise RuntimeError("Storage 返回了无效的翻译候选")
        if limit is not None:
            candidates = candidates[:limit]
        batch_size = max(1, min(len(candidates) or 1, int(os.getenv("OPENAI_BATCH_SIZE", "40"))))
        batches = (len(candidates) + batch_size - 1) // batch_size
        progress: dict[str, Any] = {
            "phase": "translate", "total": len(candidates), "processed": 0,
            "batch": 0, "batches": batches, "saved": 0, "failed": 0,
            "skipped": 0, "current_tag": None,
        }
        recent: list[dict] = []
        truncated = False

        def add_recent(entry: dict) -> None:
            nonlocal truncated
            recent.append(entry)
            if len(recent) > _MAX_RECENT_TRANSLATIONS:
                del recent[:-_MAX_RECENT_TRANSLATIONS]
                truncated = True

        self._update(ctx, progress=dict(progress), result=[], message="正在准备翻译")
        if not candidates:
            progress["phase"] = "finished"
            self._update(ctx, progress=progress, result=[], message="没有待翻译的标签")
            return []
        language_name = "简体中文" if language == "zh" else "plain English"
        for batch_start in range(0, len(candidates), batch_size):
            self._checkpoint(ctx)
            batch = candidates[batch_start : batch_start + batch_size]
            progress["batch"] = batch_start // batch_size + 1
            prompt_items = [
                {"name": item.get("name"), "official": item.get("official") or item.get("official_translation") or ""}
                for item in batch
            ]
            try:
                translations = await self._llm_translate_batch(language_name, prompt_items)
            except PixivAPIError as exc:
                if getattr(exc, "fatal", False):
                    self._update(ctx, progress=dict(progress), result=list(recent), message=str(exc))
                    raise
                for candidate in batch:
                    name = str(candidate.get("name") or "")
                    if name:
                        add_recent(self._translation_entry(name, candidate.get("official_translation"), None, "failed"))
                progress["failed"] += len(batch)
                progress["processed"] += len(batch)
                progress["current_tag"] = None
                self._update(ctx, progress=dict(progress), result=list(recent), message="本批翻译请求失败")
                continue
            by_name = {str(item.get("name")): item for item in translations if item.get("name")}
            for candidate in batch:
                self._checkpoint(ctx)
                name = str(candidate.get("name") or "")
                progress["current_tag"] = name or None
                item = by_name.get(name)
                translation = item.get("translation") if item else None
                official = candidate.get("official_translation")
                if not isinstance(translation, str) or not translation.strip() or not name:
                    progress["failed"] += 1
                    add_recent(self._translation_entry(name, official, None, "failed"))
                    progress["processed"] += 1
                    self._update(ctx, progress=dict(progress), result=list(recent), message="翻译进行中")
                    continue
                translation = translation.strip()
                revision = candidate.get("revision")
                if revision is None:
                    revision = candidate.get("zh_revision" if language == "zh" else "en_revision")
                if revision is None:
                    raise RuntimeError(f"Storage candidate 缺少 {language} revision")
                written = await self._storage("save_suggestion", name, language, translation, revision)
                status = "saved" if written else "skipped"
                if written:
                    progress["saved"] += 1
                else:
                    progress["skipped"] += 1
                add_recent(self._translation_entry(name, official, translation, status))
                progress["processed"] += 1
                self._update(ctx, progress=dict(progress), result=list(recent), message="翻译进行中", data_changed=bool(written))
        progress["current_tag"] = None
        progress["phase"] = "finished"
        message = "翻译完成" + ("（结果仅显示最近 100 条）" if truncated else "")
        self._update(ctx, progress=progress, result=list(recent), message=message)
        return recent
