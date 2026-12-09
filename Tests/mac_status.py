"""Exercise the Swift reader against temporary Codex databases and rollout events."""
import json
import sqlite3
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

with TemporaryDirectory() as directory:
    home = Path(directory)
    log = home / "root.jsonl"
    with sqlite3.connect(home / "state_5.sqlite") as state:
        state.executescript("""
            CREATE TABLE threads(id, name, title, rollout_path, agent_path, agent_role,
                agent_nickname, model, updated_at_ms, created_at_ms, archived, thread_source);
            CREATE TABLE thread_spawn_edges(parent_thread_id, child_thread_id, status);
            INSERT INTO thread_spawn_edges VALUES ('root','old','open'), ('old','live','open');
        """)
        for name in ("root", "old", "live"):
            state.execute("INSERT INTO threads VALUES (?,NULL,?,?,?,NULL,NULL,'model',0,0,0,NULL)",
                          (name, name, str(home / (name + ".jsonl")), name))
    with sqlite3.connect(home / "thread_history_1.sqlite") as history:
        history.executescript("""
            CREATE TABLE thread_turns(thread_id, turn_id, status, rollout_ordinal,
                rollout_byte_offset, rollout_end_byte_offset);
            INSERT INTO thread_turns VALUES ('root','r','inProgress',1,0,NULL),
                ('old','o','completed',1,0,NULL), ('live','l','inProgress',1,0,NULL);
        """)

    def emit(kind, **payload):
        with log.open("a") as stream:
            print(json.dumps({"type": kind, "payload": payload}), file=stream)

    def snapshot():
        return subprocess.check_output([sys.argv[1], "1", directory], text=True)

    emit("event_msg", type="task_started", turn_id="r")
    emit("response_item", type="function_call", name="request_user_input_async", call_id="a")
    initial = snapshot()
    assert "1 completed agents hidden" in initial and "Waiting" not in initial
    assert "  live | model | Working" in initial
    for name in ("wait_agent", "request_user_input"):
        emit("response_item", type="function_call", name=name, call_id=name)
        assert "Root agent | model | Waiting" in snapshot()
        emit("response_item", type="function_call_output", call_id=name)
        assert "Root agent | model | Working" in snapshot()
    emit("response_item", type="function_call", name="wait_agent", call_id="pending")
    emit("event_msg", type="task_complete", turn_id="r")
    final = snapshot()
    assert "2 completed agents hidden" in final and "Waiting" not in final
    assert "live | model | Working" in final
    print("Codex completion, nested activity, blocking waits and resumes passed.")
