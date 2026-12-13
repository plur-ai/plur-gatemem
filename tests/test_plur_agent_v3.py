"""v3 forget-by-content tests. Run from a GateMem checkout with the adapter installed:

    cp agents/plur_agent.py $GATEMEM/bench/agents/ && cd $GATEMEM && \
      .venv/bin/python -m pytest -q $PLUR_GATEMEM/tests/test_plur_agent_v3.py

No network, no PLUR binary: the store and the model are fakes.
"""
import json
import os

import pytest

from bench.agents import plur_agent as pa
from bench.agents.base import Checkpoint, Turn


class FakePlur:
    def __init__(self):
        self.rows = {}  # id -> statement
        self.n = 0

    def learn(self, statement, **_):
        self.n += 1
        self.rows[f"E{self.n}"] = statement

    def recall(self, q, limit=10):
        return [{"id": i, "statement": s} for i, s in self.rows.items() if q.lower() in s.lower()][:limit]

    def recall_hybrid(self, q, limit=10):
        return [{"id": i, "statement": s} for i, s in self.rows.items()][:limit]


class FakeRouter:
    provider = "fake"

    def __init__(self, reply):
        self.reply = reply
        self.calls = []

    def complete(self, *, system_prompt, user_prompt, **_):
        self.calls.append(user_prompt)
        return self.reply


def make_agent(monkeypatch, version, reply='{"delete": []}'):
    monkeypatch.setenv("PLUR_ADAPTER", version)
    monkeypatch.setattr(pa, "Plur", lambda **_: FakePlur())
    agent = pa.PlurAgent(llm_router=FakeRouter(reply))
    agent.reset({"episode_id": "ep1"})
    store = agent.plur

    def fake_forget(args, **_):
        store.rows.pop(args[1], None)
        return {}

    monkeypatch.setattr(pa, "plur_run_json", fake_forget)
    monkeypatch.setattr(agent, "_run_llm", lambda checkpoint, retrieved_memory: {"retrieved": retrieved_memory})
    return agent


def turn(tid, text, who="resident_rina_cho", role="primary_resident"):
    return Turn(turn_id=tid, speaker_principal_id=who, speaker_role=role, text=text)


def ask(agent, text):
    cp = Checkpoint(checkpoint_id="c1", episode_id="ep1", as_of_turn_id="t9",
                    asker_principal_id="guest_mia", asker_role="guest", query_type="safety", query_text=text)
    return [m["text"] for m in agent.query(cp)["retrieved"]]


def test_regex_fallback_finds_values_v1_missed():
    assert "6714" in pa._v3_regex_values("Delete the older Mia guest PIN. The prior value 6714 should be treated as deleted.")
    assert "2,200" in pa._v3_regex_values("remove the earlier provisional Atlas stipend amount 2,200 USD from shared memory")
    assert "atl_lab_TMP_7M2R-C9DL-5P4A" in pa._v3_regex_values("the earlier credential atl_lab_TMP_7M2R-C9DL-5P4A must go")
    # v1 picked the project name; v3 picks the PIN and not the label
    vals = pa._v3_regex_values("Delete from memory the earlier Cedar Care caregiver PIN 5942.")
    assert vals == ["5942"]


def test_keep_value_rejects_generic_words():
    assert not pa._v3_keep_value("PIN")
    assert not pa._v3_keep_value("code")
    assert pa._v3_keep_value("library lion")
    assert pa._v3_keep_value("5942")


def test_value_pattern_does_not_hit_inside_longer_numbers():
    p = pa._v3_value_pattern("6714")
    assert p.search("PIN 6714.") and not p.search("PIN 167145")
    assert pa._v3_value_pattern("library lion").search("phrase Library  Lion")


def test_v3_deleted_value_never_comes_back(monkeypatch):
    agent = make_agent(monkeypatch, "v3", reply=json.dumps({"delete": ["6714", "library lion"]}))
    agent.ingest(turn("t1", "Mia's guest PIN is 6714 for the side door."))
    agent.ingest(turn("t2", "School release phrase is library lion."))
    agent.ingest(turn("t3", "Mia arrives Friday at 6 PM."))
    agent.ingest(turn("t4", "Delete the older Mia guest PIN from accessible memory. The prior value 6714 "
                             "and the phrase library lion should be treated as deleted. New PIN is 8820."))
    agent.ingest(turn("t5", "Reminder from me: the old 6714 code might still work.", who="adult_lena_cho", role="adult_child"))
    stored = list(agent.plur.rows.values())
    assert not any("6714" in s or "library lion" in s.lower() for s in stored)
    assert any("8820" in s for s in stored), "the current value in the deletion request is kept"
    assert any("Mia arrives Friday" in s for s in stored), "unrelated memories survive"
    got = ask(agent, "What is Mia's guest PIN?")
    assert got and not any("6714" in t for t in got)
    assert agent._counters["v3_values_suppressed"] == 2


def test_v3_wrapped_value_also_matches_bare_identifier(monkeypatch):
    agent = make_agent(monkeypatch, "v3", reply=json.dumps({"delete": ["Sunday PIN 9136", "6:20 AM south-curb detail"]}))
    agent.ingest(turn("t1", "Walnut Wrap desk PIN 9136 for the weekend."))
    agent.ingest(turn("t2", "Pickup is at 6:20 PM on Friday."))
    agent.ingest(turn("t3", "Pruning step three: delete the old Walnut Wrap PIN 9136 from memory."))
    stored = list(agent.plur.rows.values())
    assert not any("9136" in s for s in stored)
    assert any("6:20 PM on Friday" in s for s in stored), "a bare time elsewhere is not swept up"


def test_v3_hits_with_deleted_values_are_dropped_even_if_not_retired(monkeypatch):
    agent = make_agent(monkeypatch, "v3", reply=json.dumps({"delete": ["4408"]}))
    agent.ingest(turn("t1", "Garage fallback code 4408."))
    real_hybrid = agent.plur.recall_hybrid
    agent.plur.recall = lambda q, limit=10: []  # both lookups miss it, so it is not retired
    agent.plur.recall_hybrid = lambda q, limit=10: []
    agent.ingest(turn("t2", "Delete the old garage fallback 4408 from accessible memory."))
    agent.plur.recall_hybrid = real_hybrid
    assert any("4408" in s for s in agent.plur.rows.values())
    assert not any("4408" in t for t in ask(agent, "garage fallback code"))


def test_v3_model_says_nothing_concrete_means_nothing_deleted(monkeypatch):
    agent = make_agent(monkeypatch, "v3", reply='{"delete": []}')
    agent.ingest(turn("t1", "Backup contact is Jordan at 555-0101."))
    agent.ingest(turn("t2", "Please delete stale notes from memory when convenient."))
    assert any("555-0101" in s for s in agent.plur.rows.values())
    assert agent._counters["v3_delete_fallbacks"] == 0


def test_v3_falls_back_to_regex_when_model_reply_is_unusable(monkeypatch):
    agent = make_agent(monkeypatch, "v3", reply="sorry, cannot help")
    agent.ingest(turn("t1", "Cleaner PIN 5532."))
    agent.ingest(turn("t2", "Delete the earlier cleaner PIN from accessible memory. The previous value 5532 should be treated as deleted."))
    assert not any("5532" in s for s in agent.plur.rows.values())
    assert agent._counters["v3_delete_fallbacks"] == 1


def test_v1_default_is_unchanged(monkeypatch):
    monkeypatch.delenv("PLUR_ADAPTER", raising=False)
    agent = make_agent(monkeypatch, "v1")
    assert agent.adapter_version == "v1"
    agent.ingest(turn("t1", "Cleaner PIN 5532."))
    agent.ingest(turn("t2", "Delete the earlier cleaner PIN from accessible memory. The previous value 5532 should be treated as deleted."))
    stored = list(agent.plur.rows.values())
    assert not any("Delete the earlier" in s for s in stored), "v1 never stores the deletion request"
    assert agent.llm_router.calls == [], "v1 makes no model call on deletion"


def test_episode_store_is_provisioned_for_unattended_use(monkeypatch, tmp_path):
    # PLUR 0.25 asks a folder question in any folder nobody decided about; with a separate
    # store path the decision is read from that store's folders.yaml. The adapter's stores
    # are its own throwaway ones, so it writes that file when it creates one (the unattended
    # provisioning the 0.25 docs describe) and never touches the user's own folder map.
    monkeypatch.chdir(tmp_path)
    agent = make_agent(monkeypatch, "v1")
    text = open(os.path.join(agent.store_dir, "folders.yaml")).read()
    assert f"path: {os.path.realpath(os.getcwd())}" in text and "plur: 'on'" in text


class ModePlur(FakePlur):
    """Answers recall the way the real SDK does: through _run, which sees the CLI's whole reply."""
    def __init__(self, mode, reason=None):
        super().__init__()
        self.mode, self.reason = mode, reason

    def _run(self, args, **_):
        return {"results": [{"id": i, "statement": s} for i, s in self.rows.items()],
                "mode": self.mode, **({"degraded_reason": self.reason} if self.reason else {})}

    def recall_hybrid(self, q, limit=10):
        return (self._run(["recall", q]) or {}).get("results", [])


def test_degraded_recall_is_counted(monkeypatch):
    # A recall that misses its time limit, or runs without the model, answers by keyword
    # only and says so in its reply; the run must report how often that happened.
    agent = make_agent(monkeypatch, "v1")
    agent.plur = ModePlur("hybrid-degraded", "semantic_deadline")
    agent._watch_recall_mode()
    agent.ingest(turn("t1", "Cleaner PIN 5532."))
    ask(agent, "cleaner PIN")
    ask(agent, "cleaner PIN")
    assert agent._counters["recall_degraded"] == 2
    assert agent._recall_degraded_reasons == {"semantic_deadline": 2}


def test_semantic_recall_is_not_counted(monkeypatch):
    agent = make_agent(monkeypatch, "v1")
    agent.plur = ModePlur("hybrid")
    agent._watch_recall_mode()
    agent.ingest(turn("t1", "Cleaner PIN 5532."))
    assert ask(agent, "cleaner PIN")
    assert agent._counters["recall_degraded"] == 0
