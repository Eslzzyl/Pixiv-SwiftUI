import argparse
import asyncio
import logging
import os
import signal
import sys
from pathlib import Path

import uvicorn

from .files import ROOT, database_path, export_file


async def stop_children(children: list[asyncio.subprocess.Process]) -> None:
    for child in children:
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            continue
    try:
        await asyncio.wait_for(asyncio.gather(*(child.wait() for child in children)), 8)
    except TimeoutError:
        for child in children:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                continue
        await asyncio.gather(*(child.wait() for child in children))


async def start(frontend_port: int, api_port: int) -> int:
    if frontend_port == api_port:
        raise ValueError("前端与 API 需要使用不同的端口。")
    loop = asyncio.get_running_loop()
    stopped = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stopped.set)
    children = []
    watchers = []
    try:
        children.append(await asyncio.create_subprocess_exec(
            sys.executable, "-m", "pixiv_tags", "serve", "--port", str(api_port),
            cwd=ROOT, start_new_session=True,
        ))
        children.append(await asyncio.create_subprocess_exec(
            "pnpm", "exec", "vite", "--host", "127.0.0.1", "--port", str(frontend_port), "--strictPort",
            cwd=ROOT / "frontend", env={**os.environ, "PIXIV_TAGS_API_PORT": str(api_port)},
            start_new_session=True,
        ))
        watchers = [asyncio.create_task(child.wait()) for child in children]
        stop_signal = asyncio.create_task(stopped.wait())
        watchers.append(stop_signal)
        done, _ = await asyncio.wait(watchers, return_when=asyncio.FIRST_COMPLETED)
        return 0 if stop_signal in done else next(iter(done)).result() or 1
    finally:
        for watcher in watchers:
            watcher.cancel()
        await asyncio.gather(*watchers, return_exceptions=True)
        await stop_children(children)
        for sig in (signal.SIGINT, signal.SIGTERM):
            loop.remove_signal_handler(sig)


def port(value: str) -> int:
    number = int(value)
    if not 1 <= number <= 65535:
        raise argparse.ArgumentTypeError("port must be between 1 and 65535")
    return number


def main() -> int:
    parser = argparse.ArgumentParser(prog="pixiv-tags")
    commands = parser.add_subparsers(dest="command", required=True)
    launch = commands.add_parser("start", help="run the web app and API")
    launch.add_argument("--port", type=port, default=os.getenv("PIXIV_TAGS_WEB_PORT", "26202"))
    launch.add_argument("--api-port", type=port, default=os.getenv("PIXIV_TAGS_API_PORT", "26203"))
    server = commands.add_parser("serve", help="run the API on loopback")
    server.add_argument("--port", type=port, default=os.getenv("PIXIV_TAGS_API_PORT", "26203"))
    export = commands.add_parser("export", help="export reviewed translations for the Swift app")
    export.add_argument("--output", type=Path, default=ROOT.parent / "Resources" / "tags.json")
    args = parser.parse_args()
    try:
        if args.command == "start":
            return asyncio.run(start(args.port, args.api_port))
        if args.command == "serve":
            database_path()
            logging.basicConfig(level=os.getenv("LOG_LEVEL", "INFO").upper())
            uvicorn.run("pixiv_tags.app:create_app", factory=True, host="127.0.0.1", port=args.port,
                        workers=1, timeout_graceful_shutdown=3)
        if args.command == "export":
            export_file(database_path(), args.output)
    except (ValueError, OSError) as exc:
        parser.exit(1, f"{exc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
