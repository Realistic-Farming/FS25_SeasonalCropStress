#!/usr/bin/env python3
"""SCS-299 (second item): does the bar catch plausible wrong versions of the schedule dialog change?

Each mutant is a wrong version of one of src/IrrigationManager.lua, src/CropStressManager.lua or
gui/IrrigationScheduleDialog.lua and must turn SCS-299-schedule_dialog_copy_test.lua RED with a named
FAIL row (a Lua error alone does not count). Every edit asserts it applies exactly once; the file is
restored and proved by sha256. Anchors are written with "\\n"; in a CRLF file they are matched as "\\r\\n".

The runner runs the one bar through a copy of tools/test/run-tests.mjs that takes a list of test file
names (SELFILE); the copy is built here and removed after.

Run (from the repo root):  python3 tools/test/mutate_scs299_schedule_dialog_copy.py [id ...]
"""
import hashlib, os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
BAR = "SCS-299-schedule_dialog_copy_test.lua"
IM = "src/IrrigationManager.lua"
CM = "src/CropStressManager.lua"
DG = "gui/IrrigationScheduleDialog.lua"

MUTANTS = [
 ("M1", CM, "the key falls back to the first system of ANY farm (the bug)",
  [("            if IrrigationManager.isOwnedByFarm(system, localFarm) then\n                local a, b = tonumber(id)", "            if true then\n                local a, b = tonumber(id)", 1)]),
 ("M2", CM, "an id of another farm's system is opened",
  [("        if IrrigationManager.isOwnedByFarm(asked, localFarm) then firstId = systemId end\n", "        firstId = systemId\n", 1)]),
 ("M3", IM, "any owned system counts as the local farm's",
  [("    return owner ~= nil and owner == farmId\n", "    return owner ~= nil\n", 1)]),
 ("M4", IM, "the owner kept at registration counts, not the live owner",
  [("    local owner = IrrigationManager.liveOwnerOf(system.placeable, system.ownerFarmId)\n    return owner ~= nil and owner == farmId\n",
    "    local owner = system.ownerFarmId\n    return owner ~= nil and owner == farmId\n", 1)]),
 ("M5", CM, "the key opens the highest id, not the lowest",
  [("(a ~= nil and b ~= nil and a < b)", "(a ~= nil and b ~= nil and a > b)", 1)]),
 ("M6", DG, "the draft is the live row, not a copy",
  [("    self.draft = { startHour = s.startHour, endHour = s.endHour, activeDays = days }\n", "    self.draft = s\n", 1)]),
 ("M7", DG, "a day press also writes the live row",
  [("    self.draft.activeDays[idx] = self.daySelected[idx]\n",
    "    self.draft.activeDays[idx] = self.daySelected[idx]\n    local live = self:getCurrentSystem()\n    if live ~= nil then live.schedule.activeDays[idx] = self.daySelected[idx] end\n", 1)]),
 ("M8", DG, "an hour press also writes the live row",
  [("        self.draft.startHour = next\n", "        self.draft.startHour = next\n        self:getCurrentSystem().schedule.startHour = next\n", 1)]),
 ("M9", DG, "closing keeps the unsaved draft",
  [("    self.draft = nil   -- an unsaved edit is dropped\n", "", 1)]),
 ("M10", DG, "setting another system keeps the old draft",
  [("    self.systemId = systemId\n    self.draft = nil\n", "    self.systemId = systemId\n", 1)]),
 ("M11", DG, "Save sends the live row, not the draft",
  [("            self.draft.startHour,\n            self.draft.endHour,\n            self.draft.activeDays)\n",
    "            system.schedule.startHour,\n            system.schedule.endHour,\n            system.schedule.activeDays)\n", 1)]),
 ("M12", DG, "the dialog opens another farm's system",
  [("    if system == nil or not IrrigationManager.isOwnedByFarm(system, localFarm) then\n", "    if system == nil then\n", 1)]),
 ("M13", DG, "the start hour can reach the end hour",
  [("    if next ~= self.draft.endHour then\n", "    if true then\n", 1)]),
 ("M14", DG, "the start hour does not wrap at midnight",
  [("local next = (self.draft.startHour + 1) % 24\n", "local next = (self.draft.startHour + 1)\n", 1)]),
 ("M15", DG, "the draft shares the live day table",
  [("activeDays = days }\n", "activeDays = s.activeDays or days }\n", 1)]),
]

def sha(b): return hashlib.sha256(b).hexdigest()

tt = os.path.join(ROOT, "tools", "test")
runner = os.path.join(tt, ".run-one.mjs")
made_runner = False
if not os.path.exists(runner):
    s = open(os.path.join(tt, "run-tests.mjs"), "rb").read().decode("utf-8")
    pat = re.compile(r'const (\w+) = readdirSync\(LUA_DIR\)\.filter\(\(f\) => f\.endsWith\("_test\.lua"\)\)\.sort\(\);')
    found = pat.findall(s)
    assert len(found) == 1, found
    name = found[0]
    old = 'const ' + name + ' = readdirSync(LUA_DIR).filter((f) => f.endsWith("_test.lua")).sort();'
    new = ('const SELSET = process.env.SELFILE ? new Set(readFileSync(process.env.SELFILE, "utf8").split(String.fromCharCode(10)).map((x) => x.trim()).filter(Boolean)) : null;\n'
           'const ' + name + ' = readdirSync(LUA_DIR).filter((f) => f.endsWith("_test.lua") && (SELSET === null || SELSET.has(f))).sort();')
    open(runner, "wb").write(s.replace(old, new).encode("utf-8"))
    made_runner = True
fd, selfile = tempfile.mkstemp(suffix=".txt")
os.write(fd, (BAR + "\n").encode("utf-8")); os.close(fd)

def run():
    env = dict(os.environ, SELFILE=selfile)
    r = subprocess.run(["node", ".run-one.mjs"], cwd=tt, capture_output=True, text=True,
                       encoding="utf-8", errors="replace", env=env)
    out = (r.stdout + r.stderr).splitlines()
    named = [l.strip() for l in out if l.strip().startswith("FAIL ") and not l.strip().startswith("FAIL -")
             and "[group crashed" not in l]
    return r.returncode, named

only = sys.argv[1:]
killed = survived = bad = 0
try:
    rc, _ = run()
    assert rc == 0, "baseline is not green"
    for mid, rel, why, edits in MUTANTS:
        if only and mid not in only:
            continue
        path = os.path.join(ROOT, rel)
        orig = open(path, "rb").read()
        crlf = b"\r\n" in orig
        enc = lambda x: (x.replace("\n", "\r\n") if crlf else x).encode("utf-8")
        data = orig
        for x, y, n in edits:
            xb, yb = enc(x), enc(y)
            assert data.count(xb) == n, (mid, "anchor count", data.count(xb))
            data = data.replace(xb, yb)
        assert data != orig, (mid, "no change")
        open(path, "wb").write(data)
        try:
            rc, named = run()
        finally:
            open(path, "wb").write(orig)
        assert sha(open(path, "rb").read()) == sha(orig), "restore hash"
        if rc != 0 and named:
            killed += 1; print("KILLED   %-4s %s | %s" % (mid, why, named[0][:110]))
        elif rc != 0:
            bad += 1; print("CRASHED  %-4s %s (no named row failed)" % (mid, why))
        else:
            survived += 1; print("SURVIVED %-4s %s" % (mid, why))
finally:
    os.remove(selfile)
    if made_runner: os.remove(runner)
ran = len(only) if only else len(MUTANTS)
print("%d killed, %d survived, %d without a named row, of %d run" % (killed, survived, bad, ran))
sys.exit(0 if killed == ran else 1)
