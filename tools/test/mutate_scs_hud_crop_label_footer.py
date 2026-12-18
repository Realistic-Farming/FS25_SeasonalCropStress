#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Crop Moisture list: whole crop names or "...", and a footer band under the rows: does the bar catch the wrong fixes?

15 mutants, each a plausible wrong version, and each must send SCS-HUD-crop_label_footer_entry_test.lua RED:

  M1  no footer band in calcPanelHeight                F1 to F7: the hint covers the last row
  M2  a band too small (0.004)                         F7: the edit hint reaches the last row
  M3  the band is not scaled                           F10: the layout no longer scales as one
  M4  the band replaces the two paddings               F: the hint covers the last row
  M5  the empty state keeps the old height             C4: the empty text falls into the footer band
  M6  the empty state moved up twice                   C4: the empty text leaves its row slot
  M7  the old byte cut put back                        L1, L5, L12, L15: names cut short and split
  M8  cut with no "..."                                L2, L6, L13
  M9  cut from the front                               L3: the label no longer starts with the field
  M10  no room kept for the stress mark                L8: label and mark run past the column
  M11  the column runs to the bar's end                L4, L8, L11: the label runs under the bar
  M12  the mark dropped from the draw                  L7: no " !"
  M13  the mark threshold moved to 0.5                 L7: stress 0.5 shows no mark
  M14  the cut ignores the scale (text size unscaled)  L16: at scale 1.6 the label is too wide
  M15  the band only while no field is selected        C0: the panel changes height on a select

M1 to M6 and M15 break the footer band, M7 to M14 break the label cut. M7 is the old
byte cut put back. Not run: "cut the stage first" is another design, not a text edit.

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs_hud_crop_label_footer.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-HUD-crop_label_footer_entry_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "HUD": os.path.join(ROOT, *['src', 'HUDOverlay.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'no footer band in calcPanelHeight', 'HUD',
     [('        + HUDOverlay.PADDING * 2 * s\n        + HUDOverlay.FOOTER_H * s\nend', '        + HUDOverlay.PADDING * 2 * s\nend', 1)]),
    ('M2', 'a band too small (0.004)', 'HUD',
     [('HUDOverlay.FOOTER_H          = 0.012\n', 'HUDOverlay.FOOTER_H          = 0.004\n', 1)]),
    ('M3', 'the band is not scaled', 'HUD',
     [('        + HUDOverlay.PADDING * 2 * s\n        + HUDOverlay.FOOTER_H * s\nend', '        + HUDOverlay.PADDING * 2 * s\n        + HUDOverlay.FOOTER_H\nend', 1)]),
    ('M4', 'the band replaces the two paddings', 'HUD',
     [('        + HUDOverlay.PADDING * 2 * s\n        + HUDOverlay.FOOTER_H * s\nend', '        + HUDOverlay.FOOTER_H * s\nend', 1)]),
    ('M5', 'the empty state keeps the old height', 'HUD',
     [('renderText(px + pad, py + pad + HUDOverlay.FOOTER_H * s + (rowH - HUDOverlay.TEXT_SIZE * s) * 0.5,', 'renderText(px + pad, py + pad + (rowH - HUDOverlay.TEXT_SIZE * s) * 0.5,', 1)]),
    ('M6', 'the empty state moved up twice', 'HUD',
     [('renderText(px + pad, py + pad + HUDOverlay.FOOTER_H * s + (rowH - HUDOverlay.TEXT_SIZE * s) * 0.5,', 'renderText(px + pad, py + pad + HUDOverlay.FOOTER_H * s * 2 + (rowH - HUDOverlay.TEXT_SIZE * s) * 0.5,', 1)]),
    ('M7', 'the old byte cut put back', 'HUD',
     [('    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "...")\n', '    local maxChars = math.max(4, math.floor((labelEndX - labelStartX) / (HUDOverlay.TEXT_SIZE * s * 0.53)))\n    if string.len(label) > maxChars then\n        label = string.sub(label, 1, maxChars)\n    end\n', 1)]),
    ('M8', 'cut with no "..."', 'HUD',
     [('    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "...")\n', '    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "")\n', 1)]),
    ('M9', 'cut from the front', 'HUD',
     [('    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "...")\n', '    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), true, "...")\n', 1)]),
    ('M10', 'no room kept for the stress mark', 'HUD',
     [('    local labelW = labelEndX - labelStartX - getTextWidth(textSize, stressStr)\n', '    local labelW = labelEndX - labelStartX\n', 1)]),
    ('M11', "the column runs to the bar's end", 'HUD',
     [('    local labelW = labelEndX - labelStartX - getTextWidth(textSize, stressStr)\n', '    local labelW = labelEndX + barW - labelStartX - getTextWidth(textSize, stressStr)\n', 1)]),
    ('M12', 'the mark dropped from the draw', 'HUD',
     [('    renderText(labelStartX, rowY + pad, textSize, label .. stressStr)\n', '    renderText(labelStartX, rowY + pad, textSize, label)\n', 1)]),
    ('M13', 'the mark threshold moved to 0.5', 'HUD',
     [('    local stressStr = (row.inStressWindow and stress * cap > CropStressModifier.LOSS_HUD_MARK) and " !" or ""\n', '    local stressStr = (row.inStressWindow and stress > 0.5) and " !" or ""\n', 1)]),
    ('M14', 'the cut ignores the scale (text size unscaled)', 'HUD',
     [('    label = Utils.limitTextToWidth(label, textSize, math.max(0, labelW), false, "...")\n', '    label = Utils.limitTextToWidth(label, HUDOverlay.TEXT_SIZE, math.max(0, labelW), false, "...")\n', 1)]),
    ('M15', 'the band only while no field is selected', 'HUD',
     [('        + HUDOverlay.PADDING * 2 * s\n        + HUDOverlay.FOOTER_H * s\nend', '        + HUDOverlay.PADDING * 2 * s\n        + (self.selectedFieldId == nil and HUDOverlay.FOOTER_H or 0) * s\nend', 1)]),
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
