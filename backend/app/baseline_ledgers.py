# backend/app/baseline_ledgers.py
"""
Consensus-ordered ledgers for the controlled baseline (paper, Section 6.3).
───────────────────────────────────────────────────────────────────────────

The proposed system appends each accepted ballot to Pulsar/BookKeeper, where
no consensus round runs per write. To measure what that choice is worth, the
same collectors can instead append each ballot to a log that orders every
write by consensus, on the same machine and with the same ballot checks:

  etcd      3 members, Raft (crash-fault tolerant). One ballot = one PUT that
            the Raft leader must replicate to a majority before it returns.
  cometbft  4 validators, Tendermint BFT (tolerates one Byzantine validator).
            One ballot = one transaction; the call returns only after the
            transaction is committed in a block (broadcast_tx_commit).

Select with LEDGER_BACKEND=pulsar|etcd|cometbft (default pulsar). Requests
are spread round-robin over the members, as collectors in a deployment would
spread them over validators. A failed or timed-out append raises, so the
collector refuses the vote and restores the ticket exactly as it does when
Pulsar fails (Algorithm 1).

Both clients use only HTTP (etcd's gRPC gateway and CometBFT's JSON-RPC), so no
extra Python dependency is needed.
"""

from __future__ import annotations

import base64
import itertools
import os
from typing import Optional

import httpx

ETCD_DEFAULT = "http://etcd1:2379,http://etcd2:2379,http://etcd3:2379"
COMETBFT_DEFAULT = ("http://cometbft0:26657,http://cometbft1:26657,"
                    "http://cometbft2:26657,http://cometbft3:26657")
KEY_PREFIX = "ballots/"

_client: Optional[httpx.AsyncClient] = None
_rr = None


def backend_name() -> str:
    return os.environ.get("LEDGER_BACKEND", "pulsar").strip().lower()


def endpoints(backend: str) -> list[str]:
    raw = (os.environ.get("ETCD_ENDPOINTS", ETCD_DEFAULT) if backend == "etcd"
           else os.environ.get("COMETBFT_ENDPOINTS", COMETBFT_DEFAULT))
    return [e.strip().rstrip("/") for e in raw.split(",") if e.strip()]


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def b64url_nopad(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def etcd_put_body(key: str, payload: bytes) -> dict:
    """Body for etcd's gRPC-gateway PUT (keys and values are base64)."""
    return {"key": b64((KEY_PREFIX + key).encode()), "value": b64(payload)}


def cometbft_tx(key: str, payload: bytes) -> bytes:
    """
    A transaction for CometBFT's kvstore application, which accepts exactly one
    '=' between key and value. The value is base64url without padding, so it
    never contains '='. The key is unique per ballot, so the mempool never sees
    a duplicate transaction.
    """
    return f"{key}={b64url_nopad(payload)}".encode()


def cometbft_rpc_body(tx: bytes, rpc_id: int = 1) -> dict:
    return {"jsonrpc": "2.0", "id": rpc_id, "method": "broadcast_tx_commit",
            "params": {"tx": b64(tx)}}


def parse_etcd(resp_json: dict) -> str:
    rev = (resp_json.get("header") or {}).get("revision")
    if rev is None:
        raise RuntimeError(f"etcd put failed: {resp_json}")
    return f"etcd-rev-{rev}"


def parse_cometbft(resp_json: dict) -> str:
    if "error" in resp_json and resp_json["error"]:
        raise RuntimeError(f"cometbft rpc error: {resp_json['error']}")
    res = resp_json.get("result") or {}
    check = res.get("check_tx") or {}
    # CometBFT 0.38 reports the block result as tx_result (deliver_tx before 0.38).
    deliver = res.get("tx_result") or res.get("deliver_tx") or {}
    if int(check.get("code", 0)) != 0:
        raise RuntimeError(f"cometbft check_tx rejected: {check.get('log', check)}")
    if int(deliver.get("code", 0)) != 0:
        raise RuntimeError(f"cometbft tx failed: {deliver.get('log', deliver)}")
    height = res.get("height")
    if height in (None, "0", 0):
        raise RuntimeError(f"cometbft tx not committed: {res}")
    return f"cometbft-h{height}-{res.get('hash', '')[:16]}"


def get_client() -> httpx.AsyncClient:
    global _client, _rr
    if _client is None:
        conns = int(os.environ.get("BASELINE_MAX_CONNECTIONS", "256"))
        timeout = float(os.environ.get("BASELINE_TIMEOUT_S", "40"))
        _client = httpx.AsyncClient(
            timeout=httpx.Timeout(timeout),
            limits=httpx.Limits(max_connections=conns, max_keepalive_connections=conns))
        _rr = itertools.cycle(endpoints(backend_name()))
    return _client


async def publish(payload: bytes, key: str) -> str:
    """Append one ballot to the selected consensus-ordered ledger; raise on failure."""
    backend = backend_name()
    client = get_client()
    url = next(_rr)
    if backend == "etcd":
        r = await client.post(f"{url}/v3/kv/put", json=etcd_put_body(key, payload))
        r.raise_for_status()
        return parse_etcd(r.json())
    if backend == "cometbft":
        r = await client.post(url, json=cometbft_rpc_body(cometbft_tx(key, payload)))
        r.raise_for_status()
        return parse_cometbft(r.json())
    raise RuntimeError(f"unknown LEDGER_BACKEND {backend!r}")


async def close():
    global _client
    if _client is not None:
        await _client.aclose()
        _client = None
