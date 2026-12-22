#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Part D (#276): a multiplayer client shows the drought Warning: does the bar catch the wrong fixes?

13 mutants, each a plausible wrong version, and each must send SCS-water-D-client_warning_entry_test.lua RED:

  C1  join/hourly event writes false                       H1, J1 red
  C2  flag read before De (read order differs)             stream and H rows red
  C3  join/hourly apply drops the flag                     H1, J1 red
  C4  changed-fields event ignores a flag flip             H3 red
  C5  changed-fields apply drops the flag                  H3 red
  C6  changed-fields event writes false                    H3 red
  C7  bridge sends 0 for every field                       B1 red
  C8  bridge apply drops the flag                          B1 red
  C9  bridge reader still stops after four blocks          B7 red
  C10  client ignores the flag (the head before the fix)   every client row red
  C11  a stored flag overrides the host's own hour         R6 red
  C12  short when uptake only meets demand                 H0 red
  C13  the no-demand guard dropped                  R4 or R3 red
  C14  no rounding tolerance (the head before)                R8 red
  C15  a tolerance that swallows a real shortfall             R1 red

The wrong builds of the short-of-water flag on both network paths and the join.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs_water_d_client.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-water-D-client_warning_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "CSM": os.path.join(ROOT, *['src', 'CropStressModifier.lua']),
    "WB": os.path.join(ROOT, *['src', 'WaterBalance.lua']),
    "INIT": os.path.join(ROOT, *['src', 'events', 'CropStressMoistureInitEvent.lua']),
    "FW": os.path.join(ROOT, *['src', 'events', 'CropStressFieldWaterEvent.lua']),
    "NS": os.path.join(ROOT, *['src', 'integrations', 'CropStressNetworkSyncBridge.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('C1', 'join/hourly event writes false', 'INIT',
     [('streamWriteBool(streamId, WaterBalance.isShort(entry.lastTp, entry.lastTa))', 'streamWriteBool(streamId, false)', 1)]),
    ('C2', 'flag read before De (read order differs)', 'INIT',
     [('        local de       = fromWire(streamReadFloat32(streamId))\n        local short    = streamReadBool(streamId)\n', '        local short    = streamReadBool(streamId)\n        local de       = fromWire(streamReadFloat32(streamId))\n', 1)]),
    ('C3', 'join/hourly apply drops the flag', 'INIT',
     [("    target.waterShort  = row.waterShort == true   -- #276: the client's Warning reads it\n", '', 1)]),
    ('C4', 'changed-fields event ignores a flag flip', 'FW',
     [('\n               or now.waterShort ~= last.waterShort then', ' then', 1)]),
    ('C5', 'changed-fields apply drops the flag', 'FW',
     [('            target.waterShort  = row.waterShort == true\n', '', 1)]),
    ('C6', 'changed-fields event writes false', 'FW',
     [('streamWriteBool(streamId, row.waterShort == true)', 'streamWriteBool(streamId, false)', 1)]),
    ('C7', 'bridge sends 0 for every field', 'NS',
     [('and 1 or 0\n        end\n    end\n    if heatStress', 'and 0 or 0\n        end\n    end\n    if heatStress', 1)]),
    ('C8', 'bridge apply drops the flag', 'NS',
     [('                target.waterShort  = row.waterShort == true\n', '', 1)]),
    ('C9', 'bridge reader still stops after four blocks', 'NS',
     [('    for _ = 1, 5 do', '    for _ = 1, 4 do', 1)]),
    ('C10', 'client ignores the flag (the head before the fix)', 'CSM',
     [('    if data.lastTp == nil then return data.waterShort == true end\n', '', 1)]),
    ('C11', "a stored flag overrides the host's own hour", 'CSM',
     [('    if data.lastTp == nil then return data.waterShort == true end\n', '    if data.waterShort ~= nil or data.lastTp == nil then return data.waterShort == true end\n', 1)]),
    ('C12', 'short when uptake only meets demand', 'WB',
     [('tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE', 'tp > 0 and tp - ta >= 0', 1)]),
    ('C13', 'the no-demand guard dropped', 'WB',
     [('tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE', 'tp - ta >= 0', 1)]),
    ('C14', 'no rounding tolerance (the head before)', 'WB',
     [('tp > 0 and tp - ta > tp * WaterBalance.SHORT_TOLERANCE', 'tp > 0 and tp - ta > 0', 1)]),
    ('C15', 'a tolerance that swallows a real shortfall', 'WB',
     [('WaterBalance.SHORT_TOLERANCE = 1e-9', 'WaterBalance.SHORT_TOLERANCE = 0.01', 1)]),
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
