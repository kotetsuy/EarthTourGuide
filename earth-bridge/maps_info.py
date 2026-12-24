"""Read-only Google Maps MCP lookup for the current Earth destination."""
import asyncio
import json
import os
import subprocess
from pathlib import Path
from urllib.parse import urlsplit

ENDPOINT = "https://mapstools.googleapis.com/mcp"
KEY_FILE = Path.home() / ".config/EarthTourGuide/maps.key"


SECRET_ATTRS = ("service", "google-maps", "account", "EarthTourGuide")


def _keyring_key():
    """Bound keyring lookup so a locked desktop cannot stall Earth startup."""
    try:
        result = subprocess.run(
            ["/usr/bin/secret-tool", "lookup", *SECRET_ATTRS],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=5, check=False,
        )
        if result.returncode == 0:
            return result.stdout.decode("utf-8").strip()
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        pass
    return ""


def _url(value):
    parsed = urlsplit(value)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username:
        raise ValueError("Invalid Maps link")
    return value


def card(data):
    """Keep all citations in Google's order. Never display unsourced results."""
    sources = []
    for place in data["places"]:
        attr = place["attribution"]
        title = attr["title"]
        if not isinstance(title, str) or not title.strip():
            raise ValueError("Missing title")
        links = place.get("googleMapsLinks") or place["google_maps_links"]
        sources.append({"title": title, "url": _url(attr["url"]),
                        "placeUrl": _url(links.get("placeUrl") or links["place_url"])})
    summary = data["summary"]
    if not sources or not isinstance(summary, str) or not summary.strip():
        raise ValueError("Missing summary or sources")
    return {"summary": summary, "sources": sources}


async def search(place, key):
    import httpx
    from mcp import ClientSession
    from mcp.client.streamable_http import streamable_http_client

    async with httpx.AsyncClient(headers={"X-Goog-Api-Key": key},
                                 timeout=10, follow_redirects=False) as http:
        async with streamable_http_client(ENDPOINT, http_client=http) as (rx, tx, _):
            async with ClientSession(rx, tx) as session:
                await session.initialize()
                tools = (await session.list_tools()).tools
                tool = next(t for t in tools if t.name == "search_places")
                props = tool.inputSchema["properties"]
                # MCP tool names and the REST schema can use different casing.
                query = f"{place} の観光の見どころと周辺の名所"
                if "text_query" in props:
                    args = dict(text_query=query, language_code="ja", page_size=3)
                elif "textQuery" in props:
                    args = dict(textQuery=query, languageCode="ja", pageSize=3)
                else:
                    raise ValueError("Unexpected search_places schema")
                result = await session.call_tool(tool.name, args)
                if result.isError:
                    raise ValueError("Maps search failed")
                data = result.structuredContent
                if not data:
                    data = json.loads(next(c.text for c in result.content if c.type == "text"))
                return card(data)


class MapsInfo:
    def __init__(self):
        self.task = None
        self.key = os.getenv("GOOGLE_MAPS_API_KEY", "").strip() or _keyring_key()
        self.status = "disabled"
        try:
            if not self.key and KEY_FILE.exists():
                self.key = KEY_FILE.read_text().strip()
            if self.key:
                import mcp.client.streamable_http  # noqa: F401
                self.status = "ready"
        except (ImportError, OSError, UnicodeError):
            self.key = ""
            self.status = "configuration_error"

    def move(self, place, publish):
        if not self.key:
            return
        if self.task:
            self.task.cancel()
        self.task = asyncio.create_task(self._update(place, publish))

    async def _update(self, place, publish):
        self.status = "searching"
        await publish({"type": "maps", "place": place})
        try:
            info = await asyncio.wait_for(search(place, self.key), timeout=12)
        except Exception as exc:
            # HTTP errors can contain credentials or response data.
            print(f"[maps] search unavailable ({type(exc).__name__})", flush=True)
            self.status = "unavailable"
            await publish({"type": "maps", "error": True})
            return
        self.status = "ok"
        await publish({"type": "maps", "place": place, **info})

    async def close(self):
        if self.task:
            self.task.cancel()
            await asyncio.gather(self.task, return_exceptions=True)
