"""Counting rule: only the first stored record per ticket hash H(T) is counted
(paper, Appendix A, "Lost acknowledgements")."""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from app.services.tally_service import first_record_per_ticket  # noqa: E402


def rec(nullifier, choice, seq):
    return json.dumps({"nullifier": nullifier, "choice": choice, "seq": seq})


def test_keeps_first_record_per_ticket_in_ledger_order():
    ledger = [rec("a", 0, 1), rec("b", 1, 2), rec("a", 1, 3), rec("c", 0, 4), rec("b", 0, 5)]
    kept, skipped = first_record_per_ticket(ledger)
    assert [r["seq"] for r in kept] == [1, 2, 4]
    assert [r["choice"] for r in kept] == [0, 1, 0]      # the later duplicates' choices are ignored
    assert skipped == 2


def test_no_duplicates_counts_everything():
    ledger = [rec(str(i), i % 2, i) for i in range(100)]
    kept, skipped = first_record_per_ticket(ledger)
    assert len(kept) == 100 and skipped == 0


def test_accepts_bytes_and_dicts():
    ledger = [rec("a", 0, 1).encode(), {"nullifier": "a", "choice": 1, "seq": 2}, {"nullifier": "b", "seq": 3}]
    kept, skipped = first_record_per_ticket(ledger)
    assert [r["seq"] for r in kept] == [1, 3] and skipped == 1


def test_records_without_ticket_hash_are_kept():
    kept, skipped = first_record_per_ticket([{"seq": 1}, {"seq": 2}])
    assert len(kept) == 2 and skipped == 0


def test_homomorphic_total_counts_each_ticket_once():
    from phe import paillier
    from app.services.tally_service import homomorphic_tally, decrypt_totals, encrypt_vote

    pub, priv = paillier.generate_paillier_keypair(n_length=512)
    ballots = [("t1", 0), ("t2", 1), ("t1", 1), ("t3", 1)]           # t1's retry was stored twice
    ledger = [{"nullifier": t, "ct": encrypt_vote(pub, c, 2)} for t, c in ballots]
    kept, skipped = first_record_per_ticket(ledger)
    totals = decrypt_totals(priv, homomorphic_tally([r["ct"] for r in kept], 2, pub))
    assert totals == [1, 2] and skipped == 1
