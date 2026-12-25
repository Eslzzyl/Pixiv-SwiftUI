import asyncio
import logging
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Literal
from uuid import uuid4

logger = logging.getLogger(__name__)
Operation = Literal["crawl", "search", "lookup", "translate", "import"]


def timestamp() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


class JobConflict(ValueError):
    pass


class JobCancelled(Exception):
    pass


@dataclass
class Job:
    id: str
    kind: Operation
    params: dict
    status: str = "queued"
    progress: dict = field(default_factory=dict)
    result: list[dict] = field(default_factory=list)
    message: str | None = None
    created_at: str = field(default_factory=timestamp)
    finished_at: str | None = None
    result_page: Callable[[int, int], tuple[list[dict], int]] | None = field(default=None, repr=False)

    def payload(self) -> dict:
        return {key: value for key, value in vars(self).items() if key != "result_page"}


class JobContext:
    def __init__(self, job: Job, publish: Callable[[bool], None]):
        self.job = job
        self.publish = publish
        self.stop = asyncio.Event()

    def checkpoint(self) -> None:
        if self.stop.is_set():
            raise JobCancelled

    async def wait(self, seconds: float) -> None:
        self.checkpoint()
        try:
            await asyncio.wait_for(self.stop.wait(), seconds)
        except TimeoutError:
            return
        raise JobCancelled

    def update(
        self,
        *,
        progress: dict | None = None,
        result: list[dict] | None = None,
        message: str | None = None,
        data_changed: bool = False,
    ) -> None:
        if progress is not None:
            self.job.progress = self.job.progress | progress
        if result is not None:
            self.job.result = result
        if message is not None:
            self.job.message = message
        self.publish(data_changed)


Runner = Callable[[JobContext], Awaitable[None]]


class Runs:
    def __init__(self):
        self.catalog_version = 0
        self.changed = asyncio.Event()
        self._latest: dict[Operation, Job] = {}
        self._active: dict[Operation, tuple[JobContext, asyncio.Task]] = {}

    def publish(self, data_changed: bool = False) -> None:
        if data_changed:
            self.catalog_version += 1
        event, self.changed = self.changed, asyncio.Event()
        event.set()

    def start(self, kind: Operation, params: dict, runner: Runner) -> Job:
        if kind in self._active:
            raise JobConflict("这项操作正在运行，请先停止或等待结束。")
        job = Job(id=uuid4().hex, kind=kind, params=params)
        self._latest[kind] = job
        ctx = JobContext(job, self.publish)
        self._active[kind] = ctx, asyncio.create_task(self._run(ctx, runner))
        self.publish()
        return job

    async def _run(self, ctx: JobContext, runner: Runner) -> None:
        job = ctx.job
        try:
            ctx.checkpoint()
            job.status = "running"
            self.publish()
            await runner(ctx)
            ctx.checkpoint()
            job.status = "done"
        except (JobCancelled, asyncio.CancelledError):
            job.status = "cancelled"
            ctx.update(progress={"stop_reason": "已停止", "wait_until": None}, message="已停止，已写入的数据会保留。")
        except Exception as exc:
            logger.exception("Job %s (%s) failed", job.id, job.kind)
            job.status = "failed"
            job.message = str(exc) if isinstance(exc, (ValueError, RuntimeError)) else "任务执行失败，请查看服务日志。"
        finally:
            job.finished_at = timestamp()
            self._active.pop(job.kind, None)
            self.publish()

    def latest(self, kind: Operation) -> Job | None:
        return self._latest.get(kind)

    def cancel(self, kind: Operation) -> Job | None:
        job = self._latest.get(kind)
        if job and job.status in {"queued", "running"}:
            job.status = "stopping"
            self._active[kind][0].stop.set()
            self.publish()
        return job

    def payload(self) -> dict[Operation, dict]:
        return {kind: run.payload() for kind, run in self._latest.items()}

    async def close(self) -> None:
        if not self._active:
            return
        tasks = []
        for kind, (_, task) in self._active.items():
            self.cancel(kind)
            tasks.append(task)
        _, pending = await asyncio.wait(tasks, timeout=3)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
