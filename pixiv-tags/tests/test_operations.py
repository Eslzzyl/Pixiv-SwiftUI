import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx

from pixiv_tags.jobs import Job, JobContext
from pixiv_tags.operations import Operations
from pixiv_tags.pixiv_client import PixivAPIError, PixivClient
from pixiv_tags.storage import Storage


CURSOR = "https://app-api.pixiv.net/v1/search/illust?offset=30&word=cat"


def artwork(art_id, date, *tags):
    return {"id": art_id, "create_date": date,
            "tags": [{"name": name, "translated_name": name.upper()} for name in tags]}


class OperationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.storage = Storage(Path(temporary.name) / "tags.db")
        self.storage.init()
        configured = patch.dict(os.environ, {"REFRESH_TOKEN": "test-token",
                                             "OPENAI_API_KEY": "test-key", "OPENAI_MODEL_NAME": "fixture-model",
                                             "OPENAI_BASE_URL": "https://translation.example/v1"})
        configured.start()
        self.addCleanup(configured.stop)
        self.ops = Operations(self.storage)
        self.addAsyncCleanup(self.ops.close)

    def pixiv(self, handler):
        requests = []

        def respond(request):
            if request.url.path == "/auth/token":
                self.assertEqual(request.headers["Content-Type"], "application/x-www-form-urlencoded")
                return httpx.Response(200, json={"access_token": "fixture-access-token"})
            requests.append(request)
            return httpx.Response(200, json=handler(request))

        self.ops._pixiv = PixivClient(transport=httpx.MockTransport(respond))
        return requests

    def context(self, kind):
        return JobContext(Job("test", kind, {}), lambda _: None)

    async def test_search_follows_upstream_cursor_and_collects_newest_sample(self):
        older = artwork(19, "2026-02-03T08:00:00+09:00", "cat", "older")
        newer = artwork(20, "2026-02-04T08:00:00+09:00", "cat", "recent")

        def handler(request):
            if request.url.params["offset"] == "30":
                return {"illusts": [older, newer]}
            return {"illusts": [newer], "next_url": CURSOR}

        requests = self.pixiv(handler)
        ctx = self.context("search")
        with patch.object(ctx, "wait", new_callable=AsyncMock) as wait:
            await self.ops.run("search", {"query": "cat", "exact": True, "pages": None}, ctx)
        wait.assert_awaited_once_with(1)
        self.assertEqual(len(requests), 2)
        self.assertEqual(requests[0].url.params["search_target"], "exact_match_for_tags")
        self.assertEqual(str(requests[1].url), CURSOR)
        self.assertEqual(ctx.job.progress["works"], 2)
        self.assertEqual(ctx.job.progress["duplicate_works"], 1)
        self.assertEqual(ctx.job.progress["oldest_at"], older["create_date"])
        self.assertEqual(ctx.job.progress["newest_at"], newer["create_date"])
        self.assertEqual(ctx.job.progress["observations"], 4)
        result = {row["name"]: row for row in ctx.job.result}
        self.assertEqual(result["cat"]["count"], 2)
        self.assertGreater(result["recent"]["last_seen_at"], result["older"]["last_seen_at"])
        tag = self.storage.find("cat")
        assert tag is not None
        self.assertEqual(tag["frequency"], 2)

    async def test_search_and_crawl_publish_truncated_results_and_full_pages(self):
        names = [f"tag-{index:03}" for index in range(105)]
        self.pixiv(lambda _: {"illusts": [artwork(1, "2026-01-01T00:00:00Z", *names)]})
        for kind, params in (("search", {"query": "tag", "pages": 101}),
                             ("crawl", {"depth": 0, "max_requests": 1})):
            ctx = self.context(kind)
            snapshots = []
            ctx.publish = lambda _: snapshots.append((ctx.job.progress.copy(), len(ctx.job.result)))
            await self.ops.run(kind, params, ctx)
            self.assertTrue(any(p.get("result_total") == 105 and p.get("result_truncated") and size == 100
                                for p, size in snapshots))
            self.assertEqual(ctx.job.progress["result_total"], 105)
            self.assertTrue(ctx.job.progress["result_truncated"])
            first, total = ctx.job.result_page(0, 100)
            last, _ = ctx.job.result_page(100, 100)
            self.assertEqual(total, 105)
            self.assertEqual(first, ctx.job.result)
            self.assertEqual(len(last), 5)
            self.assertEqual({row["name"] for row in first + last}, set(names))

    async def test_translation_reports_processed_total_and_full_results(self):
        names = [f"tag-{index:03}" for index in range(105)]
        self.storage.record_illusts([artwork(1, "2026-01-01T00:00:00Z", *names)])
        ctx = self.context("translate")
        snapshots = []
        ctx.publish = lambda _: snapshots.append((ctx.job.progress.copy(), len(ctx.job.result)))
        async def translate(_language, items):
            return [{"name": item["name"], "translation": "translated"} for item in items]
        with patch.object(self.ops, "_llm_translate_batch", side_effect=translate):
            await self.ops.run("translate", {"language": "en", "limit": 105}, ctx)
        self.assertTrue(any(p.get("result_total") == 100 and not p.get("result_truncated") and size == 100
                            for p, size in snapshots))
        self.assertTrue(any(p.get("result_total") == 101 and p.get("result_truncated") and size == 100
                            for p, size in snapshots))
        self.assertEqual(ctx.job.progress["result_total"], 105)
        rows, total = ctx.job.result_page(0, 200)
        self.assertEqual(total, 105)
        self.assertEqual(rows[-100:], ctx.job.result)
        self.assertEqual({row["name"] for row in rows}, set(names))

    async def test_pixiv_429_cooldown_is_shared_and_retry_limit_is_exact(self):
        requests = []
        waiting = asyncio.Event()
        other_waiting = asyncio.Event()

        def handler(request):
            path = request.url.path
            if path == "/auth/token":
                return httpx.Response(200, json={"access_token": "fixture-access-token"})
            requests.append(path)
            if path == "/v2/search/autocomplete":
                return httpx.Response(200, json={"tags": []})
            return httpx.Response(429)

        with patch.dict(os.environ, {"PIXIV_429_MAX_RETRIES": "2", "PIXIV_429_WAIT_TIME": "0.03"}):
            client = PixivClient(transport=httpx.MockTransport(handler))
        self.addAsyncCleanup(client.close)

        async def first_cooldown(_):
            waiting.set()

        async def other_cooldown(_):
            other_waiting.set()

        first = asyncio.create_task(client.get("/v1/search/illust", on_cooldown=first_cooldown))
        await asyncio.wait_for(waiting.wait(), 1)
        other = asyncio.create_task(client.get("/v2/search/autocomplete", on_cooldown=other_cooldown))
        await asyncio.wait_for(other_waiting.wait(), 1)
        self.assertNotIn("/v2/search/autocomplete", requests)
        self.assertEqual(await asyncio.wait_for(other, 1), {"tags": []})
        with self.assertRaises(PixivAPIError):
            await asyncio.wait_for(first, 1)
        self.assertEqual(requests.count("/v1/search/illust"), 3)

    async def test_pagination_never_sends_auth_to_foreign_host(self):
        requests = self.pixiv(lambda _: {"illusts": [], "next_url": "https://app-api.pixiv.net.example/v1/search/illust"})
        with self.assertRaises(PixivAPIError):
            await self.ops.run("search", {"query": "cat", "exact": False, "pages": 3}, self.context("search"))
        self.assertEqual([request.url.host for request in requests], ["app-api.pixiv.net"])

    async def test_crawl_budget_and_lookup_do_not_mix_catalog_observations(self):
        seed = artwork(1, "2026-01-03T00:00:00Z", "cat", "dog")
        expanded = artwork(2, "2026-01-04T00:00:00Z", "cat", "owl")

        def handler(request):
            if request.url.path.endswith("/recommended"):
                return {"illusts": [seed]}
            if request.url.path.endswith("/autocomplete"):
                return {"tags": [{"name": "hare", "translated_name": "Hare"}]}
            return {"illusts": [seed, expanded], "next_url": CURSOR}

        requests = self.pixiv(handler)
        self.storage.create("cat", "en", "Cat")
        crawl = self.context("crawl")
        with patch.object(crawl, "wait", new_callable=AsyncMock) as wait:
            await self.ops.run("crawl", {"depth": 3, "max_requests": 2}, crawl)
        wait.assert_awaited_once_with(1)
        self.assertEqual(len(requests), 2)
        self.assertEqual(dict(requests[1].url.params), {
            "word": "dog", "sort": "date_desc", "search_target": "partial_match_for_tags", "offset": "0",
        })
        self.assertEqual(crawl.job.progress["stop_reason"], "达到请求上限")
        self.assertEqual(crawl.job.progress["duplicate_works"], 1)
        self.assertEqual(crawl.job.progress["new_tags"], 2)
        self.assertEqual(crawl.job.progress["existing_tags"], 1)
        self.assertTrue(requests[0].url.path.endswith("/recommended"))
        self.assertIsNotNone(self.storage.find("owl"))
        lookup = self.context("lookup")
        await self.ops.run("lookup", {"query": "hare"}, lookup)
        self.assertEqual(lookup.job.result[0]["official_translation"], "Hare")
        self.assertIsNone(self.storage.find("hare"))

    async def test_depth_zero_searches_every_new_seed_without_default_request_cap(self):
        names = [f"seed-{index}" for index in range(31)]
        seed = artwork(1, "2026-01-03T00:00:00Z", *names)
        child = artwork(2, "2026-01-03T00:00:00Z", "child")
        requests = self.pixiv(lambda request: {"illusts": [seed] if request.url.path.endswith("/recommended") else [child]})
        ctx = self.context("crawl")
        with patch.object(ctx, "wait", new_callable=AsyncMock) as wait:
            await self.ops.run("crawl", {"depth": 0, "max_requests": None}, ctx)
        self.assertEqual([request.url.params["word"] for request in requests[1:]], names[::-1])
        self.assertEqual([args.args for args in wait.await_args_list], [(1,)] * 31)
        self.assertEqual(ctx.job.progress["max_depth_reached"], 0)
        self.assertEqual(ctx.job.progress["stop_reason"], "队列已耗尽")
        self.assertIsNotNone(self.storage.find("child"))

    async def test_manual_edit_wins_while_model_reply_is_in_flight(self):
        self.storage.record_illusts([artwork(1, "2026-01-03T00:00:00Z", "犬", "猫")])

        async def respond(request):
            self.assertEqual(json.loads(request.content)["model"], "fixture-model")
            tag = await asyncio.to_thread(self.storage.find, "猫")
            assert tag is not None
            await asyncio.to_thread(self.storage.save_review, "猫", "en", "My cat", True, tag["en_revision"])
            answer = json.dumps([{"name": "犬", "translation": "Dog"}, {"name": "猫", "translation": "Cat"}])
            return httpx.Response(200, json={"choices": [{"message": {"content": answer}}]})

        client = httpx.AsyncClient
        ctx = self.context("translate")
        with patch("pixiv_tags.operations.httpx.AsyncClient", side_effect=lambda **opts: client(
            **opts, transport=httpx.MockTransport(respond),
        )):
            await self.ops.run("translate", {"language": "en", "limit": 2}, ctx)
        dog = self.storage.find("犬")
        assert dog is not None
        self.assertEqual(dog["english_translation"], "Dog")
        self.assertFalse(dog["english_reviewed"])
        self.assertEqual(self.storage.export_reviewed(), {"猫": {"en": "My cat"}})
        self.assertEqual((ctx.job.progress["saved"], ctx.job.progress["skipped"], ctx.job.progress["failed"]), (1, 1, 0))
