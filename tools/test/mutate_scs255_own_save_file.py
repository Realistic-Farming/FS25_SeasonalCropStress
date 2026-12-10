#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SCS #255: the field data goes to the mod's own save file, and the StateLedger path is unchanged: does the bar catch the wrong fixes?

20 mutants, each a plausible wrong version, and each must send SCS-255-own_save_file_test.lua RED:

  M1  the save hook writes no own file                the #255 bug: nothing saved without the ledger
  M2  the load does not read the own file             the #255 bug: nothing loaded without the ledger
  M3  the own file is read under the career root      nothing comes back from the own file
  M4  the own file is written under the career root   the keys are not under <cropStress>
  M5  a client writes the own file                    the server-only save guard is gone
  M6  a client reads the own file                     the server-only load guard is gone
  M7  the career path is read after the own file too  a career copy overrides the own file
  M8  the career path is never read                   an engine that passes a career XML loses it
  M9  the own file replaces the ledger copy           the StateLedger path changes
  M10  a failed save reports success                  saveOwnFile answers true for a file not written
  M11  the save handle is not deleted                 one XML handle leaks at each save
  M12  no missionInfo fallback                        a hook call without missionInfo writes nothing
  M13  the career XML is not written when passed      an engine that passes a career XML gets nothing
  M14  a broken own file is not caught                the load stops with an error
  M17  the load handle is not deleted                 one XML handle leaks at each load
  M16  a new career reads the own file                another career's file in a reused slot folder is loaded
  M15  a broken own file counts as loaded             the career path is not tried
  M18  the bridge says careerSavegame.xml (absent)    the log names a file that gets no data
  M19  the bridge says careerSavegame.xml (registered) the log names a file that gets no data
  M20  the bridge says careerSavegame.xml (refused)   the log names a file that gets no data

M1 and M2 bring the #255 bug back (no own file written, or none read). M3 and M4 put the
own file under the wrong root. M5 and M6 remove the server-only guards; M16 removes the
new-career guard. M7 and M8 break the order of the own file and the career XML path. M9
makes the own file replace the ledger copy, which would change the StateLedger path. M10
to M15 and M17 attack the write and read edges: a failed save, the file handle, the
missionInfo fallback, the career copy, a broken own file. M18 to M20 put the old text
back in the 3 StateLedger bridge log lines, one at a time. NOT RUN: main.lua passing
`self` to the manager (in the game `self` is g_currentMission.missionInfo, the same
object the manager falls back to, so a mutant there is equivalent); the fileExists check
in loadOwnFile (without it, XMLFile.load answers nil for a missing file, so the result
is the same, but the engine probably logs an error for the missing file).

Selection: run-tests.mjs (the whole suite). A stale .bak next to a source means an earlier run was
killed mid-mutant; the script refuses to start until it is restored by hand.

Every edit asserts it LANDED by exact occurrence count. Restore is proved by sha256.
A mutation that fails to apply aborts rather than reporting a survivor. A bar that
crashes (a Lua error) counts as red, and its line is printed.

Run from tools/test:  python3 mutate_scs255_own_save_file.py   (--list prints the ids; --only M1,M3 runs some)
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
BAR = 'SCS-255-own_save_file_test.lua'
SELECT = []
BAR_RE = re.compile(re.escape(BAR) + r"([^\n(]*)\((\d+) passed, (\d+) failed")
FILES = {
    "SLH": os.path.join(ROOT, *['src', 'SaveLoadHandler.lua']),
    "MGR": os.path.join(ROOT, *['src', 'CropStressManager.lua']),
    "BRG": os.path.join(ROOT, *['src', 'integrations', 'CropStressStateLedgerBridge.lua']),
}

# (id, what it does, file key, [(needle, replacement, exact count), ...])
MUTATIONS = [
    ('M1', 'the save hook writes no own file', 'MGR',
     [('    self.saveLoad:saveOwnFile(mi ~= nil and mi.savegameDirectory or nil)\n', '', 1)]),
    ('M2', 'the load does not read the own file', 'MGR',
     [('            ownLoaded = self.saveLoad:loadOwnFile(mi.savegameDirectory)\n', '            ownLoaded = false\n', 1)]),
    ('M3', 'the own file is read under the career root', 'SLH',
     [('pcall(self.loadFromXMLFile, self, xmlFile, SaveLoadHandler.OWN_ROOT)', 'pcall(self.loadFromXMLFile, self, xmlFile)', 1)]),
    ('M4', 'the own file is written under the career root', 'SLH',
     [('pcall(self.saveToXMLFile, self, xmlFile, SaveLoadHandler.OWN_ROOT, "OWN_FILE")', 'pcall(self.saveToXMLFile, self, xmlFile, nil, "OWN_FILE")', 1)]),
    ('M5', 'a client writes the own file', 'MGR',
     [('    if not self.isInitialized then return end\n    if g_server == nil then return end\n', '    if not self.isInitialized then return end\n', 1)]),
    ('M6', 'a client reads the own file', 'MGR',
     [('        if g_server ~= nil and mi ~= nil and mi.isValid ~= false then\n', '        if mi ~= nil and mi.isValid ~= false then\n', 1)]),
    ('M7', 'the career path is read after the own file too', 'MGR',
     [('        if not ownLoaded then\n            self.saveLoad:loadFromXMLFile()\n', '        if true then\n            self.saveLoad:loadFromXMLFile()\n', 1)]),
    ('M8', 'the career path is never read', 'MGR',
     [('        if not ownLoaded then\n            self.saveLoad:loadFromXMLFile()\n', '        if false then\n            self.saveLoad:loadFromXMLFile()\n', 1)]),
    ('M9', 'the own file replaces the ledger copy', 'MGR',
     [('        if CropStressStateLedgerBridge ~= nil and CropStressStateLedgerBridge.hasLedgerState() then\n', '        if not ownLoaded and CropStressStateLedgerBridge ~= nil and CropStressStateLedgerBridge.hasLedgerState() then\n', 1)]),
    ('M10', 'a failed save reports success', 'SLH',
     [('        saved = xmlFile:save() ~= false\n', '        xmlFile:save()\n        saved = true\n', 1)]),
    ('M11', 'the save handle is not deleted', 'SLH',
     [('    xmlFile:delete()\n    if saved then', '    if saved then', 1)]),
    ('M12', 'no missionInfo fallback', 'MGR',
     [('    if mi == nil and g_currentMission ~= nil then mi = g_currentMission.missionInfo end\n', '', 1)]),
    ('M13', 'the career XML is not written when passed', 'MGR',
     [('    if xmlFile ~= nil then\n        self.saveLoad:saveToXMLFile(xmlFile)\n    end\n', '', 1)]),
    ('M14', 'a broken own file is not caught', 'SLH',
     [('    local ok, err = pcall(self.loadFromXMLFile, self, xmlFile, SaveLoadHandler.OWN_ROOT)\n', '    local ok, err = true, self:loadFromXMLFile(xmlFile, SaveLoadHandler.OWN_ROOT)\n', 1)]),
    ('M17', 'the load handle is not deleted', 'SLH',
     [('    xmlFile:delete()\n    if not ok then', '    if not ok then', 1)]),
    ('M16', 'a new career reads the own file', 'MGR',
     [('        if g_server ~= nil and mi ~= nil and mi.isValid ~= false then\n', '        if g_server ~= nil and mi ~= nil then\n', 1)]),
    ('M15', 'a broken own file counts as loaded', 'SLH',
     [('        csLog("SaveLoadHandler: error while reading " .. path .. ": " .. tostring(err))\n        return false\n', '        csLog("SaveLoadHandler: error while reading " .. path .. ": " .. tostring(err))\n        return true\n', 1)]),
    ('M18', 'the bridge says careerSavegame.xml (absent)', 'BRG',
     [('the server saves crop-stress data to its own cropStressData.xml")', 'crop-stress data uses its own careerSavegame.xml")', 1)]),
    ('M19', 'the bridge says careerSavegame.xml (registered)', 'BRG',
     [("(the server also keeps cropStressData.xml as a safety copy)", "(careerSavegame.xml kept as safety copy)", 1)]),
    ('M20', 'the bridge says careerSavegame.xml (refused)', 'BRG',
     [("(the server saves to its own cropStressData.xml)", "(falling back to careerSavegame.xml)", 1)]),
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
