"""Small async Pixiv App API client used by the web operations.

The client deliberately keeps the Pixiv signing/authentication details here so
operations can remain concerned with pagination and persistence.  Requests are
rate limited within one Operations lifespan: overlapping jobs cannot
independently defeat a Pixiv 429 cooldown.
"""

from __future__ import annotations

import asyncio
import hashlib
import inspect
import logging
import os
from collections.abc import Awaitable, Callable
from datetime import datetime, timezone
from typing import Any
from urllib.parse import urlsplit

import httpx

logger = logging.getLogger(__name__)

_PIXIV_API = "https://app-api.pixiv.net"
_PIXIV_OAUTH = "https://oauth.secure.pixiv.net/auth/token"
_CLIENT_ID = "MOBrBDS8blbauoSck0ZfDbtuzpyT"
_CLIENT_SECRET = "lsACyCD94FhDUtGTXi3QzcFE2uU1hqtDaKeqrdwj"
_CLIENT_HASH_SECRET = "28c1fdd170a5204386cb1313c7077b34f83e4aaf4aa829ce78c231e05b0bae2c"

Waiter = Callable[[float], Awaitable[Any]]
CooldownObserver = Callable[[float], Awaitable[Any] | Any]


class PixivAPIError(RuntimeError):
    """An API failure with a safe, user-facing message."""


class PixivClient:
    """Async Pixiv client with shared 429 backoff for one client lifespan."""

    def __init__(
        self,
        refresh_token: str | None = None,
        *,
        transport: httpx.AsyncBaseTransport | None = None,
    ):
        self.refresh_token = refresh_token or os.getenv("REFRESH_TOKEN")
        if not self.refresh_token:
            raise ValueError("请配置 Pixiv 的 REFRESH_TOKEN")
        self._access_token: str | None = None
        self._token_lock = asyncio.Lock()
        timeout = float(os.getenv("PIXIV_TIMEOUT", "30"))
        self._client = httpx.AsyncClient(timeout=timeout, transport=transport)
        self._wait_429 = max(0.0, float(os.getenv("PIXIV_429_WAIT_TIME") or "300"))
        self._max_429_retries = max(0, int(os.getenv("PIXIV_429_MAX_RETRIES") or "3"))
        self._cooldown_until = 0.0
        self._closed = False

    @staticmethod
    async def _notify_cooldown(observer: CooldownObserver | None, seconds: float) -> None:
        if observer is None:
            return
        outcome = observer(seconds)
        if inspect.isawaitable(outcome):
            await outcome

    @staticmethod
    def _headers(access_token: str | None = None) -> dict[str, str]:
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        digest = hashlib.md5((now + _CLIENT_HASH_SECRET).encode()).hexdigest()
        headers = {
            "User-Agent": "PixivIOSApp/7.13.3 (iOS 14.6; iPhone13,2)",
            "X-Client-Time": now,
            "X-Client-Hash": digest,
            "App-OS": "ios",
            "App-OS-Version": "14.6",
            "App-Version": "7.13.3",
            "Accept-Language": "zh-CN",
            "Accept": "application/json",
        }
        if access_token:
            headers["Authorization"] = f"Bearer {access_token}"
        return headers

    async def _wait(self, seconds: float, waiter: Waiter | None) -> None:
        if seconds <= 0:
            return
        if waiter is not None:
            await waiter(seconds)
        else:
            await asyncio.sleep(seconds)


    async def _refresh_access_token(self) -> str:
        async with self._token_lock:
            if self._access_token:
                return self._access_token
            try:
                response = await self._client.post(
                    _PIXIV_OAUTH,
                    data={
                        "client_id": _CLIENT_ID,
                        "client_secret": _CLIENT_SECRET,
                        "grant_type": "refresh_token",
                        "refresh_token": self.refresh_token,
                        "get_secure_url": "true",
                    },
                    headers=self._headers(),
                )
                response.raise_for_status()
                payload = response.json()
            except httpx.HTTPStatusError as exc:
                logger.error("Pixiv OAuth refresh failed with HTTP %s", exc.response.status_code)
                raise PixivAPIError("Pixiv 认证失败，请检查配置") from exc
            except (httpx.HTTPError, ValueError) as exc:
                logger.error("Pixiv OAuth refresh failed: %s", type(exc).__name__)
                raise PixivAPIError("Pixiv 认证失败，请检查配置") from exc
            token = payload.get("access_token") if isinstance(payload, dict) else None
            if not token:
                raise PixivAPIError("Pixiv 认证响应缺少访问令牌")
            self._access_token = str(token)
            logger.info("Pixiv access token refreshed")
            return self._access_token

    @staticmethod
    def _safe_url(url: str) -> str:
        parts = urlsplit(url)
        return parts.path or "/"

    async def get(
        self,
        endpoint: str,
        *,
        params: dict[str, Any] | None = None,
        waiter: Waiter | None = None,
        on_cooldown: CooldownObserver | None = None,
    ) -> dict[str, Any]:
        """GET a Pixiv endpoint; endpoint may be an already validated next_url."""
        url = endpoint if endpoint.startswith("https://") else _PIXIV_API + endpoint
        retries_429 = 0
        refreshed = False
        while True:
            token = await self._refresh_access_token()
            while True:
                remaining = self._cooldown_until - asyncio.get_running_loop().time()
                if remaining <= 0:
                    break
                await self._notify_cooldown(on_cooldown, remaining)
                await self._wait(remaining, waiter)
            try:
                response = await self._client.get(
                    url, params=params, headers=self._headers(token)
                )
            except httpx.HTTPError as exc:
                logger.error("Pixiv request failed at %s: %s", self._safe_url(url), type(exc).__name__)
                raise PixivAPIError(f"连接 Pixiv 失败（{self._safe_url(url)}）") from exc

            if response.status_code == 429:
                self._cooldown_until = max(
                    self._cooldown_until, asyncio.get_running_loop().time() + self._wait_429,
                )
                if retries_429 >= self._max_429_retries:
                    logger.error("Pixiv rate limit retry limit reached")
                    raise PixivAPIError("Pixiv 持续限流，已达到重试上限")
                retries_429 += 1
                delay = self._wait_429
                logger.warning(
                    "Pixiv rate limited; waiting %.0f seconds (retry %d/%d)",
                    delay,
                    retries_429,
                    self._max_429_retries,
                )
                continue

            if response.status_code in (400, 401) and not refreshed:
                text = response.text.lower()
                if response.status_code == 401 or "oauth" in text or "access token" in text:
                    if self._access_token == token:
                        self._access_token = None
                    refreshed = True
                    continue

            try:
                response.raise_for_status()
                payload = response.json()
            except httpx.HTTPStatusError as exc:
                logger.error("Pixiv request failed at %s with HTTP %s", self._safe_url(url), exc.response.status_code)
                raise PixivAPIError(f"Pixiv 请求失败（HTTP {exc.response.status_code}）") from exc
            except (httpx.HTTPError, ValueError) as exc:
                logger.error("Pixiv response invalid at %s: %s", self._safe_url(url), type(exc).__name__)
                raise PixivAPIError("Pixiv 返回了无效的响应") from exc
            if not isinstance(payload, dict):
                raise PixivAPIError("Pixiv 返回了无效的响应")
            return payload

    async def close(self) -> None:
        if not self._closed:
            self._closed = True
            await self._client.aclose()
