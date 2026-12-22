#!/usr/bin/env python3
"""SCS #298: the pivot and schedule events resolve the sender only through the engine.

Mutation battery: each mutant is a plausible wrong version of the fix; each must turn
SCS-298-event_sender_farm_test.lua red, and the first failing row is printed so a kill is by a
named row. Every anchor must occur exactly once; the file is restored byte for byte after each
run and its sha256 is checked. A multi-line anchor is written with plain line breaks and is
matched to the file's own line endings (CRLF in a Windows working copy, LF elsewhere).

For speed each run executes only the bar and the one older bench that drives the same events,
through a one-file copy of run-tests.mjs written next to it for the run and deleted afterwards
(the suite itself is not touched). The whole suite is run once before the first mutant and once
after the last.
Run from tools/test: python3 mutate_scs298_event_sender_farm.py
"""
import hashlib
import io
import os
import re
import subprocess
import sys

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
BAR = "SCS-298-event_sender_farm_test.lua"
NEIGHBOURS = [BAR, "scs191_events_run_from_readstream_test.lua"]
ONE = os.path.join(HERE, ".run-one.mjs")
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")

PIVOT = os.path.join(ROOT, "src", "events", "CropStressPivotRemoteEvent.lua")
SCHED = os.path.join(ROOT, "src", "events", "CropStressScheduleSyncEvent.lua")
PIVOT_LINE = "local farmId = senderIrr ~= nil and senderIrr:resolveRequesterFarmId(connection) or nil"
SCHED_LINE = "local farmId = irr:resolveRequesterFarmId(connection)"

# (id, what it does, file, needle, replacement)
MUTANTS = [
    ("M1", "pivot falls back to the manager's local farm", PIVOT, PIVOT_LINE,
     "local farmId = (senderIrr ~= nil and senderIrr:resolveRequesterFarmId(connection)) "
     "or (senderMgr ~= nil and senderMgr.getLocalFarmId ~= nil and senderMgr.getLocalFarmId()) or nil"),
    ("M2", "pivot falls back to the mission's player", PIVOT, PIVOT_LINE,
     "local farmId = (senderIrr ~= nil and senderIrr:resolveRequesterFarmId(connection)) "
     "or (g_currentMission.player ~= nil and g_currentMission.player.farmId) or nil"),
    ("M3", "pivot reads the connection's player first", PIVOT, PIVOT_LINE,
     "local farmId = (g_currentMission.getPlayerByConnection ~= nil and g_currentMission:getPlayerByConnection(connection) ~= nil "
     "and g_currentMission:getPlayerByConnection(connection).farmId) or "
     "(senderIrr ~= nil and senderIrr:resolveRequesterFarmId(connection)) or nil"),
    ("M4", "pivot asks the engine with no connection", PIVOT, PIVOT_LINE,
     "local farmId = senderIrr ~= nil and senderIrr:resolveRequesterFarmId(nil) or nil"),
    ("M5", "schedule falls back to the manager's local farm", SCHED, SCHED_LINE,
     "local farmId = irr:resolveRequesterFarmId(connection) or (g_cropStressManager ~= nil "
     "and g_cropStressManager.getLocalFarmId ~= nil and g_cropStressManager.getLocalFarmId()) or nil"),
    ("M6", "schedule falls back to the mission's player", SCHED, SCHED_LINE,
     "local farmId = irr:resolveRequesterFarmId(connection) or "
     "(g_currentMission.player ~= nil and g_currentMission.player.farmId) or nil"),
    ("M7", "schedule reads the connection's player first", SCHED, SCHED_LINE,
     "local farmId = (g_currentMission.getPlayerByConnection ~= nil and g_currentMission:getPlayerByConnection(connection) ~= nil "
     "and g_currentMission:getPlayerByConnection(connection).farmId) or irr:resolveRequesterFarmId(connection)"),
    ("M8", "schedule asks the engine with no connection", SCHED, SCHED_LINE,
     "local farmId = irr:resolveRequesterFarmId(nil)"),
    ("M9", "schedule no longer compares the owner", SCHED,
     'if farmId == nil or farmId == 0 or type(ownerId) ~= "number" or ownerId ~= farmId then',
     'if farmId == nil or farmId == 0 or type(ownerId) ~= "number" then'),
    ("M10", "pivot no longer compares the owner of a row", PIVOT,
     '                if ownerId == nil or ownerId ~= farmId then\n                    deny("ownership", "owner=%s farmId=%s systemId=%s action=%s",',
     '                if ownerId == nil then\n                    deny("ownership", "owner=%s farmId=%s systemId=%s action=%s",'),
    ("M11", "pivot lets a sender with no farm through", PIVOT, "    if farmId == nil or farmId == 0 then\n        deny(\"no farmId\"",
     "    if false then\n        deny(\"no farmId\""),
    ("M12", "schedule lets a sender with no farm through", SCHED,
     'if farmId == nil or farmId == 0 or type(ownerId) ~= "number" or ownerId ~= farmId then',
     'if type(ownerId) ~= "number" or (farmId ~= nil and ownerId ~= farmId) then'),
]


def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


def make_runner():
    src = read(os.path.join(HERE, "run-tests.mjs"))
    anchor = 'const testFiles = readdirSync(LUA_DIR).filter((f) => f.endsWith("_test.lua")).sort();'
    assert src.count(anchor) == 1, "runner anchor not found"
    write(ONE, src.replace(anchor, anchor.replace(
        ".sort()", '.filter((f) => !process.env.SEL || process.env.SEL.split(",").includes(f)).sort()')))


def run(whole):
    env = dict(os.environ)
    if not whole:
        env["SEL"] = ",".join(NEIGHBOURS)
    proc = subprocess.run(["node", "run-tests.mjs" if whole else ".run-one.mjs"], cwd=HERE, capture_output=True,
                          text=True, env=env)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    return proc.returncode, out


def bar_result(out):
    m = BAR_RE.search(out)
    if not m:
        return None, None, out.strip()[-300:]
    first = ""
    lines = out.splitlines()
    for i, l in enumerate(lines):
        if BAR in l:
            for nxt in lines[i + 1:i + 14]:
                if nxt.strip().startswith("FAIL"):
                    first = nxt.strip()
                    break
            break
    return int(m.group(2)), int(m.group(3)), first


def apply(src, needle, repl):
    eol = "\r\n" if "\r\n" in src else "\n"
    needle = needle.replace("\r\n", "\n").replace("\n", eol)
    repl = repl.replace("\r\n", "\n").replace("\n", eol)
    if src.count(needle) != 1:
        return None, "needle found %d time(s): %r" % (src.count(needle), needle[:60])
    return src.replace(needle, repl), ""


def main():
    rc, out = run(True)
    tail = [l for l in out.splitlines() if l.startswith(("PASS", "FAIL"))][-1:]
    print("whole suite before:", tail)
    assert rc == 0, "the whole suite is not green"
    make_runner()
    killed = survived = bad = 0
    try:
        rc, out = run(False)
        p, f, _ = bar_result(out)
        print("baseline (bar and neighbour): bar %s passed, %s failed" % (p, f))
        assert f == 0 and rc == 0, "baseline not green"
        for mid, what, path, needle, repl in MUTANTS:
            before = digest(path)
            src = read(path)
            new, why = apply(src, needle, repl)
            if new is None:
                print("%s ANCHOR %s" % (mid, why)); bad += 1; continue
            try:
                write(path, new)
                rc, out = run(False)
            finally:
                write(path, src)
            assert digest(path) == before, "restore failed for " + mid
            p, f, first = bar_result(out)
            if f is None:
                print("%s %-48s NO BAR LINE: %s" % (mid, what, first)); bad += 1
            elif f > 0:
                killed += 1
                print("%s %-48s KILLED (%d red) first red: %s" % (mid, what, f, first[:110]))
            else:
                survived += 1
                print("%s %-48s SURVIVED" % (mid, what))
    finally:
        if os.path.exists(ONE):
            os.remove(ONE)
    rc, out = run(True)
    tail = [l for l in out.splitlines() if l.startswith(("PASS", "FAIL"))][-1:]
    print("whole suite after:", tail)
    print("RESULT: %d killed, %d survived, %d bad anchor or crash, of %d" % (killed, survived, bad, len(MUTANTS)))
    return 1 if (survived or bad or rc != 0) else 0


if __name__ == "__main__":
    sys.exit(main())
