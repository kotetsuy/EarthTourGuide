"""Exercise real MCP transport against a loopback fixture, without a Google key."""
import asyncio
import json
import os
import subprocess
import unittest
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import bridge
import maps_info

URL = "https://maps.google.com/?q=Tokyo+Tower"
DATA = {"summary": "展望台 [0]", "places": [
    {"attribution": {"title": "東京タワー", "url": URL},
     "googleMapsLinks": {"placeUrl": URL}}]}


class Tests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.calls = []
        self.enterContext(patch.object(bridge, "hub", bridge.Hub()))
        self.fields = ["text_query", "language_code", "page_size"]
        self.structured = True
        app = web.Application()
        app.router.add_post("/mcp", self.mcp)
        server = TestServer(app)
        await server.start_server()
        self.addAsyncCleanup(server.close)
        with patch.dict(os.environ, GOOGLE_MAPS_API_KEY="fixture"):
            self.client = TestClient(TestServer(bridge.make_app()))
        self.enterContext(patch.object(maps_info, "ENDPOINT", str(server.make_url("/mcp"))))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)
        self.controller = await self.client.ws_connect("/ingest")
        self.screen = await self.client.ws_connect("/stream?maps=1")

    async def mcp(self, request):
        self.assertEqual(request.headers["X-Goog-Api-Key"], "fixture")
        body = await request.json()
        method = body["method"]
        if method == "initialize":
            result = {"protocolVersion": body["params"]["protocolVersion"],
                      "serverInfo": {"name": "fixture", "version": "1"},
                      "capabilities": {"tools": {}}}
        elif method == "notifications/initialized":
            return web.Response(status=202)
        elif method == "tools/list":
            props = {name: {} for name in self.fields}
            result = {"tools": [{"name": "search_places",
                                 "inputSchema": {"type": "object", "properties": props}}]}
        elif method == "tools/call":
            self.calls.append(body["params"])
            result = {"content": [{"type": "text", "text": json.dumps(DATA)}]}
            if self.structured:
                result["structuredContent"] = DATA
        else:
            raise AssertionError(method)
        return web.json_response({"jsonrpc": "2.0", "id": body["id"], "result": result})

    async def move(self, place):
        cmd = {"cmd": "flyto", "place": place}
        response = await self.client.post("/control", json=cmd)
        self.assertEqual(response.status, 200)
        self.assertEqual(await self.controller.receive_json(timeout=2), cmd)

    async def test_search(self):
        for fields in [self.fields, ["textQuery", "languageCode", "pageSize"]]:
            self.fields = fields
            await self.move("東京タワー")
            self.assertEqual((await self.screen.receive_json(timeout=2))["place"], "東京タワー")
            msg = await self.screen.receive_json(timeout=5)
            self.assertEqual(msg["summary"], DATA["summary"])
            self.assertEqual(msg["sources"][0]["url"], URL)
            self.assertEqual(self.calls[-1], {"name": "search_places", "arguments":
                dict(zip(fields, ["東京タワー の観光の見どころと周辺の名所", "ja", 3]))})
            self.structured = False

    @patch.dict(os.environ, GOOGLE_MAPS_API_KEY="")
    @patch("maps_info.subprocess.run")
    def test_keyring(self, run):
        run.return_value = subprocess.CompletedProcess([], 0, b"test-key\n")
        with patch.object(maps_info.Path, "read_text", side_effect=AssertionError):
            self.assertEqual(maps_info.MapsInfo().key, "test-key")
        self.assertEqual(run.call_args.args[0], [
            "/usr/bin/secret-tool", "lookup", "service", "google-maps",
            "account", "EarthTourGuide"])
        self.assertEqual(run.call_args.kwargs["timeout"], 5)

    @patch.dict(os.environ, GOOGLE_MAPS_API_KEY="")
    @patch("maps_info.subprocess.run")
    def test_keyring_failures(self, run):
        with patch.object(maps_info.Path, "exists", return_value=False):
            for error in (FileNotFoundError(), subprocess.TimeoutExpired("lookup", 5)):
                run.side_effect = error
                self.assertEqual(maps_info.MapsInfo().status, "disabled")
        run.side_effect = None
        run.return_value = subprocess.CompletedProcess([], 1, b"ignored")
        with patch.object(maps_info.Path, "exists", return_value=True), \
                patch.object(maps_info.Path, "read_text", return_value="legacy"):
            self.assertEqual(maps_info.MapsInfo().key, "legacy")

    @patch("maps_info._keyring_key", return_value="")
    async def test_disabled(self, _lookup):
        with patch.dict(os.environ, GOOGLE_MAPS_API_KEY=""), patch.object(maps_info.Path, "exists", return_value=False):
            self.assertEqual(maps_info.MapsInfo().status, "disabled")
        self.client.app[bridge.MAPS].key = ""
        await self.move("Paris")
        self.assertIsNone(self.client.app[bridge.MAPS].task)

    async def test_replaced_and_failed(self):
        async def fake(place, key):
            if place == "Paris":
                await asyncio.sleep(30)
            raise TimeoutError()
        with patch.object(maps_info, "search", fake):
            await self.move("Paris")
            await self.screen.receive_json(timeout=2)
            old = self.client.app[bridge.MAPS].task
            await self.move("Kyoto")
            self.assertEqual((await self.screen.receive_json(timeout=2))["place"], "Kyoto")
            self.assertTrue((await self.screen.receive_json(timeout=2))["error"])
            self.assertTrue(old.cancelled())
            await self.controller.send_bytes(b"frame")
            self.assertEqual(await self.screen.receive_bytes(timeout=2), b"frame")

    async def test_no_billing_for_browser_or_dismiss(self):
        for cmd in [{"cmd": "dismiss"}, {"cmd": "flyto", "place": "Paris"}]:
            headers = {"Origin": "http://localhost:8000"} if "place" in cmd else {}
            response = await self.client.post("/control", json=cmd, headers=headers)
            self.assertEqual(response.status, 200)
            self.assertEqual(await self.controller.receive_json(timeout=2), cmd)
            self.assertIsNone(self.client.app[bridge.MAPS].task)

    def test_snake_case_links(self):
        data = {"summary": "展望台 [0]", "places": [
            {"attribution": {"title": "東京タワー", "url": URL},
             "google_maps_links": {"place_url": URL}}]}
        self.assertEqual(maps_info.card(data), maps_info.card(DATA))

    def test_no_unsafe_or_missing_sources(self):
        for url in ["javascript:alert(1)", ""]:
            with self.assertRaises(ValueError):
                maps_info.card({"summary": "x", "places": [
                    {**DATA["places"][0], "attribution": {"title": "x", "url": url}}]})


if __name__ == "__main__":
    unittest.main()
