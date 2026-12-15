#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Irrigation dialog: each Performance figure is named one time: does the bar catch the wrong fixes?

15 mutants, each a plausible wrong version, and each must send irrigation-performance-labels.mjs RED:

  M1  the flow rate label cell kept                 N: flow rate named twice in 26 languages
  M2  the efficiency label cell kept                N: efficiency named twice
  M3  the cost label cell kept                      N: cost named twice
  M4  label removed, flow rate cell left at 190 px  C: a blank column before the value
  M5  cost cell not widened (profile 190 px)        F: the longest cost text does not fit
  M6  efficiency cell 380 px wide                   L: runs past the 760 px row
  M7  flow rate cell 400 px wide                    L: overlaps the efficiency cell
  M8  flow rate and efficiency columns swapped      C: each figure in its own column
  M9  the flow rate cell lost its id in the move    V: the cell keeps its placeholder
  M10  the code writes the label key (no value)     V: the value is missing
  M11  the cost cell gets the efficiency text       N and V: cost not shown
  M12  the wear row is no longer hidden             W: the wear row shows a reading the system does not keep
  M13  efficiency as a fraction (no x100)           V: 0 shown, not 80
  M14  flow rate cell moved down 10 px in its row   C: y 0 in the row
  M15  cost cell 30 px high                        C: grows into the next row

The bar is the node check irrigation-performance-labels.mjs (it reads the dialog XML and
the 26 translation files, which the runner's Lua cannot read), so run_bar runs it in
place of run-tests.mjs. M1 to M3 keep a label cell (the bug). M4 to M8 move or size a
value cell wrong. M9 to M13 are wrong dialog code. M14 and M15 put a cell out of its row. Not run: the flow rate cell at the
profile width (190 px): the longest flow text estimate (186 px) fits, so the bar cannot
tell it apart; the widened cell is kept for the same margin as the cost cell.

Selection: node irrigation-performance-labels.mjs (the bar; the Lua suite does not read the XML). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs_irrigation_labels.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'irrigation-performance-labels.mjs'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "XML": os.path.join(ROOT, *['gui', 'IrrigationScheduleDialog.xml']),
    "LUA": os.path.join(ROOT, *['gui', 'IrrigationScheduleDialog.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the flow rate label cell kept', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowLabel" position="0px 0px" text="$l10n_cs_irr_flow_rate" />\n                <Text profile="csRowValue" id="flowRate"    position="190px 0px" text="---" />', 1)]),
    ('M2', 'the efficiency label cell kept', 'XML',
     [('<Text profile="csRowValue" id="efficiency"  position="390px 0px" size="370px 22px" text="---" />', '<Text profile="csRowLabel" position="390px 0px" text="$l10n_cs_irr_efficiency" />\n                <Text profile="csRowValue" id="efficiency"  position="580px 0px" text="---" />', 1)]),
    ('M3', 'the cost label cell kept', 'XML',
     [('<Text profile="csRowValue" id="cost"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowLabel" position="0px 0px" text="$l10n_cs_irr_cost" />\n                <Text profile="csRowValue" id="cost"    position="190px 0px" text="---" />', 1)]),
    ('M4', 'label removed, flow rate cell left at 190 px', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="flowRate"    position="190px 0px" text="---" />', 1)]),
    ('M5', 'cost cell not widened (profile 190 px)', 'XML',
     [('<Text profile="csRowValue" id="cost"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="cost"    position="0px 0px"   text="---" />', 1)]),
    ('M6', 'efficiency cell 380 px wide', 'XML',
     [('<Text profile="csRowValue" id="efficiency"  position="390px 0px" size="370px 22px" text="---" />', '<Text profile="csRowValue" id="efficiency"  position="390px 0px" size="380px 22px" text="---" />', 1)]),
    ('M7', 'flow rate cell 400 px wide', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="400px 22px" text="---" />', 1)]),
    ('M8', 'flow rate and efficiency columns swapped', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="flowRate"    position="390px 0px" size="370px 22px" text="---" />', 1), ('<Text profile="csRowValue" id="efficiency"  position="390px 0px" size="370px 22px" text="---" />', '<Text profile="csRowValue" id="efficiency"  position="0px 0px"   size="380px 22px" text="---" />', 1)]),
    ('M9', 'the flow rate cell lost its id in the move', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue"    position="0px 0px"   size="380px 22px" text="---" />', 1)]),
    ('M10', 'the code writes the label key (no value)', 'LUA',
     [('self.flowRate:setText(t("cs_irr_flow_rate_value",   effectiveRate))', 'self.flowRate:setText(t("cs_irr_flow_rate"))', 1)]),
    ('M11', 'the cost cell gets the efficiency text', 'LUA',
     [('self.cost:setText(t("cs_irr_cost_value",             costPerHour))', 'self.cost:setText(t("cs_irr_efficiency_value", costPerHour))', 1)]),
    ('M12', 'the wear row is no longer hidden', 'LUA',
     [('if self.wearLabel ~= nil and self.wearLabel.setVisible ~= nil then self.wearLabel:setVisible(false) end', '', 1)]),
    ('M13', 'efficiency as a fraction (no x100)', 'LUA',
     [('local efficiency    = math.floor(pressure * 100)', 'local efficiency    = math.floor(pressure)', 1)]),
    ('M14', 'flow rate cell moved down 10 px in its row', 'XML',
     [('<Text profile="csRowValue" id="flowRate"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="flowRate"    position="0px -10px"   size="380px 22px" text="---" />', 1)]),
    ('M15', 'cost cell 30 px high', 'XML',
     [('<Text profile="csRowValue" id="cost"    position="0px 0px"   size="380px 22px" text="---" />', '<Text profile="csRowValue" id="cost"    position="0px 0px"   size="380px 30px" text="---" />', 1)]),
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
    proc = subprocess.run(["node", BAR] + SELECT, cwd=HERE, capture_output=True, text=True)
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
