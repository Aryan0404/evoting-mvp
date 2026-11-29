"""A consumed ticket is re-issued on every exit without a confirmed ledger
append, and a retry that arrives while the append is still pending is told to
retry later (503) rather than that the ticket was used (409)."""
import asyncio
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
for k, v in {"SECRET_KEY": "test", "DATABASE_URL": "postgresql+asyncpg://u:p@localhost/x",
             "REDIS_URL": "redis://localhost:6379/0", "PULSAR_URL": "pulsar://localhost:6650"}.items():
    os.environ.setdefault(k, v)   # only read by the settings object; nothing connects

import pytest

from app.services import ledger_service as ls


class FakeRedis:
    def __init__(self):
        self.d = {}

    async def get(self, k):
        return self.d.get(k)

    async def getdel(self, k):
        return self.d.pop(k, None)

    async def set(self, k, v, ex=None):
        self.d[k] = v

    async def delete(self, k):
        self.d.pop(k, None)

    async def exists(self, k):
        return int(k in self.d)

    async def incr(self, k):
        self.d[k] = int(self.d.get(k, 0)) + 1
        return self.d[k]


@pytest.fixture
def env(monkeypatch):
    r = FakeRedis()

    async def get_redis():
        return r

    async def no_lockdown():
        return False

    monkeypatch.setattr(ls, "get_redis", get_redis)
    monkeypatch.setattr(ls, "_lockdown_active", no_lockdown)
    monkeypatch.setattr(ls.settings, "verify_ballot_proofs", False)
    monkeypatch.setattr(ls.settings, "verify_device_signatures", False)
    r.d[ls._ticket_key("T1")] = "pk"
    return r, monkeypatch


def cast():
    return ls.ingest_vote("T1", "ct", None, 2, ts=time.time())


def test_failed_append_restores_ticket(env):
    r, mp = env

    async def fail(payload, partition_key=None):
        raise RuntimeError("quorum lost")

    mp.setattr(ls.pulsar_client, "publish_ballot", fail)
    with pytest.raises(ls.LedgerUnavailableError):
        asyncio.run(cast())
    assert r.d[ls._ticket_key("T1")] == "pk"
    assert not any(k.startswith(ls.PENDING_PREFIX) for k in r.d)


def test_cancelled_request_restores_ticket(env):
    r, mp = env

    async def hang(payload, partition_key=None):
        await asyncio.sleep(60)

    mp.setattr(ls.pulsar_client, "publish_ballot", hang)

    async def main():
        t = asyncio.create_task(cast())
        await asyncio.sleep(0.05)
        t.cancel()
        with pytest.raises(asyncio.CancelledError):
            await t

    asyncio.run(main())
    assert r.d[ls._ticket_key("T1")] == "pk"
    assert not any(k.startswith(ls.PENDING_PREFIX) for k in r.d)


def test_retry_while_pending_is_told_to_retry_later(env):
    r, mp = env
    gate = None

    async def slow(payload, partition_key=None):
        await gate.wait()
        raise RuntimeError("quorum lost")

    mp.setattr(ls.pulsar_client, "publish_ballot", slow)

    async def main():
        nonlocal gate
        gate = asyncio.Event()
        first = asyncio.create_task(cast())
        await asyncio.sleep(0.05)
        with pytest.raises(ls.LedgerUnavailableError):      # 503, not 409
            await cast()
        gate.set()
        with pytest.raises(ls.LedgerUnavailableError):
            await first

        async def ok(payload, partition_key=None):
            return "msg-1"

        mp.setattr(ls.pulsar_client, "publish_ballot", ok)
        res = await cast()                                  # ticket was re-issued
        assert res["sequence_no"] == 1

    asyncio.run(main())
    assert ls._ticket_key("T1") not in r.d


def test_used_ticket_is_still_409(env):
    r, mp = env

    async def ok(payload, partition_key=None):
        return "msg-1"

    mp.setattr(ls.pulsar_client, "publish_ballot", ok)
    asyncio.run(cast())
    with pytest.raises(ls.TicketInvalidError):
        asyncio.run(cast())
