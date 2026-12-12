#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""#282: partial watering raises the field moisture by the water applied. Does the bar catch the wrong fixes?

Each mutant is a plausible wrong version of the fix, and each must send
SCS-282-field_background_entry_test.lua RED:

  M1  the background is not stepped by the hourly step              ground with no cell stays dry or wet while the cells move
  M2  a new cell starts from the mean of the cells again            the bug itself
  M3  no area weights (the field value is the cell mean)            the bug itself
  M4  water past the cell cap goes to mapPending again              the soil never gets it
  M5  an old save seeds the background with 0                       dry ground on load
  M6  a field-wide set does not move the background                 the strip stops being 43 mm wetter
  M7  a client reads its own cells                                  step 10
  M8  the own file does not write the background                    save surface 1
  M9  the ledger row does not carry the background                  save surface 2
  M10 the loader does not install the saved background              both surfaces
  M11 the daily spread includes the background                      the strip's water leaks to the rest
  M12 ground with no cell reads the field value                     step 3
  M13 a new cell starts from the field value                        the strip raises the cells above the ground
  M14 no guard for cells that fill the field                        division by zero at area 0
  M15 cells counted as cellSize, not cellSize squared               wrong weights
  M16 cap water not divided by the background area                  too much water at the cap
  M17 the area factor of areaHa is 1000, not 10000                  wrong weights
  M18 the first cell does not fix the background                    the background follows the field value
  M19 a set measures its change from the cell mean                  the field value misses the value that was set
  M20 the area is never read from the fields                        no weights at all
  M21 a saved background is not clamped and an old save with a saved value uses the cell mean
                                                                    the saved value is not the background
  M23 a client write overwrites the synced field value               the client drifts from the server
  M22 the background of a row with cells is taken as 0 when absent  a record with no stored background reads 0

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs282_field_background.py   (--list prints the ids; --only M1,M3 runs some)
"""
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
BAR = 'SCS-282-field_background_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SMS": os.path.join(ROOT, *['src', 'SoilMoistureSystem.lua']),
    "SLH": os.path.join(ROOT, *['src', 'SaveLoadHandler.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the background is not stepped by the hourly step', 'SMS',
     [('            data.background = math.max(0.0, math.min(1.0, bg + net))\n', '            data.background = bg\n', 1)]),
    ('M2', 'a new cell starts from the mean of the cells again', 'SMS',
     [('    if d == nil then return nil end\n    return self:_background(d)\nend', '    if d == nil then return nil end\n    if (d.cellCount or 0) > 0 then return d.cellSum / d.cellCount end\n    return self:_background(d)\nend', 1)]),
    ('M3', 'no area weights (the field value is the cell mean)', 'SMS',
     [('    if area == nil then return cellMean end\n', '    do return cellMean end\n', 1)]),
    ('M4', 'water past the cell cap goes to mapPending again', 'SMS',
     [('            if self:_waterToBackground(d, gain) then\n', '            if false then\n', 1)]),
    ('M5', 'an old save seeds the background with 0', 'SLH',
     [('                        d.background = rec.value\n', '                        d.background = 0\n', 1)]),
    ('M6', 'a field-wide set does not move the background', 'SMS',
     [('        d.background = math.max(0.0, math.min(1.0, self:_background(d) + delta))\n', '        d.background = self:_background(d)\n', 1)]),
    ('M7', 'a client reads its own cells', 'SMS',
     [('    if self:_isRemoteClient() and type(d.moisture) == "number" then\n', '    if false then\n', 1)]),
    ('M8', 'the own file does not write the background', 'SLH',
     [('                        if type(bg) == "number" then setFloat(key .. "#background", bg) end\n', '', 1)]),
    ('M9', 'the ledger row does not carry the background', 'SLH',
     [('                    entry.background = soilSystem:_background(data)\n', '                    entry.background = nil\n', 1)]),
    ('M10', 'the loader does not install the saved background', 'SLH',
     [('                if type(f.background) == "number" and (d.cellCount or 0) > 0 then\n', '                if false then\n', 1)]),
    ('M11', 'the daily spread includes the background', 'SMS',
     [('            if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end\n        end\n    end\n    self._lastSettledDay', '            d.background = d.cellSum / d.cellCount\n            if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end\n        end\n    end\n    self._lastSettledDay', 1)]),
    ('M12', 'ground with no cell reads the field value', 'SMS',
     [('        if not self:_isRemoteClient() and (d.cellCount or 0) > 0 then\n            local bg = self:_background(d)\n', '        if false then\n            local bg = self:_background(d)\n', 1)]),
    ('M13', 'a new cell starts from the field value', 'SMS',
     [('    if d == nil then return nil end\n    return self:_background(d)\nend', '    if d == nil then return nil end\n    if type(d.moisture) == "number" then return d.moisture end\n    return self:_background(d)\nend', 1)]),
    ('M14', 'cells that fill the field still go through the weights', 'SMS',
     [('    if cellsArea >= area then return cellMean end\n', '', 1)]),
    ('M15', 'cells counted as cellSize, not cellSize squared', 'SMS',
     [('    local cellsArea = n * cs * cs\n', '    local cellsArea = n * cs\n', 1)]),
    ('M16', 'cap water not divided by the background area', 'SMS',
     [('bg + gain * cellArea / bgArea', 'bg + gain', 1)]),
    ('M17', 'the area factor of areaHa is 1000, not 10000', 'SMS',
     [('rec.areaM2 = ha * 10000', 'rec.areaM2 = ha * 1000', 1)]),
    ('M18', 'the first cell does not fix the background', 'SMS',
     [('        if type(d.moisture) == "number" then d.background = d.moisture end\n    elseif', '    elseif', 1)]),
    ('M19', 'a set measures its change from the cell mean', 'SMS',
     [('        local current = self:_zoneAggregate(d) or newValue\n', '        local current = d.cellSum / d.cellCount\n', 1)]),
    ('M20', 'the area is never read from the fields', 'SMS',
     [('        if rec ~= nil then rec.areaM2 = ha * 10000 end\n', '', 1)]),
    ('M21', 'an old save with a saved value uses the cell mean', 'SLH',
     [('                    if rec ~= nil and rec.kind == "SAVED" then\n', '                    if false then\n', 1)]),
    ('M23', 'a client write overwrites the synced field value', 'SMS',
     [('    if not self:_isRemoteClient() then d.moisture = self:_zoneAggregate(d) end\n    -- ZONE positional water', '    d.moisture = self:_zoneAggregate(d)\n    -- ZONE positional water', 1)]),
    ('M22', 'a record with cells and no stored background reads 0', 'SMS',
     [('        if type(d.moisture) == "number" then return d.moisture end\n        return d.cellSum / n\n', '        return 0\n', 1)]),
]


def read(path):
    with io.open(path, "r", encoding="utf-8", newline="") as fh:
        return fh.read()


def write(path, s):
    with io.open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(s)


def digest(path):
    return hashlib.sha256(read(path).encode("utf-8")).hexdigest()[:12]


def run_bar():
    """(passed, failed, crashed, tail). A Lua error on the bar line is a crash."""
    proc = subprocess.run(["node", "run-tests.mjs"] + SELECT, cwd=HERE, capture_output=True, text=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", (proc.stdout or "") + (proc.stderr or ""))
    m = BAR_RE.search(out)
    if not m:
        return None, None, False, out.strip()[-600:]
    crashed = "error" in m.group(1).lower()
    return int(m.group(2)), int(m.group(3)), crashed, m.group(0)


def apply(src, edits):
    for needle, repl, count in edits:
        n = src.count(needle)
        if n != count:
            crlf = needle.replace("\n", "\r\n")
            if src.count(crlf) != count:
                return None, "needle found %d time(s), expected %d: %r" % (n, count, needle[:60])
            needle, repl = crlf, repl.replace("\n", "\r\n")
        src = src.replace(needle, repl, count)
    return src, ""


def main(argv):
    if "--list" in argv:
        print(" ".join(m[0] for m in MUTATIONS))
        return 0
    only = None
    if "--only" in argv:
        only = set(argv[argv.index("--only") + 1].split(","))
        unknown = only - {m[0] for m in MUTATIONS}
        if unknown:
            print("ABORT: unknown mutant id(s): %s" % ", ".join(sorted(unknown)))
            return 1
    files = sorted(set(FILES.values()))
    stale = [f + ".bak" for f in files if os.path.exists(f + ".bak")]
    if stale:
        print("ABORT: a stale backup exists (an earlier run was killed mid-mutant): %s\n"
              "Restore the source from it (or from git) and delete it first." % ", ".join(stale))
        return 1
    base = {f: digest(f) for f in files}
    p, f, crashed, tail = run_bar()
    if p is None or crashed or f != 0 or p == 0:
        print("ABORT: the bar is not green before mutating.\n" + tail)
        return 1
    print("baseline        : %d passed, %d failed\n" % (p, f))

    killed, survived, unapplied = 0, [], []
    for mid, name, key, edits in MUTATIONS:
        if only is not None and mid not in only:
            continue
        label = "%s %s" % (mid, name)
        path = FILES[key]
        base_src = read(path)
        mutated, why = apply(base_src, edits)
        if mutated is None or mutated == base_src:
            unapplied.append(label)
            print("  %-48s MUTATION DID NOT APPLY (%s)" % (label, why or "no change"))
            continue
        shutil.copyfile(path, path + ".bak")
        try:
            write(path, mutated)
            mp, mf, mcrash, mtail = run_bar()
        finally:
            shutil.copyfile(path + ".bak", path)
            os.remove(path + ".bak")
        if mf is None:
            print("  %-48s DID NOT RUN\n%s" % (label, mtail))
            survived.append(label)
        elif mcrash:
            killed += 1
            print("  %-48s KILLED (the bar crashed: %s)" % (label, mtail))
        elif mf > 0:
            killed += 1
            print("  %-48s KILLED (%d red)" % (label, mf))
        else:
            survived.append(label)
            print("  %-48s SURVIVED" % label)

    if any(digest(f) != base[f] for f in files):
        print("\nRESULT: restore FAILED, a file is not byte-identical.")
        return 1
    p2, f2, c2, _ = run_bar()
    print("\nafter restore   : %d passed, %d failed (sources byte-identical)" % (p2, f2))
    if c2 or f2 != 0 or p2 != p:
        print("RESULT: the bar is not green again after restore.")
        return 1
    if unapplied or survived:
        print("RESULT: %d killed, %d SURVIVED, %d unapplied.%s%s" % (
            killed, len(survived), len(unapplied),
            (" Survived: " + "; ".join(survived) + ".") if survived else "",
            (" Not applied (a red result would be unattributable): " + "; ".join(unapplied) + ".") if unapplied else ""))
        return 1
    print("RESULT: %d killed, 0 survived, 0 unapplied." % killed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
