import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx

from pixiv_tags.jobs import Job, JobCancelled, JobContext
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

    async def test_pixiv_429_uses_fixed_local_wait_and_exact_retry_limit(self):
        requests = []
        waits = []

        def handler(request):
            path = request.url.path
            if path == "/auth/token":
                return httpx.Response(200, json={"access_token": "fixture-access-token"})
            requests.append(path)
            if path == "/v2/search/autocomplete":
                return httpx.Response(200, json={"tags": []})
            return httpx.Response(429, headers={"Retry-After": "30"})

        with patch.dict(os.environ, {"PIXIV_429_MAX_RETRIES": "2", "PIXIV_429_WAIT_TIME": "11"}):
            client = PixivClient(transport=httpx.MockTransport(handler))
        self.addAsyncCleanup(client.close)
        observer = AsyncMock()

        async def wait(seconds):
            waits.append(seconds)
            if len(waits) == 1:
                self.assertEqual(await client.get("/v2/search/autocomplete", waiter=AsyncMock()), {"tags": []})

        with self.assertRaises(PixivAPIError):
            await asyncio.wait_for(client.get("/v1/search/illust", waiter=wait, on_cooldown=observer), 1)
        self.assertEqual(waits, [11, 11])
        self.assertEqual([args.args for args in observer.await_args_list], [(11,), (11,)])
        self.assertEqual(requests.count("/v1/search/illust"), 3)
        no_wait = AsyncMock()
        await client.get("/v2/search/autocomplete", waiter=no_wait)
        no_wait.assert_not_awaited()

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
        self.assertEqual(requests[1].url.params["word"], "dog")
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

    async def test_watch_reports_changes_between_completed_samples(self):
        samples = iter([
            [artwork(1, "2026-01-03T00:00:00Z", "cat")],
            [artwork(2, "2026-01-04T00:00:00Z", "cat", "kitten")],
        ])
        self.pixiv(lambda _: {"illusts": next(samples)})
        ctx = self.context("watch")

        async def wait(seconds):
            self.assertEqual(seconds, 30)
            if ctx.job.progress["cycles_completed"] == 2:
                raise JobCancelled

        with patch.object(ctx, "wait", side_effect=wait), self.assertRaises(JobCancelled):
            await self.ops.run("watch", {"query": "cat", "pages": 1, "interval": 30}, ctx)
        progress = ctx.job.progress
        self.assertEqual((progress["new_works"], progress["new_tags"], progress["catalog_new_tags"]), (1, 1, 1))
        self.assertGreater(progress["next_run_at"], progress["last_run_at"])

    async def test_watch_is_cancellable_during_the_interval(self):
        requests = self.pixiv(lambda _: {"illusts": [artwork(1, "2026-01-03T00:00:00Z", "cat")]})
        reached = asyncio.Event()
        job = Job("test", "watch", {})

        def publish(_):
            if job.result:
                reached.set()

        ctx = JobContext(job, publish)
        task = asyncio.create_task(self.ops.run("watch", {"query": "cat", "pages": 1, "exact": True, "interval": 30}, ctx))
        await asyncio.wait_for(reached.wait(), 1)
        ctx.stop.set()
        with self.assertRaises(JobCancelled):
            await asyncio.wait_for(task, 1)
        self.assertEqual(len(requests), 1)
        self.assertEqual(job.result[0]["name"], "cat")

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
