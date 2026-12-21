#!/usr/bin/env python3
"""Behavioral SQL mirror for the iOS transcript keyset query."""
import sqlite3

db = sqlite3.connect(":memory:")
db.executescript("CREATE TABLE messages(id TEXT PRIMARY KEY, session_id TEXT NOT NULL, sort_order INTEGER NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, role TEXT NOT NULL); CREATE INDEX idx_transcript_cursor ON messages(session_id, sort_order, created_at, id);")
rows = [(f"m{i:03}", "s", i // 2, (i // 2) + (i % 2) * .25, (i // 2) + (i % 2) * .25, "user" if i % 2 == 0 else "assistant") for i in range(121)]
db.executemany("INSERT INTO messages VALUES(?,?,?,?,?,?)", rows)

def page(before, n):
    pred = "" if before is None else "AND (sort_order, created_at, id) < (SELECT sort_order,created_at,id FROM messages WHERE session_id=?1 AND id=?2)"
    args = ("s",) if before is None else ("s", before)
    got = db.execute(f"SELECT id, role FROM messages WHERE session_id=?1 {pred} ORDER BY sort_order DESC,created_at DESC,id DESC LIMIT 193", args).fetchall()
    result = []
    for row in got:
        result.append(row)
        if len(result) >= n and row[1] == "user": break
    return list(reversed(result))

newest=page(None,16)
assert newest[0][0] == "m104" and newest[-1][0] == "m120"
older=page(newest[0][0],16)
assert older[0][0] == "m088" and older[-1][0] == "m103"
assert set(r[0] for r in older).isdisjoint(r[0] for r in newest)
assert [r[0] for r in newest] == [f"m{i:03}" for i in range(104,121)]
assert [r[0] for r in older] == [f"m{i:03}" for i in range(88,104)]
# Equal sort_order ties are disambiguated by the exact created_at and id tuple.
all_ids=[r[0] for r in page(None,128)]
assert all_ids == [f"m{i:03}" for i in range(121)]
# Reordering, delete and body edit are detectable by the light stamp.
def stamp():
    return list(db.execute("SELECT id,sort_order,created_at,updated_at FROM messages WHERE session_id=? ORDER BY sort_order,created_at,id",("s",)))
s0=stamp(); db.execute("UPDATE messages SET updated_at=updated_at+1 WHERE id='m050'"); assert stamp()!=s0
s1=stamp(); db.execute("DELETE FROM messages WHERE id='m007'"); assert stamp()!=s1
print("PASS: composite cursor, timestamp/id ties, turn-aligned no-overlap pages, revisions and deletions")
