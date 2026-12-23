#!/usr/bin/env python3
"""SCS #298, the menu half: the HUD and the PDA read the local farm from the engine, and a player
with no farm gets nothing of farm 1's.

Mutation battery: each mutant is a plausible wrong version of the fix; each must turn
SCS-298-local_farm_id_test.lua red, and the first failing row is printed so a kill is by a named
row. Every anchor must occur exactly once; the file is restored byte for byte after each run and
its sha256 is checked. An anchor is matched to the file's own line endings (CRLF in a Windows
working copy, LF elsewhere).

For speed each run executes only the bar, through a one-file copy of run-tests.mjs written next to
it for the run and deleted afterwards (the suite itself is not touched). The whole suite is run
once before the first mutant and once after the last.
Run from tools/test: python3 mutate_scs298_local_farm_id.py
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
BAR = "SCS-298-local_farm_id_test.lua"
NEIGHBOURS = [BAR]
ONE = os.path.join(HERE, ".run-one.mjs")
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")

MGR = os.path.join(ROOT, "src", "CropStressManager.lua")
PDA = os.path.join(ROOT, "src", "ui", "CsPDAScreen.lua")
HUD = os.path.join(ROOT, "src", "HUDOverlay.lua")

G_MISSION = '    if mission == nil or type(mission.getFarmId) ~= "function" then return nil end'
G_ASK = "    local farmId = mission:getFarmId()"
GUARD = '    if type(farmId) ~= "number" or farmId <= 0 then return nil end'
G_CHECK = G_ASK + "\n" + GUARD   # the guard also occurs once elsewhere in the file, so the line above leads
G_NIL_OWNS = "    if farmId == nil then return false end"
P_LIST = "include = fl ~= nil and mgr.isFarmlandOwnedByFarm(fl.id, localFarmId)"
P_LOCAL = "local localFarmId = self.showOwnedOnly and mgr.getLocalFarmId() or nil"
P_COUNT = "mgr.isFarmlandOwnedByFarm(field.farmland.id, localFarmId)"
P_STATS = "    local localFarmId = mgr.getLocalFarmId()"
H_LOCAL = "    local localFarmId = getLocalFarmId()"

# (id, what it does, file, needle, replacement)
MUTANTS = [
    ("M1", "the spectator farm 0 counts as a farm", MGR, G_CHECK,
     G_ASK + "\n" + '    if type(farmId) ~= "number" or farmId < 0 then return nil end'),
    ("M2", "any answer passes unless it is nil or 0", MGR, G_CHECK,
     G_ASK + "\n" + "    if farmId == nil or farmId == 0 then return nil end"),
    ("M3", "no farm answers farm 1", MGR, G_CHECK,
     G_ASK + "\n" + '    if type(farmId) ~= "number" or farmId <= 0 then return 1 end'),
    ("M4", "no mission or no getFarmId answers farm 1", MGR, G_MISSION,
     '    if mission == nil or type(mission.getFarmId) ~= "function" then return 1 end'),
    ("M5", "g_currentMission.player is asked first", MGR, G_ASK,
     "    local farmId = (mission.player ~= nil and mission.player.farmId) or mission:getFarmId()"),
    ("M6", "the user's farm is asked first", MGR, G_ASK,
     "    local farmId = (mission.userManager ~= nil and mission.userManager:getUserByUserId(mission.playerUserId).farmId) or mission:getFarmId()"),
    ("M7", "a nil farm owns farmland the table does not hold", MGR, G_NIL_OWNS, "    local _ = farmId"),
    ("M8", "the PDA count compares the field's ownerFarmId again", PDA, P_COUNT,
     "field.farmland.ownerFarmId == localFarmId"),
    ("M9", "the PDA count ignores the owner", PDA, P_COUNT, "true"),
    ("M10", "the PDA list ignores the owner", PDA, P_LIST, "include = fl ~= nil"),
    ("M11", "the PDA list takes farm 1 for no farm", PDA, P_LOCAL,
     "local localFarmId = self.showOwnedOnly and (mgr.getLocalFarmId() or 1) or nil"),
    ("M12", "the PDA count takes farm 1 for no farm", PDA, P_STATS,
     "    local localFarmId = mgr.getLocalFarmId() or 1"),
    ("M13", "the HUD takes farm 1 for no farm", HUD, H_LOCAL,
     "    local localFarmId = getLocalFarmId() or 1"),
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
