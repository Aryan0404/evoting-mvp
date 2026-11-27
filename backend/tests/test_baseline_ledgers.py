# backend/tests/test_baseline_ledgers.py
"""
Tests for the controlled-baseline ledger clients (Section 6.3) against small
in-process servers that speak the same HTTP APIs as etcd's gRPC gateway and
CometBFT's JSON-RPC (only the calls the clients use).

  cd backend && python -m pytest -q tests/test_baseline_ledgers.py
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import socket
import sys
import threading
import time

import pytest
from aiohttp import web

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from app import baseline_ledgers as bl     # noqa: E402


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class MockEtcd:
    """POST /v3/kv/put with base64 key/value → {"header": {"revision": "<n>"}}."""
    def __init__(self):
        self.store, self.rev = {}, 1

    async def put(self, req):
        body = await req.json()
        k = base64.b64decode(body["key"]).decode()
        v = base64.b64decode(body["value"])
        self.rev += 1
        self.store[k] = v
        return web.json_response({"header": {"cluster_id": "1", "member_id": "2",
                                             "revision": str(self.rev), "raft_term": "2"}})

    def app(self):
        a = web.Application(client_max_size=4 * 1024 * 1024)
        a.router.add_post("/v3/kv/put", self.put)
        return a


class MockCometBFT:
    """
    JSON-RPC broadcast_tx_commit with a kvstore-style CheckTx: exactly one '='
    and a non-empty key; a repeated tx is rejected as the mempool cache would.
    """
    def __init__(self, block_ms=5):
        self.txs, self.seen, self.height, self.block_ms = {}, set(), 1, block_ms

    async def rpc(self, req):
        body = await req.json()
        assert body["method"] == "broadcast_tx_commit"
        tx = base64.b64decode(body["params"]["tx"])
        if tx in self.seen:
            return web.json_response({"jsonrpc": "2.0", "id": body["id"],
                                      "error": {"code": -32603, "message": "tx already exists in cache"}})
        parts = tx.split(b"=")
        if len(parts) != 2 or not parts[0]:
            return web.json_response({"jsonrpc": "2.0", "id": body["id"], "result": {
                "check_tx": {"code": 1, "log": "invalid tx format"}, "tx_result": {}, "hash": "", "height": "0"}})
        self.seen.add(tx)
        await asyncio.sleep(self.block_ms / 1000)
        self.height += 1
        self.txs[parts[0].decode()] = parts[1]
        return web.json_response({"jsonrpc": "2.0", "id": body["id"], "result": {
            "check_tx": {"code": 0}, "tx_result": {"code": 0}, "hash": "AB" * 32, "height": str(self.height)}})

    def app(self):
        a = web.Application(client_max_size=4 * 1024 * 1024)
        a.router.add_post("/", self.rpc)
        return a


def serve(app_factory):
    """Run an aiohttp app on a free port in a background thread; return its URL."""
    port = free_port()
    loop = asyncio.new_event_loop()
    ready = threading.Event()

    def run():
        asyncio.set_event_loop(loop)
        runner = web.AppRunner(app_factory())
        loop.run_until_complete(runner.setup())
        loop.run_until_complete(web.TCPSite(runner, "127.0.0.1", port).start())
        ready.set()
        loop.run_forever()

    threading.Thread(target=run, daemon=True).start()
    ready.wait(5)
    return f"http://127.0.0.1:{port}"


@pytest.fixture()
def reset_client():
    bl._client = None
    yield
    bl._client = None          # the client belonged to the test's event loop, which has closed


def payload(i=0):
    return json.dumps({"ballot_id": f"b{i}", "ciphertext": ["12" * 600], "zkp_proof": "pr==",
                       "num_candidates": 2}).encode()


def test_tx_never_contains_extra_equals():
    for i in range(200):
        tx = bl.cometbft_tx(f"{i:064x}", payload(i) + bytes([i]) * i)
        assert tx.count(b"=") == 1


def test_etcd_publish_and_values_roundtrip(monkeypatch, reset_client):
    m1, m2 = MockEtcd(), MockEtcd()
    urls = [serve(m1.app), serve(m2.app)]
    monkeypatch.setenv("LEDGER_BACKEND", "etcd")
    monkeypatch.setenv("ETCD_ENDPOINTS", ",".join(urls))

    async def go():
        out = [await bl.publish(payload(i), f"h{i}") for i in range(10)]
        await bl.close()
        return out
    ids = asyncio.run(go())
    assert all(x.startswith("etcd-rev-") for x in ids)
    assert len(m1.store) == 5 and len(m2.store) == 5                 # round-robin over members
    assert m1.store["ballots/h0"] == payload(0)


def test_cometbft_publish_commits(monkeypatch, reset_client):
    m = MockCometBFT()
    monkeypatch.setenv("LEDGER_BACKEND", "cometbft")
    monkeypatch.setenv("COMETBFT_ENDPOINTS", serve(m.app))

    async def go():
        out = await asyncio.gather(*(bl.publish(payload(i), f"{i:064x}") for i in range(50)))
        await bl.close()
        return out
    ids = asyncio.run(go())
    assert len(set(ids)) == 50 and all(x.startswith("cometbft-h") for x in ids)
    k = f"{7:064x}"
    raw = m.txs[k] + b"=" * (-len(m.txs[k]) % 4)
    assert base64.urlsafe_b64decode(raw) == payload(7)


def test_cometbft_failures_raise(monkeypatch, reset_client):
    m = MockCometBFT()
    monkeypatch.setenv("LEDGER_BACKEND", "cometbft")
    monkeypatch.setenv("COMETBFT_ENDPOINTS", serve(m.app))

    async def go():
        await bl.publish(payload(1), "k1")
        with pytest.raises(RuntimeError):            # duplicate tx: rpc error
            await bl.publish(payload(1), "k1")
        await bl.close()
    asyncio.run(go())
    with pytest.raises(RuntimeError):
        bl.parse_cometbft({"result": {"check_tx": {"code": 1, "log": "bad"}, "tx_result": {}, "height": "0"}})
    with pytest.raises(RuntimeError):
        bl.parse_cometbft({"result": {"check_tx": {"code": 0}, "tx_result": {"code": 2, "log": "x"}, "height": "9"}})
    with pytest.raises(RuntimeError):
        bl.parse_cometbft({"result": {"check_tx": {"code": 0}, "tx_result": {"code": 0}, "height": "0"}})
    assert bl.parse_cometbft({"result": {"check_tx": {"code": 0}, "deliver_tx": {"code": 0}, "height": "4", "hash": "X"}}).startswith("cometbft-h4")


def test_unreachable_ledger_raises(monkeypatch, reset_client):
    monkeypatch.setenv("LEDGER_BACKEND", "etcd")
    monkeypatch.setenv("ETCD_ENDPOINTS", f"http://127.0.0.1:{free_port()}")
    monkeypatch.setenv("BASELINE_TIMEOUT_S", "2")
    with pytest.raises(Exception):
        asyncio.run(bl.publish(payload(), "x"))


def test_pulsar_path_unchanged(monkeypatch):
    """With the default backend, publish_ballot must not touch the baseline clients."""
    monkeypatch.delenv("LEDGER_BACKEND", raising=False)
    assert bl.backend_name() == "pulsar"


@pytest.mark.parametrize("backend", ["etcd", "cometbft"])
def test_storage_bench_against_mock(monkeypatch, backend):
    from tools import bench_baseline_storage as bbs
    if backend == "etcd":
        urls = [serve(MockEtcd().app) for _ in range(3)]
        monkeypatch.setenv("ETCD_ENDPOINTS", ",".join(urls))
    else:
        urls = [serve(MockCometBFT(block_ms=2).app) for _ in range(4)]
        monkeypatch.setenv("COMETBFT_ENDPOINTS", ",".join(urls))
    t = time.time()
    row = bbs.run_http(backend, "k2", 3, [payload(i) for i in range(20)], inflight=32, procs=2)
    assert row["failed"] == 0, row["errors"]
    assert row["acked"] > 50 and row["throughput_mean"] > 0
    assert len(row["per_second"]) == 3 and row["ack_p50_ms"] is not None
    assert time.time() - t < 20
