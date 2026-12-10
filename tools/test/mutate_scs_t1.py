# SeasonalCropStress SCS-T1 mutation battery: the crop-window resolver in
# src/CropStressModifier.lua and its two player-facing readers (src/HUDOverlay.lua,
# src/ui/CsRfPdaGuest.lua). Rows live in SCS-T1-crop_window_names_spec_test.lua and
# SCS-T1-crop_window_readers_entry_test.lua.
#
# KILLED* means killed only by a Lua error: a weak kill, treated as a failure. A
# "[group crashed]" FAIL line (the readers bar's group() wrapper catching an error)
# counts as a Lua error here, not as a named assertion.
#
# NOT RUN, and why:
#   - isInCriticalWindow's `growthState == nil` guard: with it removed the stage loop
#     compares nil to numbers and returns false anyway (equivalent).
#   - config/cropStressDefaults.xml: nothing loads it; it documents the table.
#
# Anchors are written with "\n"; in a CRLF file they are matched as "\r\n".
#
# RUN IT ALONE. A battery edits production files in place.
#
# Usage: python3 tools/test/mutate_scs_t1.py [id-prefix ...]
import hashlib, os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
def p(rel): return os.path.join(ROOT, rel)

CM  = "src/CropStressModifier.lua"
HUD = "src/HUDOverlay.lua"
PDA = "src/ui/CsRfPdaGuest.lua"

MUTATIONS = [
 # ── the table ──────────────────────────────────────────────────────────────
 ("K1-maize-back-to-corn", CM,
  [("    maize        = { stages = {4,5}", "    corn         = { stages = {4,5}", 1)],
  "the maize window is keyed corn again"),
 ("K2-soybean-back-to-soybeans", CM,
  [("    soybean      = { stages = {4,5}", "    soybeans     = { stages = {4,5}", 1)],
  "the soybean window is keyed soybeans again"),
 ("K3-ricelonggrain-dropped", CM,
  [("    ricelonggrain = { stages = {3,4,5},  criticalMoisture = 0.70, stressRatePerHour = 0.008 },\n", "", 1)],
  "long-grain rice has no window"),
 ("K4-corn-alias-dropped", CM,
  [('    corn         = "maize",\n', "", 1)],
  "a map that names maize CORN loses its window"),
 ("K5-silagemaize-alias-dropped", CM,
  [('    silagemaize  = "maize",\n', "", 1)],
  "a mod's SILAGEMAIZE loses the maize window"),

 # ── the resolver ───────────────────────────────────────────────────────────
 ("R1-no-lowercase", CM,
  [("    local key = name:lower()\n", "    local key = name\n", 1)],
  "MAIZE / Maize no longer resolve"),
 ("R2-no-alias-lookup", CM,
  [('    return windows[key] or windows[CropStressModifier.CROP_WINDOW_ALIASES[key] or ""]',
    "    return windows[key]", 1)],
  "aliases are never consulted"),
 ("R3-non-string-unguarded", CM,
  [('    if type(name) ~= "string" then return nil end\n    local key = name:lower()',
    "    if name == nil then return nil end\n    local key = name:lower()", 1)],
  "a non-string name throws"),
 ("R4-window-off-by-one", CM,
  [("        if growthState == s then return true, window end",
    "        if growthState == s or growthState == s + 1 then return true, window end", 1)],
  "the stage after the window counts as in it"),
 ("R5-window-flag-inverted", CM,
  [("    return false, window\nend\n\n-- Whether the harvest hook", "    return true, window\nend\n\n-- Whether the harvest hook", 1)],
  "every stage outside the window counts as in it"),

 # ── the stress path ────────────────────────────────────────────────────────
 ("S1-bypass-resolver", CM,
  [("    local window = CropStressModifier.getCropWindow(cropName)\n",
    "    local window = CropStressModifier.CROP_WINDOWS[cropName]\n", 1)],
  "processFieldStress indexes the table directly: aliases do not accrue"),
 ("S2-nil-name-unguarded", CM,
  [('    if type(fruitType.name) ~= "string" then return end\n', "", 1)],
  "a fruit type without a name throws in the hourly tick"),
 ("S3-log-every-hour", CM,
  [("            CropStressModifier._unknownFruitLogged[cropName] = true\n", "", 1)],
  "the unknown-crop line repeats every hour"),
 ("S4-log-one-global-flag", CM,
  [("        if not CropStressModifier._unknownFruitLogged[cropName] then\n            CropStressModifier._unknownFruitLogged[cropName] = true\n",
    "        if not CropStressModifier._unknownFruitLogged.any then\n            CropStressModifier._unknownFruitLogged.any = true\n", 1)],
  "only the first unknown crop is ever reported"),
 ("S5-log-reset-per-instance", CM,
  [("    self.fieldStress = {}\n", "    self.fieldStress = {}\n    CropStressModifier._unknownFruitLogged = {}\n", 1)],
  "a savegame reload reports the same crops again"),
 ("S6-window-check-skipped", CM,
  [("    if not CropStressModifier.isInCriticalWindow(cropName, growthState) then return end\n", "", 1)],
  "stress accrues at every stage, not only the window"),

 # ── the readers ────────────────────────────────────────────────────────────
 ("H1-hud-main-row-direct-index", HUD,
  [("            inStressWindow = CropStressModifier.isInCriticalWindow(cropName, growthStage)\n",
    "            inStressWindow = CropStressModifier.CROP_WINDOWS[cropName:lower()] ~= nil and CropStressModifier.isInCriticalWindow(cropName, growthStage)\n", 1)],
  "the HUD row reads the table directly again: a CORN map loses its flag"),
 ("H2-hud-main-row-never-flags", HUD,
  [("            inStressWindow = CropStressModifier.isInCriticalWindow(cropName, growthStage)\n", "", 1)],
  "the HUD row never shows the stress-window flag"),
 ("H3-hud-block-reads-lead-crop", HUD,
  [("                        if mc ~= nil and CropStressModifier.isInCriticalWindow(mc, mg) then",
    "                        if mc ~= nil and CropStressModifier.isInCriticalWindow(cropName, mg) then", 1)],
  "a block checks the lead's crop against the member's stage"),
 ("H4-hud-block-never-flags", HUD,
  [("                        if mc ~= nil and CropStressModifier.isInCriticalWindow(mc, mg) then\n                            inStressWindow = true\n",
    "                        if mc ~= nil and CropStressModifier.isInCriticalWindow(mc, mg) then\n", 1)],
  "a member in its window never flags the block"),
 ("H5-hud-stub-never-flags", HUD,
  [("                    inSW = CropStressModifier.isInCriticalWindow(cn, gs)\n", "", 1)],
  "first-open stub rows never show the flag"),
 ("P1-pda-direct-index", PDA,
  [("    local window = CropStressModifier.getCropWindow(ft.name)",
    "    local window = CropStressModifier.CROP_WINDOWS[ft.name:lower()]", 1)],
  "the PDA reads the table directly again: a CORN map loses its tip"),
 ("P2-pda-never-in-window", PDA,
  [("    local window = CropStressModifier.getCropWindow(ft.name)", "    local window = nil", 1)],
  "the PDA never finds a window"),
 ("P3-pda-stage-check-dropped", PDA,
  [("    local inWindow = CropStressModifier.isInCriticalWindow(ft.name, growthState)\n",
    "    local inWindow = false\n", 1)],
  "the PDA finds the window but never says the crop is in it"),
]


def sha(b): return hashlib.sha256(b).hexdigest()


def run_suite():
    r = subprocess.run(["node", "run-tests.mjs"], cwd=os.path.join(ROOT, "tools", "test"),
                       capture_output=True, text=True, encoding="utf-8", errors="replace")
    out = r.stdout + r.stderr
    strip = lambda l: (re.sub(r"\x1b\[[0-9;]*m", "", l).strip()
                       .encode("ascii", "replace").decode("ascii"))
    fails = [strip(l) for l in out.splitlines() if "FAIL" in l and "assertions passed" not in l]
    crashes = [strip(l) for l in out.splitlines() if "Lua error while loading/running" in l]
    return r.returncode, fails, crashes


only = sys.argv[1:]
rc, fails, crashes = run_suite()
if rc != 0:
    print("BASELINE IS NOT GREEN; fix that before trusting any mutation result.")
    for l in fails[:10]:
        print("   " + l)
    sys.exit(2)
print("baseline green")

killed, crashkills, survived, badedit = [], [], [], []

for mid, rel, edits, why in MUTATIONS:
    if only and not any(mid.startswith(o) for o in only):
        continue
    path = p(rel)
    with open(path, "rb") as f:
        original = f.read()
    crlf = b"\r\n" in original
    enc = lambda s: (s.replace("\n", "\r\n") if crlf else s).encode("utf-8")

    ok, mutated = True, original
    for old, new, want in edits:
        ob, nb = enc(old), enc(new)
        n = mutated.count(ob)
        if n != want:
            badedit.append((mid, "anchor matched %dx, expected %d" % (n, want)))
            print("  !! %s: ANCHOR MISMATCH (%d != %d), mutation NOT applied" % (mid, n, want))
            ok = False
            break
        mutated = mutated.replace(ob, nb, want)
    if not ok:
        continue

    with open(path, "wb") as f:
        f.write(mutated)
    with open(path, "rb") as f:
        landed = f.read()
    if landed == original or landed != mutated:
        with open(path, "wb") as f:
            f.write(original)
        badedit.append((mid, "edit did not land"))
        print("  !! %s: EDIT DID NOT LAND" % mid)
        continue

    try:
        rc, fails, crashes = run_suite()
    finally:
        with open(path, "wb") as f:
            f.write(original)
    with open(path, "rb") as f:
        if sha(f.read()) != sha(original):
            print("  !! %s: RESTORE FAILED, stopping" % mid)
            sys.exit(3)

    named = [l for l in fails if l.startswith("FAIL ") and "[group crashed]" not in l]
    crashes = crashes + [l for l in fails if "[group crashed]" in l]
    if rc != 0:
        killed.append(mid)
        tag = "KILLED  "
        if crashes and not named:
            crashkills.append(mid)
            tag = "KILLED* "
    else:
        survived.append((mid, why))
        tag = "SURVIVED"
    print("  %s %s  [%s]" % (tag, mid, rel))
    print("        (%s)" % why)
    for l in named[:4]:
        print("        " + l[:170])
    for l in crashes[:2]:
        print("        CRASH " + l[:170])

print("\n==== MUTATION RESULT ====")
print("killed   %d (of which %d only by a Lua error, marked KILLED*)" % (len(killed), len(crashkills)))
print("survived %d" % len(survived))
print("bad edit %d" % len(badedit))
for mid, why in survived:
    print("--- SURVIVED %s: %s" % (mid, why))
for mid, msg in badedit:
    print("--- BAD EDIT %s: %s" % (mid, msg))
print("all files restored byte-identical (hash-checked per mutation)")
sys.exit(1 if (survived or badedit or crashkills) else 0)
