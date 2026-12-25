import asyncio
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from pixiv_tags.app import create_app
from pixiv_tags.jobs import JobConflict, Runs


class ApiTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        env = patch.dict(os.environ, {"REFRESH_TOKEN": "", "OPENAI_API_KEY": "", "OPENAI_MODEL_NAME": "", "MAX_DEPTH": ""})
        env.start()
        self.addCleanup(env.stop)
        self.path = Path(temporary.name) / "tags.db"
        self.app = create_app(self.path)
        self.client = TestClient(self.app, base_url="http://localhost")
        self.client.__enter__()
        self.addCleanup(self.client.__exit__, None, None, None)

    def test_review_changes_are_visible_and_stale_form_leaves_the_edit_intact(self):
        created = self.client.post("/api/tags", json={"name": "赤い猫", "language": "zh", "translation": "红猫"})
        self.assertEqual(created.status_code, 201)
        original = created.json()
        self.assertEqual(self.client.get("/api/tags", params={"q": "红猫"}).json()["items"][0]["name"], "赤い猫")
        data = {"name": "赤い猫", "language": "zh", "translation": "红色的猫", "reviewed": True,
                "revision": original["zh_revision"]}
        saved = self.client.put("/api/review", json=data)
        self.assertEqual(saved.status_code, 200)
        stale = self.client.put("/api/review", json=data | {"translation": "旧页内容"})
        self.assertEqual(stale.status_code, 409)
        self.assertEqual(self.client.get("/api/export").json()["tags"], {"赤い猫": {"zh": "红色的猫"}})
        state = self.client.get("/api/state").json()
        self.assertEqual(state["summary"], {"total": 1, "zh_reviewed": 1, "en_reviewed": 0})
        self.assertEqual(state["catalog_version"], 2)

    def test_review_payload_reports_language_progress_and_position(self):
        self.client.post("/api/tags", json={"name": "猫", "language": "zh", "translation": "猫"}).raise_for_status()
        self.client.post("/api/tags", json={"name": "犬", "language": "en", "translation": "Dog"}).raise_for_status()
        response = self.client.get("/api/review", params={"language": "zh", "pending": "true"})
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["total"], 2)
        self.assertEqual(payload["reviewed"], 1)
        self.assertEqual(payload["pending_count"], 1)
        self.assertEqual(payload["percent"], 50.0)
        self.assertEqual(payload["position"], 1)
        self.assertEqual(self.client.get("/api/tag", params={"name": "猫", "language": "en"}).json()["position"], 2)

    def test_import_adds_language_and_preserves_existing_reviewed_value(self):
        self.client.post("/api/tags", json={"name": "夜空", "language": "zh", "translation": "夜空"}).raise_for_status()
        response = self.client.post("/api/import", json={"tags": {
            "夜空": {"zh": "旧值", "en": "Night sky"}, "收藏": {"zh": " "},
        }})
        self.assertEqual(response.status_code, 202)
        deadline = time.monotonic() + 2
        job = self.client.get("/api/state").json()["operations"]["import"]
        while job["status"] in {"queued", "running"} and time.monotonic() < deadline:
            time.sleep(0.01)
            job = self.client.get("/api/state").json()["operations"]["import"]
        self.assertEqual(job["status"], "done")
        self.assertEqual(job["progress"], {"total": 3, "processed": 3, "imported": 1, "preserved": 1, "skipped": 1})
        self.assertEqual(self.client.get("/api/export").json()["tags"], {"夜空": {"zh": "夜空", "en": "Night sky"}})

    def test_result_pages_are_scoped_to_current_job(self):
        async def run(_operations, kind, _params, ctx):
            rows = [{"name": str(index)} for index in range(3)]
            ctx.job.result_page = lambda offset, limit: (rows[offset:offset + limit], len(rows))
            ctx.update(progress={"result_total": 3, "result_truncated": False}, result=rows)

        with patch.dict(os.environ, {"REFRESH_TOKEN": "fixture"}):
            app = create_app(self.path)
            with (patch("pixiv_tags.operations.Operations.run", new=run),
                  TestClient(app, base_url="http://localhost") as client):
                job = client.post("/api/search/start", json={"query": "cat", "pages": 101}).json()
                response = client.get("/api/search/results", params={"job_id": job["id"], "offset": 1, "limit": 1})
                self.assertEqual(response.json(), {"items": [{"name": "1"}], "total": 3, "has_more": True})
                self.assertEqual(client.get("/api/search/results", params={"job_id": "old"}).status_code, 404)
                self.assertNotIn("result_page", client.get("/api/state").json()["operations"]["search"])

    def test_routes_reject_invalid_parameters_and_cross_site_writes(self):
        invalid = self.client.post("/api/search/start", json={"query": ""})
        self.assertEqual(invalid.status_code, 422)
        unconfigured = self.client.post("/api/search/start", json={"query": "猫"})
        self.assertEqual(unconfigured.status_code, 400)
        cross_site = self.client.post("/api/search/stop", headers={"Origin": "https://elsewhere.example"})
        self.assertEqual(cross_site.status_code, 403)
        self.assertEqual(self.client.post("/api/import", json={"tags": []}).status_code, 422)


    def test_feature_routes_keep_legacy_defaults_and_accept_explicit_depth(self):
        self.assertEqual(self.client.get("/api/state").json()["defaults"], {"crawl_depth": 3})
        with patch.dict(os.environ, {"MAX_DEPTH": "5", "REFRESH_TOKEN": "fixture", "OPENAI_API_KEY": "fixture"}):
            app = create_app(self.path)
            with (patch("pixiv_tags.operations.Operations.run", new_callable=AsyncMock),
                  TestClient(app, base_url="http://localhost") as client):
                self.assertEqual(client.get("/api/state").json()["defaults"], {"crawl_depth": 5})
                crawl = client.post("/api/crawl/start", json={"depth": 0})
                search = client.post("/api/search/start", json={"query": "猫"})
                translate = client.post("/api/translate/start", json={})
                self.assertEqual(crawl.status_code, 202)
                self.assertEqual(crawl.json()["params"], {"depth": 0, "max_requests": None})
                self.assertEqual(search.status_code, 202)
                self.assertEqual(search.json()["params"], {"query": "猫", "pages": None, "exact": False})
                self.assertEqual(translate.status_code, 202)
                self.assertEqual(translate.json()["params"], {"language": "zh", "limit": None})


class JobTests(unittest.IsolatedAsyncioTestCase):
    async def test_duplicate_crawl_and_cancellation_preserve_parallel_search(self):
        jobs = Runs()
        self.addAsyncCleanup(jobs.close)
        ready = asyncio.Event()
        stop = asyncio.Event()

        async def crawl(ctx):
            ctx.update(progress={"cycle": 1}, result=[{"name": "猫"}], data_changed=True)
            ready.set()
            await ctx.wait(60)

        async def search(ctx):
            await stop.wait()
            ctx.update(progress={"pages": 1})

        params = {"query": "猫", "exact": True}
        crawler = jobs.start("crawl", params, crawl)
        await asyncio.wait_for(ready.wait(), 1)
        with self.assertRaises(JobConflict):
            jobs.start("crawl", params | {"query": "犬"}, crawl)
        search_job = jobs.start("search", params, search)
        changed = jobs.changed
        self.assertEqual(set(jobs.payload()), {"crawl", "search"})
        jobs.cancel("crawl")
        self.assertEqual(crawler.status, "stopping")
        self.assertTrue(changed.is_set())
        async with asyncio.timeout(1):
            while crawler.status == "stopping":
                await jobs.changed.wait()
        self.assertEqual(crawler.status, "cancelled")
        self.assertEqual(crawler.result, [{"name": "猫"}])
        self.assertEqual(jobs.catalog_version, 1)
        self.assertEqual(search_job.status, "running")
        stop.set()
        async with asyncio.timeout(1):
            while search_job.status == "running":
                await jobs.changed.wait()
        self.assertEqual(search_job.status, "done")
