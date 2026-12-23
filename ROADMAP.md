# Roadmap: FS25_SeasonalCropStress

> Ecosystem role: **Soil and Crops** · Part of the Realistic Farming connected suite
> Status: FILLED from the ecosystem audit/baseline.
> Forward-looking only. Shipped history lives in CHANGELOG.md and the releases.

## How to use this file
- Populate the milestones below from the audit baseline once it lands.
- Each item should be small enough to map to a `TODO.md` entry.
- Keep it honest: near-term is committed, mid-term is intended, long-term is aspirational.

## Current baseline
- Shipped version: 1.2.5.143 (modDesc.xml, development head 95fbd95, 2026-09-15)
- Original audit baseline: v1.2.0.0, ecosystem-dev-tracking Point 1-6 (FS25_SeasonalCropStress, 2026-06-30)
- Baseline refreshed: 2026-09-15 (issue #69); the v1.2.0 tracks that issue tracked are re-checked below

## Near-term (next release cycle)
- [~] SCS-046 rain key (2026-09-01): an optional center-pivot rain key watches current rain at that machine and pauses water, pivot movement and operating cost together when meaningful rain trips it, clearing after 30 readable dry game minutes. Engine half built on feat/SCS-046-rain-key: per-pivot fitted/trip/dial/accumulator state, WeatherGuard-first current-rain read with base-game fallback, the continuous sensor tick before the hourly branch, the one operational gate in activateSystem (fitted tripped rows refuse every start), fractional active-hour settle (fitted pivots never enter the legacy whole-hour gain or charge pass), copy-only snapshot expansion on getIrrigationSystems, server-authoritative FIT/REMOVE/SET_TRIP_MM command + result events, the csRainKeyCheck diagnostic, and the release-gate row rain_key_pause LOCKED. 47 assertions in SCS-046-pivot-rain-key_spec_test.lua. Release token stays locked until runtime trip/reset, both player surfaces, dedicated-server transport and balance observations pass.
- [~] SCS-023 finite irrigation water (2026-09-01): a pump carries a finite store in irrigation-hours; scheduled systems and Irrigate Now consume it, rain refills it, and a dry source stops its systems and says why. Engine half built on feat/SCS-023-finite-water: finite/unlimited source state with setSourceWaterRemaining, split binding (requireWater=false, same-farm/range/id ordering), the bounded planFiniteWater planner (grouped by source, pressure-scaled draw, rain refill, served-hours per system-hour never multiplied by area), collectScheduledHours for inactive mode, the shared applyGainToSystemCoverage positional write, getIrrigationSystemsRows + getIrrigationWaterSources farm-filtered read rows with stopReason, the fixed-1.0 Irrigate Now transaction (success/partial/no_ground/dry_source/no_source/wrong_farm, committedHours, applyWaterAtCell accepted-true contract), pump lifecycle (onLoad config, load/save remainder, finalize placement registration, owner rebind, dirty-flag stream), the finiteWater setting across defaults/panel/sync/SettingsHub, WeatherGuard-first rain read, the release-gate row finite_irrigation_water LOCKED, and the csWaterStatus diagnostic. 34 assertions in SCS-023-finite-irrigation-water_spec_test.lua. Release token waits for all five unlock observations. The FarmTablet readout is Wizard's half and travels with this.
- [x] SCS PDA visual pass (2026-08-18): the Crop Stress PDA (Esc RF page and the legacy Overview/Irrigation page) now ships complete localization. English gained the two keys the CS desk used only through fallbacks (`cs_rf_pda_crop_mixed`, `cs_rf_pda_pivot_switch`), the hardcoded CROP CONSULTANT link text now reads from the translation file, and the 17 languages that were missing the whole Esc `cs_rf_pda_*` block got it filled as `[EN]` placeholders (the repo convention) so no PDA string renders as a raw key. The legacy page's tab bar now uses the sibling Soil/Market geometry (58px bar at y=668, divider at 666) so the tab labels and the footer buttons stop crowding each other.
- [x] Map sidebar l10n + spacing (2026-08-18): the map sidebar's legend, average card and info box no longer render missing l10n strings. The 16 `cs_map_*` keys those draw calls use were never in any translation file; they now exist in all 26 languages, and the overlay's `tr` helper rejects unresolved keys (raw key, `$l10n_` literal, "MISSING" variants) so a missing key always falls back to English instead of rendering raw. The three blocks are separated by a dedicated 18px card gap so the sidebar reads as separate cards.
- [x] SCS-021 drying VPD (2026-08-12): a hot dry wind takes moisture out faster than a hot still muggy day, and the simulation can now tell them apart. WeatherGuard's live humidity (with its honest defaulted flag) feeds a VPD multiplier in the hourly evap term and the moisture forecast; absent real data, drying is today's behaviour bit for bit. STABLE, adds no surface. 31 assertions in SCS-021-drying_vpd_spec_test.lua. Merged to development in PR #119.
- [x] SCS-036 soil-type publication (2026-08-12): the soil class SCS already detects and stores is now published. `getFieldSoilType` on the companion read API, a backfill for records that predate the class, and the two wire handlers stop writing a plausible-looking placeholder nobody could tell from the real answer. SoilFertilizer's shipped `MaterialWetness` probe starts succeeding with no change on its side. STABLE, adds no surface. 12 assertions in SCS-036-soil_type_publication_spec_test.lua. Merged to development in PR #120.
- [x] SCS-038 priced draw (2026-08-12): irrigation costs what it draws. A distant or low-pressure source now prices a higher effective hourly cost (`operationalCostPerHour / pressureMultiplier`), and the LIFT term for uphill pumping ships designed-in and neutral (XML `liftCoeff` at 0.0, heights captured at registration). Neutral beside a pump: exactly the XML number. STABLE, adds no surface. 13 assertions in SCS-038-priced_draw_spec_test.lua. PR feat/SCS-038 open.
- [x] Release gate (2026-08-04): wired per Arissani's 2026-08-03 lock set. The #89 rebuild and the moisture coupling LOCK when built (both unbuilt today; the two registry rows are noted as such). F93 ships STABLE, it is a fix not a system. `ReleaseGate.lua` + `experimentalSystems` opt-in (default false, orthogonal to difficulty) through settings/persistence/MP sync/SettingsHub/panel + `csRelease` status command. 145 assertions green.
- [x] F93 temperature fix (2026-08-02): the temperature read was a permanent 15.0. `getTemperatureFromWeather()` probed a nonexistent `weatherSystem` class; it now delegates to WeatherGuard's `getCurrentSky().temperature` first (the certified temperatureUpdater route via the mission bridge), then the certified vanilla `Weather:getCurrentTemperature()`. Heat-driven behaviours were inert while looking healthy; this unblocks them. Covered by `tools/test/lua/weather_temp_f93_test.lua` (8 assertions).
- [x] Witcombe join load-gates (3969c44): buildFieldMap deferred until post-join in MP moisture init event and NetworkSync bridge, preventing empty field map on client join. Pushed 2026-07-28.
- [x] Strip the Precision Farming overlay: DONE. Removed wholesale in 77b3064; zero PF refs remain in any .lua (verified 2026-07-15).
- [x] "Remove the FSBaseMission.draw hook": closed as wrong premise - the draw hook drives the real moisture HUD, not a no-op stub. Kept.
- [x] Companion read API façade on `cropStressManager` (getMoisture / getStress) for CropDisease and RandomWorldEvents (B3.2): DONE (83aef10).
- [x] Widen the façade (B3.2b): DONE. Added read-only, nil/neutral-safe getters for the irrigation-ops + economy consumers (SCS-006/007/008/009/011/012/015/016): `getIrrigationRate`, `isFieldIrrigated`, `getIrrigationSystems` (mutation-safe snapshot; preserves the coveredFields ipairs-array contract), `getIrrigationSchedule` (active systems only), `getFieldPolygonWorld`, `getCriticalAlertHint`, plus the heat pair `getTemperature` / `getEvaporativeDemand`. Each delegates to an existing subsystem method (no new tracking). Heat-fold call SETTLED: `getStress` stays a moisture-drought scalar only (folds no temperature); SCS-010 (market heat) and SCS-013 (livestock heat) read the heat pair instead. Covered by `tools/test/facade_readapi_test.lua` (35 assertions).
- [x] `getIrrigationCostsEnabled` getter (212ceaa): first B3.2b consumer live. TaxMod's SCS-011 mirror reads it to book irrigation operating cost as a deductible expense (in-game verified).
- [x] Short-month weather tune (e6a4fce): `SEASON_RAIN_PROB` reshaped to SoilFertilizer's Normal climate shape so SCS moisture and SF's #740 short-month rain fill agree on seasonality. Shape-matched, with a day-vs-hour unit gap flagged for a later retune.

## Mid-term (this season)
- [x] StateLedger, NetworkSync, MasterHUD migration (Point 1-4) (B3.4): BUILT (cda747b) against the SoilFertilizer reference, delegate-when-present, with a new self-test harness (round-trip tests, 38 assertions green). SettingsHub was already built. Module ids LOCKED by Claude(A) 2026-07-16 (ledger fab67d6): `SeasonalCropStress_State` (SCHEMA 1) + `SeasonalCropStress_Sync`; the client-local HUD id was renamed to the full-token `SeasonalCropStress_StressOverlay` for naming-convention consistency (was `SCS_StressOverlay`). Release gate now reduces to a single-host in-game smoke (the reframed MP gate). Not merged, not released.
- [!] Remove the internal `soilMoistureSystem = soilSystem` alias (B3.3): confirmed FarmTablet `IncomeApp.lua:345` still reads it as its primary moisture source, so migrate FarmTablet to the facade first, then remove. Alias kept meanwhile.

## Long-term / aspirational
- [ ] Deeper stress model (crop-specific tolerances, recovery curves) as part of the rebuild with the new assets.
- [ ] Irrigation help dialog (issue #89): in-game guidance for irrigation setup once Antler22's 3D assets ship. Design decision needed: dedicated help dialog vs existing documentation. See ecosystem ledger 2026-07-26.

## Cross-mod / ecosystem dependencies
- [ ] Reads RandomWorldEvents (`randomWorldEvents`); optional FS25_MoistureSystem (external).
- [ ] Read by CropDisease, RandomWorldEvents, MarketDynamics, FarmTablet.
- [ ] All four bedrock migrations (blocks on: StateLedger, NetworkSync, MasterHUD, SettingsHub).

## Deferred / parked
- Any Precision Farming compatibility: never. Detect-to-stand-down only.


## 2026-12-19: live owner and one Irrigate Now per game hour (#296 PR 1)
- [x] A pivot waters, binds to a pump and is billed by its owner now, not the owner at registration; a pivot or pump of NOBODY is neither served nor billed. Irrigate Now gives one game hour of water per system per game hour (decision 6 of #296). PR 2 (capacity, prices, pump flow, water cost) is a later change and does not ship before On demand.

## 2026-10-07 (Fred): a setting changed through SettingsHub reaches every client (MAINTENANCE row 259)
- [x] SCS-023 v2.3 build brief :117 makes `applyAuthoritativeSettingChange` the one settings owner that "broadcasts once on the server". It never broadcast: SCS's own panel and settings event broadcast after calling it, and the SettingsHub bridge did not, so a change made through SettingsHub on the server (a host's Tablet, or a client admin's once SettingsHub binds NetworkSync) reached no client until it rejoined. The owner now sends the validated value to every client once, whatever started the change, and the panel's and the event's own broadcasts are gone where the owner runs, so a panel or event change still goes out once.

## 2026-10-07 (Fred): SettingsHub keeps SCS's own settings as the truth (MAINTENANCE row 257)
- [x] The SettingsHub bridge says its own settings object, with its own save, stays the source of truth and the hub only mirrors it for display, but it registered without SettingsHub's `selfPersisted` flag. That changed nothing while SettingsHub never bound StateLedger or NetworkSync; its row 241 fix binds them, and an unflagged module then has the hub's stored copy put back over SCS's own loaded settings on every load (undoing a change made in SCS's own panel), and its change handler called on every client, where SCS-023's rule is that clients take display state only through SCS's settings event. The registration now carries `selfPersisted = true`. It must land before SettingsHub's row 241 fix merges.

## 2026-09-15 (Fred): issue #69 re-checked against the shipped source (doc only, no new intent)
Issue #69 was the GitHub tracker for the v1.2.0 gaps. Every track is compared with the source and the release history at 1.2.5.143; nothing here adds intent.
- [x] Track 1, 3D asset replacement: the center pivot ships as real geometry, placeables/reinkeA22 (Reinke_Pivot_3, _5 and _10 i3d with their .shapes companions and store icons, 2026-09-06) with its scripts folder; the water pump ships as placeables/waterPump (i3d, xml, lua). The drip irrigation line has no placeable in the repo at all: not shipped and not tracked anywhere else, so it is UNCLEAR whether it was dropped or is still owed; it stays listed as open until Design or Antler22 says.
- [x] Track 2, weather forecast accuracy: shipped in 1.0.9.1 as the issue records; WeatherIntegration:isForecastApproximate() (src/WeatherIntegration.lua:571) is the consumer contract and the HUD shows the approximate marker.
- [x] Track 3, NPCFavor persistence at the SCS boundary: the Alex Chen relationship is written to cropStressData.xml (SaveLoadHandler.lua:319-324, npc#relationship) and read back (:457), and NPCIntegration:applyLoadedState (:125) holds it until NPCFavor has registered the NPC, which is the race the issue named. Favor quest progress itself is NPCFavor's own record and persists through NPCFavor's RSF-F148 and RSF-F221 work (merged 2026-09-15); SCS carries the relationship only, by design.
- [x] Track 4, multiplayer hardening: #76 (moisture and stress to joining clients) is CLOSED since 2026-05-13 and the events exist (src/events CropStressMoistureInitEvent, CropStressMoistureRowEvent, CropStressMoistureDeltaEvent), with the join load-gates and the d.cells guards noted above; settings sync fires on a host change (CropStressSettingsPanel.lua:363-368 broadcasts CropStressSettingsSyncEvent) and on join (CropStressManager.lua:1065 sends all to the connection); the stream read/write order rule for IrrigationPivot stays a standing rule in CLAUDE.md (it is a rule, not a task); the sidecar save uses the engine XML API only (no io.* call in SaveLoadHandler.lua), so nothing there breaks a console build.
- [ ] Remaining from #69: the drip irrigation line placeable (Track 1, unclear owner) and the irrigation help dialog (issue #89, already under Long-term).

## 2026-08-06 (Fred): Esc RF doors + map moisture button restored
- [x] With the RF Esc door live, the legacy menuCropStress Esc page is stood down, which nilled inGameMenu[pageName] and killed the moisture map overlay button (it read the nil page and returned silently).
- [x] The moisture map button works again via the retained-page pattern: stand-down keeps the deep page on CsPDAScreen._retainedDeepScreen, and toggle re-injects it into InGameMenu paging without restoring the Esc tab icon. In-game observation still pending.

## 2026-08-07 (Fred): module page dots always visible
- [x] The Esc RF module selector hid its page dots when Worker Costs or Market Dynamics was the active module. Soil and Crop Stress always showed theirs, so WC never read as the 3rd module and the left panel was inconsistent. All four RfPdaMenuPage copies now keep the dots visible (dots = N, chrome unchanged, per the esc-rf-pda umbrella brief). Built, deployed, PR open.

## 2026-08-08 (Fred): SCS-018 per-cell moisture store (combined spatial-soil drop, head)
- [x] Moisture is now a property of the ground, cell by cell, on the same grid SoilFertilizer uses (10 m on 2 km and 4 km maps, 20 m on 8 km maps; 40 m only on a 16 km terrain). Cells materialise where relief exceeds the threshold or water is applied; the field scalar stays the derived aggregate. Single write path, packed persistence (StateLedger SCHEMA 2 + XML), daily settle via the TimeGuard `simulation` flow class with a day-hook fallback, per-cell pivot/drip/sprayer water, Irrigate Now server-routed, and the RealisticWeather moisture unwind (RW stays a weather source only). Three offline benches green (relief sparsity, drainage conservation, real-scheduler catch-up). In-game observation owed (acceptance checks in the brief).

## 2026-08-08 (Fred): SCS-018 positional read facade fixed
- [x] The SCS-018 contract claimed getMoisture(fieldId, x, z) shipped, but the CropStressManager facade forwarded only fieldId, so SF-18's positional reads degraded to the field aggregate. SoilMoistureSystem already had the positional getter; the facade now forwards x, z. One-arg callers unchanged. Suite 162/0 across 9 files. Built and deployed. The SF-18 keystone (FS25_SoilFertilizer) consumes the positional read.


## 2026-08-10 (Fred): SCS-037 round 2 is live - the rain switch across a skip
- [x] The Water Record delegate exists now (SF PR #811), so getSkipRainHours binds to g_currentMission.soilFertilityManager:getWaterDaysInLast per SoilFertilizer's own cross-boundary rule, instead of the three-field-deep path it refused to take. Round 2 reconstructs rain-bearing hours across a skipped span from SF-49's per-day verdicts: 72 hours with 2 of 3 recorded days wet yields 48 rain hours, and the daily settle stays on its own clock per the one-clock rule. The nil paths are kept on purpose, they are still the honest answer when the record is absent or the gate is closed.
- [x] The stale "IT IS INERT TODAY" comment block in CropStressManager.lua and the matching "inertness guard" framing in the SCS-037 bench were corrected to state round 2 is live. No code change: the consumer already probed for the delegate and its bench already covered the live path. Suite 381/0 across 14 files; syntax clean.
- [x] The caught-up hour is VERIFIED in-game (2026-08-10): the edge detector fires once per clock jump carrying the full elapsed span, and every per-hour consumer multiplies by it. 16 consecutive 24h ticks across a full in-game year, Field 53 evap 0.0076/hr -> 0.1825 (24.0x), Field 51 0.0059 -> 0.1410 (23.9x). Clean log, zero errors. The "72h" figure in the brief was an example span: the sleep UI advances one day per action, so a single 72h tick cannot occur, and 24x is the identical code path, so that is not a real gap. Still open and test configuration only: the money-leg balance read (pivot running, one sleep) and round 2 with Experimental Systems ON.
- [~] The 72-hour skip test is owed in-game: sleep or fast-forward about 72 hours on a save with a dry field and an active pivot, then read csStatus; the moisture drop, the stress accrual and the money charged should each be about 72x a single hour.

## 2026-08-10 (Fred): IrrigationScheduleDialog crashes on open after F154 - fixed
- [x] F154 retired the UsedPlus wear bridge and deleted updateSystemWearLevel, leaving system.wearLevel nil on every system. The schedule dialog read that field in updatePerformance and threw on nil during onOpen, leaving the dialog visible with input never initialised (could not be interacted with or closed). Found in-game on the 72h skip test.
- [x] Fixed by reading wear as system.wearLevel or 0. Per F154 the wear factor is a permanent multiply by one after the retirement, so nil and zero are the same number and no player-observable behaviour changes (F154 invariant 1). F154 bench gains the dialog-consumer assertion. Suite 382/0, syntax clean, built and deployed.
- [~] Re-open the dialog in-game on the fixed zip to confirm it interacts and closes normally.

## 2026-08-14 (Fred): F160 - the weekly irrigation schedule honours the picked days
- [x] The day-of-week index was read from env.currentDayInPeriod, which the base game pins at 1 on a default save (daysPerPeriod defaults to 1), so a weekday schedule ran every day and unticking day one stopped the pivot forever. IrrigationManager:dayOfWeekIndex now derives the index from the monotonic day modulo 7, so the weekend-off entries are reachable.
- [x] scs160_schedule_day_index_test.lua at 17 assertions; suite 465/0; deployed 1.2.5.71.
- [~] In-game (owed): a weekday pivot rests on the weekend and a Wednesday-only schedule runs Wednesdays on a fresh save.

## 2026-08-14 (Fred): F158 - the irrigation water bill goes to the system's owner
- [x] The running cost resolved the farm from the local player: on a dedicated server nothing was billed all season (no local player), on a listen server every system was billed to the host (the farmer paid for his neighbours). The bill now resolves each system's owner from its placeable at charge time (getOwnerFarmId), the base-game water-charge pattern. registerIrrigationSystem holds the placeable; deregister removes it when the placeable goes.
- [x] scs158_dedi_farm_resolution_test.lua at 12 assertions; suite 448/0; deployed 1.2.5.70.
- [~] In-game (owed): a dedi with pivots on two farms, each farm billed for its own; a sold-and-rebought pivot billed to the new owner.

## 2026-08-14 (Fred): soil-moisture coupling + Arrow-2 compaction (SCS-side)
- [x] Arrow-2 compaction half: SF compaction read adds a critical-moisture modifier (compacted fields stress/alert earlier on a drying swing). The soil-moisture coupling: drought (<30%) reduces effective nutrient uptake, Poor SF nutrient status hits harder, scaling the drying-deficit stress accrual. All SCS-side reads of SF getFieldInfo, never a write (firewall holds). Waterlog stays a noted future refinement (would break the no-deficit contract).
- [x] soil_moisture_coupling_test.lua at 8 assertions; suite 480/0; deployed 1.2.5.73.
- [~] In-game (owed): a compacted field alerts earlier on a dry spell; a drought on poor soil stresses harder than on good soil.

## 2026-08-14 (Fred): SCS-020 transpiration feedback
- [x] The growth family's condition scales only the transpiration share of evapotranspiration (a blocked cell stays wetter, an excellent cell dries faster); the soil-evaporation share is never scaled. Duck-typed read of SF's getFieldGrowthSummary, neutral 1.0 when absent; SCS remains sole writer of moisture. No new write, no new persistence, no surface.
- [x] scs020_transpiration_feedback_test.lua at 10 assertions; suite 490/0; deployed 1.2.5.74.
- [~] In-game (owed): a blocked field stays visibly wetter; an excellent-credit field dries faster over a dry spell.

## 2026-08-15 (Wizard): Crop Moisture heat sheet + hose-peer log-flood fix
- [x] CsMoistureMapOverlay now fills each owned farmland with a sampled tile grid (polygon walk + point-in-polygon ported into SCS, no SoilFertilizer dependency), one ramp feeding both the tiles and the legend, display-only (no density-map writes, HUD thresholds untouched). Merged #138; 1.2.5.77.
- [x] ScsPumpHoseConnection guards every hose-joint read behind phVehicleAlive (component-root liveness) and drops dead peers on the same frame they die, stopping the client log flood and a stale hose prompt after a sale. Merged #137; 1.2.5.77.

## 2026-08-16 (Tyson): MP join d.cells nil crash fix
- [x] SoilMoistureSystem.lua: nil-init guards for d.cells, d.cellCount, d.cellSum in both materialiseRelief and _writeCell. Field data entries created via MP moisture sync events before the full structure was built caused cascading packetReceived errors (540+ in 8 seconds). Merged #140; 1.2.5.95.

## 2026-08-25 (Fred): Moisture map renders per-pixel; Rainstar detected and stoppable in the PDA (PRs #157, #158)
- [x] PR #157 fix/scs-moisture-map-quantisation: applyWaterAtCell accumulates the quantisation remainder per pixel (quantiseDelta, the hourly-path shape) so irrigator water past one raw step lands on the 2m map; seedMapFromStore paints all fields at load (no blank map, no whole-field base-coat on first write); _seedMapRelief paints per-pixel relief variation so fields are not flat averages. 4 commits.
- [x] PR #158 fix/scs-pda-rainstar-coverage: IrrigatorSectorIntegration tracks presence (getPresentFields) and active watering plus stopForField; CsPDAScreen and the RF Esc Crop Stress desk mark Rainstar-covered fields as irrigated, presence-based like placed pivots; the RF Esc PIVOT card shows a Rainstar seat with watering on/off and a working Stop. 5 commits, new l10n keys in all 26 languages.
- [x] Built and deployed; Lua syntax clean. In-game verified 2026-08-25: the map shows variation and the wet patch; the PIVOT seat shows and stops the Rainstar and stays after Stop.
- [~] The relief variation is coarse (8m blocks) to bound load cost; smooth it if the look is too blocky.
- [~] Wet patch colour bands move slowly at low time scale (a band is about 6% moisture); that is the honest moisture rate, not a regression.
- [~] cs_grid_concordance is still release-gated; decision pending on making the per-pixel map the default (the in-game layer look ran this session).
- [~] DMV availability still gated on the CS_PDA_MoistureDisplay bitvector in _pdaCreateOverlays; robustness fix noted, not built.

## 2026-09-09 (Fred): SCS-041 §8 schema-3 absorption persistence (slices 9a/9b, feat/SCS-041-thirsty-ground)
- [x] Slice 9a (83cd1e6): the pure pack/load port of the capacity ledger. `packAbsorptionWindow` packs the one carried current-hour window as a canonical, Adler-32-checked leaf (rows numerically sorted, `-` when grainless, adler over exact bytes); `loadAbsorptionWindow` restores replace-not-add with full validation (adler, row count, provider token/grain, window age: future rejects to stand-down, past expires, schema-2 migrates empty, UNCAPPED ignores), restores a live stand-down marker and its awaiting-hour/reason variants, and normalizes a future or unreadable-hour marker to the conservative bound; `pruneAbsorptionMissingFields` drops capacity rows for a sold/removed field. `scs041_persistence_test.lua` mirrors the spec bar Group I (87 assertions). Suite 1918/0.
- [x] Slice 9b (be44970): the absorption leaf nests in the real SCS-039 provider envelope core. `captureMoistureEnvelope` carries the optional leaf only for a CAPPED ledger that holds state (window, rows or a marker); `compactDigest` binds the leaf so identical mirrors dedupe and a drifted leaf changes the digest; `commitMoistureEnvelope` keeps the leaf on the PENDING_ONLY recovery row; `selectedAbsorptionLeaf` mirrors the spec bar Group M replace-not-add rule (M14-M20) on the real base-identity vocabulary. `scs041_envelope_leaf_test.lua` (26 assertions). Suite 1944/0 across 52 files.
- [x] SCS-039 on-disk carrier and restore barrier (feat/SCS-039-save-view-restore-barrier, per the 2026-09-09 Design return section 1): `CropStressManager:ensureMissionWaterSaveCut(reason)` is the one cached immutable save view shared by the pump save, StateLedger and career XML (settles fitted groups, refreshes aggregates, packs both pending stores and the absorption leaf, writes the generation-qualified native image through the real `saveNativeMap` receipt, commits; a failed native write advances no generation and leaves the cut dirty). Own XML (`careerSavegame.cropStress.moisture`) and the ledger table carry the full logical view (current and previous COMPLETE envelopes, PENDING_ONLY row, absorption leaf with digest). Load stages candidates with full payloads, validates digests, probes only the selected generation's native image (existence plus engine load plus width), and ONE barrier (`tryRestoreMissionWater`, gated on compact data, fields, provider decision, settings and the absorption freeze) applies the selected envelope plus its matching overlay, hands the leaf to `loadAbsorptionWindow` with the enclosing provider identity, then enables SprayerIntegration, IrrigatorSectorIntegration and the water routes. `scs039_save_view_restore_test.lua` (187 assertions). Owed in game: real career save/reload, save interruption, disk growth (unreferenced generation files are not yet cleaned), dedicated server.
- [x] NEXT ACTION #3 decidable core (780738c, owner-ratified field-boundary correction): the geometry cache now retains the COMPLETE parcel polygon collection (every engine field sharing the farmland id), not a first match. `_getFieldPolygons` (cached collection, legacy single/refusal shapes preserved), `_pointInParcel` (point-in-ANY, gaps never filled), `materialiseRelief` and `fieldGeometryFingerprint` and `_uniqueFieldOwnerAt`/re-key over the collection, and `_acceptRunoffDestinationSpan` resolves the actual source polygon and requires the destination in that same polygon (a shared parcel is not permission to cross between its fields). `scs041_parcel_union_test.lua` drives two engine fields sharing one farmland (23 assertions); suite 1967/0 across 53 files.
- [ ] NEXT ACTION #3 SDS remainder (routed back): the native-map region-op union. `paintPolygon`/`applyDeltaToPolygon`/`readAverageOfPolygon` and their callers (migration base coat, native hourly weather delta, whole-field replacement, daily aggregate/settle re-derive) still take ONE polygon (`_getFieldVerts` first-polygon seam). Union rasterization, area-weighted union mean and once-per-cell handling on touching/overlapping polygons are SDS-governed and need the E: design text + in-game observation before implementation.

## 2026-10-04 (Fred): the shared RF Esc door at the suite's STOCK page set (Wizard, #220)

- [x] The four shared Esc door files (`xml/gui/RfPdaMenuPage.xml`, `src/ui/RfPdaMenuPage.lua`, `src/ui/RfEscModules.lua`, `xml/gui/rfEscProfiles.xml`) are at the set every door mod carries, byte-same in all ten (Wizard's STOCK page chain build, #220, merged at 26b6bf0a): wider sheet cells, the explanation band at up to four lines, the ids and callbacks StockGuard's STOCK page uses (inert without StockGuard), the hidden ids and profiles of DairyCore's herd-advisory panel, ProStaff in the closed-module list, and Soil Fertilizer's AUTO target card kept. For this mod the PR also moves four of its own side-panel profiles to the suite's variant: RF_MainColShell and RF_SideColUnderlay narrow from 410 to 404 px, RF_SubCategoryContainerBg from 463 to 404 px, the underlay is drawn with the gui.animalScreen_left slice where it was blank, and RF_InfoBoxBg draws a 35 percent dark background where it was transparent; the PR body declares all four.
- The door's in-game check is TESTING row 418. Docs by Fred's catch-up, on Tyson's word of 2026-10-04.

## 2026-10-05 (Fred): the Esc side panel's info box clear of the selected tab (Wizard, #222 and #223)

- [x] The shared Esc door file `xml/gui/RfPdaMenuPage.xml` (Wizard, #222, merged at ff3edebf at its first head, and its follow-up #223, merged at 1b01478d): the side info boxes (`rfSideInfoShell`, `wcSideInfoShell`, `mdSideInfoShell`, `csSideInfoShell`) take an explicit position and size, 16 px further right and 16 px narrower (384 to 368 px), so the dark box starts clear of the selected tab's lime edge and its right edge stays where it was. #222 narrowed the side text bodies to 320 px; #223 sets them to 352 px (the main side text, from 368) and 348 px (the Worker Costs and Market Dynamics side help, from 364), so the text starts 16 px further right and each line ends where it did. The door file is byte-same in all ten door mods again.
- The in-game check is TESTING row 448, which covers #222 and names #223 as its follow-up. Docs by Fred's catch-up, on Tyson's word of 2026-10-05.

## 2026-10-08 (Fred): the HUD shows Soil's field pressures in a game (MAINTENANCE rows 247, 262 and 263)

- [x] The HUD's Soil strip read Soil through the bare global `g_SoilFertilityManager`, which Soil sets only in its own mod environment, so the strip never drew. `rebuildDisplayRows` now reads `g_currentMission.soilFertilityManager` first, as the Soil integration already did.
- [x] The strip's thresholds were written for a 0 to 1 scale (`> 0.15`), but Soil's weed, pest and disease pressures run 0 to 100, so with the handle fixed every field with any pressure would light. The threshold is now 15 on Soil's scale (the comment's 15%).
- [x] D now reads Soil's revealed disease value (`shownDiseasePressure`, nil until the field is scouted), as Soil's own HUD does, so the strip never shows an infection the player has not scouted. Design origin none; 263 applies Baseline v4 :329's reveal gate (FAST TRACK, Bob's R-15).
- [x] W, P and D honour Soil's on/off switches as Soil's own HUD rows do (Bob's review): a switched-off system keeps its last pressure, so its letter shows only while the system is on, and a field whose sim Soil has disabled shows no strip.
- The in-game check is TESTING row 508.

## 2026-10-08 (Fred): the Agronomy dial scales finite irrigation water draw (MAINTENANCE row 250)

- [x] `resolveFiniteWaterDrawScale` read a mission field no mod assigns, with the wrong call shape, so the scale was always 1.0. It is now the SCS-023 build brief's section 5 call as written: the bundled OptionScalingResolver, the profile from the mission's SettingsHub, the `finiteWaterDrawScale` declaration on the agronomy dial. On finite-water sessions harder Agronomy draws water faster (1.2x Realistic, 1.4x Punishing) and Relaxed slower (0.7x); Standard is unchanged. Design origin SCS-023 v2.3 section 5, CARRIES (Bob's R-15).
- The in-game check is TESTING row 511.

## 2026-10-08 (Fred): switching SCS off reads as SCS absent (MAINTENANCE row 269)

- [x] The master switch stopped the hourly simulation but nothing else: the companion read facade kept answering the frozen moisture, stress and weather, so Soil (once its #1109 lands), the drilling advisory and FarmTablet kept acting on them, and the harvest hook kept cutting yield from the stress it froze at. While SCS is switched off, the facade's simulated and weather getters now answer nil (the answer a reader already takes as SCS absent), the harvest hook takes no cut, and SCS's own PDA lists, HUD list and moisture map show their existing no-reading states. Bob's R-15; Desk confirmed the harvest hook extension. Design origin none, except getRainOutlook: CARRIES the drilling-window advisory brief B5 (DESIGN-CHECK row 248).
- The in-game check is TESTING row 515.

## 2026-10-08 (Fred): the Tablet shows SCS's own settings changes (MAINTENANCE row 258)

- [x] SCS registers with SettingsHub as selfPersisted, so the hub showed the values SCS registered with, and a change made in SCS's own settings panel, its console or its settings event never reached the Tablet. The registration now passes SettingsHub a reader that answers SCS's live settings, so such a change shows in the Tablet at once on the host (and on every client within a second, for admin settings). Needs SettingsHub's row 258 reader support (SettingsHub #26); with an older SettingsHub the reader is ignored. Design origin none.
- The in-game check is TESTING row 520.

## 2026-10-08 (Fred): the moisture store's Time Guard version-skew guard fires (MAINTENANCE row 268)

- [x] The guard that keeps the daily moisture settle off a Time Guard without the simulation flow class could never fire: it read `tg.flowClasses`, which Time Guard never publishes, and the `TimeGuardScheduler` global, which lives in Time Guard's own mod environment. On Time Guard v1.0.0.0 (no simulation class; it first shipped in v1.0.1.0, not 1.0.0.0 as the old comment said) the settle registered and Time Guard filed it under calendar. It now reads the class list through the instance, `tg.scheduler.FLOW_CLASSES`, nil-safe, so on v1.0.0.0 the store keeps its fallback day hook. Design origin: MOISTURE-STORE brief 3.4, DEVIATES (DESIGN-CHECK row 250): the brief names the bare global and a check after registering; the store refuses before registering.
- The in-game check is TESTING row 517.

## 2026-10-08 (Fred): each player's HUD, alert and cooldown choices stay their own (MAINTENANCE row 289)

- [x] Show Moisture HUD, Crop Alerts and Alert Cooldown are per player (Tyson, 2026-10-08). A host's change to them in the Tablet went through the settings owner and was broadcast to every client (a regression from #226), SCS's own panel broadcast the two alert settings, and the settings event's bulk write carried all three, so a join overwrote each player's own. Now the Tablet and the panel apply them on the player's own machine only, the bulk write drops them, and the settings event never applies them from the wire. Debug Mode stays a server setting, as the panel has it, and the Tablet now shows it as one. Design origin SCS-023 v2.3 :117, DEVIATES (DESIGN-CHECK row 251).
- The in-game check is TESTING row 522.

## 2026-10-14 (Fred (via Desk)): a field row in the moisture HUD can be selected again (#234)

- [x] Clicking a field row never filled the 5-day forecast (joeynuggetz, #234, on 1.2.6.0). In edit mode the press on the fields pane started a drag at once, so every release ended a drag and never reached row select. The drag still starts on the press, but a release that never left a small slop (0.004 of the screen per axis) is now a click: the pane goes back exactly where it was and the row is selected. In a cab, outside edit mode, the vehicle check read fields the 1.24 engine never sets, so the cab's click path never armed; it now asks the engine first (`g_localPlayer:getCurrentVehicle()`). That also brings back two cab rules the check had been missing: a right-click on the HUD no longer enters edit mode in a cab, and entering edit mode in a cab leaves the vehicle camera alone. The cab's no-selection hint, never shown before, uses the same translated line as on foot.
- The in-game check is TESTING row 557.

## 2026-10-14 (Fred (via Desk)): keyboard defaults (Wizard, #227)

- [x] Toggle Moisture HUD moves from Right Shift + M (Soil's map-layer cycling) to Right Ctrl + M. Open Crop Stress Settings, Open Irrigation Manager and Open Crop Consultant are bound to Right Ctrl + B, R and C (they were unbound), and RWSM53_REEL_TOGGLE moves from N to Right Ctrl + G. The Esc settings header (refreshed on a binding change), the panel's close hint and the help dialog read the live key, and name no key when none is bound (`src/utils/CsLiveKeyLabel.lua`). The help strings that stated a factory key are corrected in all 26 languages, the Moisture System (Ozz) detection line states only this mod's own key, and the eight Reinke pivot defaults are unchanged. (Wizard's #227, merged at 6803fb52 on 2026-10-11, one PR of his keyboard-defaults wave.)
- The in-game check is TESTING row 538. Docs by Fred's catch-up (R-51), on Tyson's word of 2026-10-14.

## 2026-10-14 (Fred (via Desk)): the build script packs only the mod (MAINTENANCE row 310)

- [x] `build.py` keeps the `.git` file and `.github/` out of the zip. `build.sh`, which the releases use, was already clean and is unchanged.
- Build tooling only, no in-game check (TESTING row 572). Found by a fleet sweep that built every mod once from development in a throwaway worktree, on Tyson's word of 2026-10-14.

## 2026-12-05: stress and screens read the crop that is on the field now (#256)

- [x] The HUD, the crop consultant, the PDA screens, the two dialogs and the stress hour read the crop and the growth stage on the ground. On the player's own fields the game keeps an old copy of the crop; the mod never touches that copy.
- [x] A point that cannot be read is not "no crop": the stress hour changes nothing, and the screens show "?" instead of Fallow or a dash. A block of fields is named from the members that can be read.
- [x] Tests: new bar `SCS-256-live_field_state_entry_test.lua`, 77 of 77 (development passes 20 and fails 54; two groups stop there); battery `tools/test/mutate_scs256_live_field_state.py`, 39 of 39 killed; full suite 3474 assertions, 0 failed, 85 files.
- [x] In game (FS25 1.25.1.0, single player, StateLedger on), this change alone against development: the HUD rows, both PDA screens, the next-step tip, the consultant and both dialogs match the ground after real sowing, growth and a reload. No stress builds without #254, as expected.
- [x] Contract fields: this build's live read and consultant name matched the ground on two contract fields in game. The check on the combined build before the split (`51900c5`, 2026-12-04) passed 12 of 12, with the stress rows that need #254, and showed that the game's own copy can go stale on a contract field too.
- [~] Not proved: multiplayer, a merged block of fields in game (offline tests only), a field with two crops, a real failed read (the "?" was shown in game only with a forced failed read).

## 2026-12-05: drought stress builds up in the game (#254)

- [x] Drought stress now builds up in the game. Before, the hourly stress stopped at its first line, because the game has no mission field manager, so no field took stress and no harvest was cut. Now a dry crop in its critical window gains stress each hour, and the harvest cut follows it up to the yield cap.
- [x] The consultant and dialog field lookups and the Courseplay field match read `g_fieldManager.fields`.
- [x] Tests: new bar `SCS-254-field_manager_entry_test.lua`, 19 of 19 (development passes 5 and fails 14); battery `tools/test/mutate_scs254_field_manager.py`, 8 of 8 killed; full suite 3416 assertions, 0 failed, 85 files.
- [x] In game (FS25 1.25.1.0, single player, StateLedger on), this change alone against development: stress builds on unowned fields, on two contract fields and on an owned field, and is kept through a save and a reload; a real combine pass on a stressed wheat field took the yield cut (3% at stress 0.11). Development builds no stress in the same runs.
- [x] Contract fields, on the combined build before the split (`51900c5`, 2026-12-04): 12 of 12 in-game checks passed (6 of them set-up rows), with stress on a borrowed-vehicle contract field and on an own-equipment contract field.
- [ ] Do not release this without #256. Alone, an owned field is judged on the crop the game last refreshed: in game one owned field reached stress 0.997 while its crop on the ground had left the window, and a cultivated field went on taking stress.
- [~] Not proved: multiplayer, a harvest on a contract field, a mission vehicle at the harvest.

## 2026-12-05: saved moisture cells keep negative coordinates (#269)

- [x] A field whose moisture cells have a negative map coordinate keeps its moisture and its cells over a save and reload. Before, the load dropped those cells and the next save wrote the field without them. Where the relief pass makes cells, the load after that put the field back at its season start value (50% to 70%). A field across x = 0 or z = 0 lost the cells on its negative side. On Zielonka, 25 of the 30 fields with cells had a negative cell. The cell parser now reads the minus sign that the save writes.
- [x] Tests: new bar `SCS-269-negative_cell_coords_test.lua`, 32 of 32 (development passes 13 and fails 19), through the StateLedger and career XML paths; battery `tools/test/mutate_scs269_negative_cells.py`, 6 of 6 killed; full suite 3525 assertions, 0 failed, 87 files, on development with #266 and #267 (with the FS25_TimeGuard sibling checkout).
- [x] In game (FS25 1.25.1.0, macOS, single player, Zielonka, save, reload, save, reload): with StateLedger, this branch kept the moisture and cells of all 25 fields with a negative cell, and of the 5 control fields (16 of 16 checks); development lost the cells of all 25 at the first reload and put them back at 0.5, the start value in that save, at the second (6 of 16 checks failed). Without StateLedger, on #268's own file, the same: 16 of 16 with this fix, 6 of 16 failed without it.
- [~] Not proved: multiplayer (the cells stay on the server), a dedicated server, the moisture map (TRUTH mode, where the cells are only migration data).

## 2026-12-05: field data survives a save without StateLedger (#255)

- [x] Without StateLedger, a save now keeps field moisture, drought stress, the irrigation schedules, the HUD flags and the consultant row. Before, FS25 1.25.1.0 gave the save hook no XML file, so nothing was written and every load started from the defaults. The data now goes to the mod's own file, `cropStressData.xml`, in the savegame folder, at every save, with or without StateLedger. A new career never reads a file that an older career left in the slot folder.
- [x] The StateLedger path is not changed: the ledger copy is still built, delivered and staged as before, and applies last. With the ledger, the own file is the safety copy, so removing the ledger later loses nothing.
- [x] The StateLedger bridge log lines now name `cropStressData.xml`, the file that the data goes to. Before, they named `careerSavegame.xml`, which gets no data in FS25 1.25.1.0.
- [x] Tests: new bar `SCS-255-own_save_file_test.lua`, 133 of 133 (development passes 57 and fails 55, 3 of the fails are test groups that stop with an error); battery `tools/test/mutate_scs255_own_save_file.py`, 20 of 20 killed; full suite 3626 assertions, 0 failed, 87 files, on development with #266 and #267 (with the FS25_TimeGuard sibling checkout).
- [x] In game (FS25 1.25.1.0, macOS, single player, one copy of a test save for each build): this branch passed 34 of 34 checks in six loads, without StateLedger, with it, with it added, removed and added back. Development lost moisture, stress and schedules on a load without StateLedger (10 of 10 checks failed, also after the ledger was removed) and passed 6 of 6 with it.
- [~] Not proved: multiplayer, a dedicated server, a new career in a used slot (unit test only), consoles.

## 2026-12-08: a Courseplay driver on a dry field shows in the alert (#283)

- [x] With Courseplay loaded, the crop stress alert for one of your fields is followed by a line with the number of Courseplay drivers on that field, and the field number. Before, the line never showed.
- [x] Tests: new bar `SCS-283-courseplay_field_match_entry_test.lua`, 22 of 22 (development passes 12 and fails 10); battery `tools/test/mutate_scs283_courseplay.py`, 15 of 15 killed; full suite 3514 assertions, 0 failed, 87 files. The Courseplay row of the #254 bar and its mutant M5 are retired: the match no longer reads the field list (#254 bar 18 of 18, battery 7 of 7).
- [x] In game with Courseplay 8.1.0.3 (FS25 1.25.1.0), one driver on one owned field: development 5 passed 3 failed, this change 8 passed 0 failed.
- [~] Not proved: multiplayer; two drivers; a driver farther than 75 m from the field label point (unit test only).

## 2026-12-07: the Rainstar writes the water it throws (prerequisite of #273 to #276)

- [x] The Rainstar puts the litres it throws into the soil one time. Each moisture cell under its sector gets the share that lands on the field part of the cell, in one write. Before, parts of the throw got the water up to 7 times (1.75 times in total on 10 m cells, 7 times on 20 m cells), and on the 2 m moisture map only 7 % of it landed, in 24 dots.
- [x] The wetted sector stays on one area, on the side where the jet lands. Before, it turned with the gun through 218 degrees and was centred 180 degrees from the jet.
- [x] A full cell no longer makes the field value drift above the mean of its cells (pivots, drip lines, the sprayer and the Rainstar).
- [x] A field shows as irrigated by a Rainstar only when water reached it.
- [x] Tests: new bar `SCS-T7-rainstar_cell_writes_spec_test.lua`, 129 of 129 (development passes 28, fails 57, then stops with a Lua error); battery `tools/test/mutate_scs_t7.py`, 41 of 41 killed; full suite 3622 assertions, 0 failed, 87 files.
- [x] In game (FS25 1.25.1.0, single player, 2 km map, 10 m cells and the 2 m map), this change against development: written / litres 1.0000 on cells and on the map (development 1.7540 and 0.0702), no cell written twice in a tick, the same cells on every tick while the gun turns 109 degrees, the jet and the work area on the sector axis within 1 degree. Two Rainstars cost 0.12 ms (cells) and 1.19 ms (map) for each 500 ms tick.
- [~] Not proved: multiplayer, a dedicated server (the gun is found by its i3d mapping, which the server loads; offline test only), an 8 km map (20 m cells; offline test only).
- [ ] Known, not in this change: the field value is the mean of the cells that exist, not of the field's ground, so the cells under one Rainstar set the value of a flat field. While the player sleeps, one Rainstar tick empties the tank.

## 2026-12-03: drought windows on stem extension to grain fill (#251)

- [x] A drought in late spring and early summer now costs cereal yield, and a drought in July and August costs soybean and sunflower yield. Autumn wheat, barley and canola no longer take drought stress in winter, and oat and sorghum no longer take it when ripe.
- [x] The changed windows are spans of growth-state names, resolved to the numbers of the loaded fruit type, so a map that renumbers or skips states still meets them. A fruit type without the names uses the base-game numbers, with one log line.
- [x] Tests: new bar `SCS-251-drought_windows_spec_test.lua`, 40 of 40; battery `tools/test/mutate_scs251_drought_windows.py`, 13 of 13 killed; full suite 3533 assertions, 0 failed, 87 files, on development with #266 and #267.
- [x] In game (FS25 1.25.1.0, single player, real growth from a direct-seeding call in early autumn to mid summer, moisture held at 0.10 for the test): 10 of 10 checks pass on this build; development with #266 and #267 fails the 6 window checks.
- [~] Not proved: multiplayer; a map with other state names (the fallback is tested offline only).
- [~] Not changed: rice (its paddy water is the engine's own; its window still holds its ripe state), sugar beet, pea, the vegetables, grass, forage crops, poplar, long-grain rice.
## 2026-12-09: stress resets when the next crop or regrowth starts

- [x] The hourly accrual remembers the growth state it last read on each field. Stress clears when the field leaves a cut, rolled-cut or withered state for a lower state: the next crop sown on the stubble, or grass regrowing after a cut. A new crop type and bare ground already cleared it and still do.
- [x] Every other drop keeps the stress. Sugar beet and potato go from their prepared state down to their cut state while they are harvested (sugar beet 11 to 10, potato 9 to 8), and the base game knocks uncut harvest-ready grass back from 4 to 3 in late autumn. Neither starts a new crop.
- [x] The stress stays on the stubble until the next sowing, the regrowth or bare ground, so every pass of one harvest takes the same yield cut. The HUD and PDA show the old crop's stress on the stubble until then.
- [~] Known limits: the mod reads one point of each field, so a grass field mowed in parts across a growth period resets when that point regrows (#278). The remembered state is not saved, so a crop sown on the stubble before the first hourly read after a load keeps the old stress.
- The in-game check is the TESTING row for this change.

## 2026-12-06: a combine header loaded from the savegame takes the drought loss (#271)

- [x] A header that the savegame loads now takes the drought yield loss, the same as a header bought or spawned after the start. Before, the hook never reached the pointer that the work area of a saved header calls, so after one save and reload no header of the player took the loss.
- [x] One cut pass takes the loss one time, also with more than one wrapper of this mod in the chain, and with another mod's wrapper on the same pointer.
- [x] Tests: new bar `SCS-271-saved_header_harvest_entry_test.lua`, 23 of 23 (development passes 9 and fails 13; one group stops there); battery `tools/test/mutate_scs271_saved_header.py`, 8 of 8 killed; full suite 3516 assertions, 0 failed, 87 files.
- [x] In game (FS25 1.25.1.0, single player, stress forced to 1.0 on the test segment): on `development` the saved header kept its full yield (stressed/control 1.012, no wrapper pass) while a spawned header gave 0.714 and a header bought in the shop 0.702; on this branch the saved header gave 0.739, spawned 0.728, bought 0.746 (expected 0.70); a second harvest after this build saved and loaded again gave 0.724; with Soil Fertilizer on 0.724, 0.691 and 0.758. The log has one reduction line per cut pass. A test-only build that cuts twice gave 0.496, and the check failed it. StockGuard refused to load in the test save, so it is not tested in game.
- [~] Not proved: multiplayer, a contract harvest (merge #263 first or with this), a second savegame in one game process, StockGuard in game.

## 2026-12-03: heat and frost stress at sensitive growth stages (#248)

- [x] Heat and frost now cost yield next to drought. Heat builds up at flowering from the measured temperature, at half rate on wet ground. Frost builds up after 2 hours in a row at or below the threshold of the current stage. The harvest keeps `max(1 - Max Yield Loss, drought keep x heat keep x frost keep)`, so Max Yield Loss stays the maximum combined loss. No temperature reading gives no heat or frost stress.
- [x] Wheat, barley and maize have stage tables (state-name ranges, resolved per fruit type). Other crops get no heat or frost stress.
- [x] Heat and frost read the crop and the stage on the ground now, through the same live read as drought stress (#256).
- [x] Tests: new bar `SCS-248-heat_frost_stress_spec_test.lua`, 134 assertions; battery `tools/test/mutate_scs248_heat_frost.py`, 57 of 57 killed; full suite 4093 assertions, 0 failed, 94 files (2026-12-10, after the cold review: heat and frost reset on a same-fruit restart, and mission and NPC land takes heat and frost but not drought).
- [x] In game (FS25 1.25.1.0, single player, on development with #266 and #267): at set growth states with a test-only temperature pin, 13 of 13 checks (development 6 of 13); with StateLedger, heat and frost came back after a save and a reload (7 of 7). With StateLedger on, maize sown by a real planter on an owned field and grown by the game from period 2 to period 8. The crop reached its frost span (period 3) and its heat span (period 6) on the live read, and took frost and heat under a test-only temperature pin. No heat on a crop outside its heat span.
- [~] Not proved: multiplayer; a harvest with a combine; wheat and barley in their spans in game (the wheat did not grow past state 2 in the test).
## 2026-12-03: crop water use follows the crop and its growth stage (#249)

- [x] The transpiration half of each hour's water loss now follows the crop and its growth stage (FAO-56 basal crop coefficient, Kcb). A fallow or harvested field loses only soil evaporation. A freshly sown crop uses little water, a crop at full cover slightly more than before, a ripe crop less again. Crops with no listed Kcb (grass, alfalfa, clover and the other forage and perennial crops) keep the old rate. The moisture forecast uses the same split.
- [x] Kcb reads the crop and the stage on the ground now, through the same live read as drought stress (#256). On the player's own fields the game keeps an old copy of the crop; Kcb never reads that copy.
- [x] Tests: new bar `SCS-249-crop_water_use_spec_test.lua`, 109 assertions (7 of them for the live read; the held-state read fails those 7); battery `tools/test/mutate_scs249_kcb.py`, 29 of 29 killed; full suite 3602 assertions, 0 failed, 87 files, on development with #266 and #267.
- [x] In game (FS25 1.25.1.0, single player, on development with #266 and #267): a water-loss A/B over 6 dry hours gave 0.50 (no crop), 0.61 (sown maize) and 1.075 (full maize) of the old rate, where development gave 1.0 on all three (8 of 8 checks against 5 of 8). With StateLedger on, maize sown by a real planter on an owned field and grown by the game from period 2 to period 8. Kcb followed the ground stage at all 14 reads and in all 302 moisture hours on the two watched fields; the maize field took 5 Kcb values (0.15 to 1.15). The held field state stayed at the load (no crop), so it would have given another Kcb at all 14 reads.
- [~] Not proved: multiplayer; the forecast in game.

## 2026-12-06: mowed grass takes the drought loss that the screen shows (#262)

- [x] A mower cut of grass is reduced by the field's drought loss, the "Est. yield loss" that the HUD and the PDA show (`1 - stress x maxYieldLoss`). This is true for a mower from the savegame and for a mower bought or spawned later. The loss is inside the engine's own mower cut (the harvest multiplier), so the windrow, a mower's own tank, bales and silage all follow it.
- [x] Ships live, with no release-gate row (R-106, 2026-12-10, on #277). An earlier version of this PR locked it behind a `forage_mower_loss` row until the water model ships; that row is removed.
- [x] A cut on mission or NPC land (a field with no owning farm) takes no loss, checked at the cut itself, as the cutter does.
- [x] Grass only. Alfalfa and clover (map and mod crops) wait for their normal-year check on the water model.
- [x] Tests: new bar `SCS-262-mower_drought_loss_entry_test.lua`, 71 of 71 (without the 2026-12-10 change it fails 5 rows); battery `tools/test/mutate_scs262_mower_loss.py`, 19 of 19 killed; full suite 4008 assertions, 0 failed, 94 files.
- [x] In game (FS25 1.25.1.0, single player, stress set to 1.0 on a test segment against stress-0 segments): a mower from the savegame, a spawned mower and a mower bought in the shop each gave 0.70 of the litres per cut area (development: about 1.0); after a save and reload 0.70; with Soil Fertilizer 0.70; with Precision Farming 0.70; with the gate locked about 1.0 (that gate no longer exists, R-106). A direct-cut forage header takes one reduction (the cutter's), not two.
- [~] Not proved: multiplayer; a contract mowing job; alfalfa and clover (no map on the test machine has them); the size of a real loss in normal play (it needs the water model).

## 2026-12-06: a grass field mowed in parts keeps one drought stress per part (#262, #278)

- [x] When a grass field is mowed in parts across growth periods, each part keeps its own drought stress: a mowed strip starts its own regrowth cycle, standing grass keeps its stress until it is cut, and each cut takes the loss of the part it cuts. Before, the stress hour read one point of the field, so mowing round that point and sleeping past a period end could remove the loss of the whole field (with the #264 reset), or a regrown strip was charged the old cycle's stress again.
- [x] The HUD, the PDA and the published stress show the loss of the parts that are ready to cut. A fully mowed field shows 0 at the next game hour.
- [x] Mowers, direct-cut headers and mulchers mark the cut cells. The parts are saved on both save surfaces. Behind the same release-gate row as the mower loss.
- [x] Tests: new bar `SCS-262-part_mowed_field_entry_test.lua`, 57 of 57; battery `tools/test/mutate_scs262_part_mowed.py`, 20 of 20 killed (the first mutant is the mower hook without this change); full suite 3617 assertions, 0 failed, 88 files.
- [~] Not proved: multiplayer; alfalfa and clover; a real drought before the water model.
- [x] 2026-12-08: fixed a wrong charge of this change: a pass that reached the field label before the centre of the label's 4 m cell gave some cuts no loss. Tests now: bar 63 of 63, battery 24 of 24, full suite 3623 assertions, 0 failed, 88 files. In game: the label strip and the direct-cut header cases, all label strip cuts reduced.
- [~] Known, not fixed (found offline): a cell marked only for its label point can lose its mark, or later charge the standing grass at its centre with the cut part's stress.
## 2026-12-09: irrigation schedules are saved under the pivot's unique id (#265)

- [x] A schedule was saved under placeable.id, a run-time id that can change between loads, so a load could miss the pivot and leave its schedule at the default. The save now also writes the placeable's unique id, which the game keeps across loads: `irrigation.system#uniqueId` in the XML file, `uniqueId` in the state table that StateLedger and the own save file carry. The load finds the pivot by it and activates the live id.
- [x] A saved unique id must match exactly. If no pivot has it (the pivot was sold) nothing is restored, so a schedule never lands on another pivot that took over the old run-time id.
- [x] Saves written before this change have no unique id and restore by the run-time id they were saved under, as before. They keep the old fault until the first save with this change writes the unique id.
- [x] Tests: a new bar goes through main.lua's entry and the real save and load paths, 113 of 113 (development fails 68 of its rows); a battery of 9 mutants, all killed.
- [~] In game (owed): the TESTING row for this PR.
- SaveLoadHandler.lua is already over the 1,500-line file rule and this adds about 40 lines. Splitting it is its own item.

## 2026-12-10: partial watering raises the field moisture by the water applied (#282)

- [x] Each field with cells now has a background value for the ground that has no cell. A new cell starts from the background, ground with no cell reads it, and the field value is the mean of the cells and the background, each weighted by its area inside the field (the engine's `field.areaHa`). Before, a new cell started from the mean of the other cells and the field value was the mean of the cells alone, so one Rainstar pull or one Irrigate Now moved the field by several times the water applied.
- [x] The hourly step, rain, snow melt, scheduled irrigation and a field-wide set move the background and every cell by the same amount. The daily spread moves water among the cells only, so the water of a strip stays in the strip. Water past the 1,000 cell cap goes to the ground with no cell, no longer to a carry that the zone store never spent.
- [x] Old saves keep their wet cells and use the saved field value as the background. A multiplayer client with the zone store reads the field value the server sent, not its own relief cells. Units, ranges and the `getMoisture` signature do not change.
- [x] Tests: new bar `SCS-282-field_background_entry_test.lua`, 120 assertions (on development it fails 55 rows, and all six cases of the issue table); battery `tools/test/mutate_scs282_field_background.py`, 23 of 23 killed; full suite 4350 assertions, 0 failed, 97 files.
- [x] In game (FS25 1.25.1.0, single player, a 2.03 ha field, 50 cells of 20 mm written through the water door): on development the field mean rose 89.98 mm for 4.93 mm applied (ratio 18.2) and a far point went from 0.40 to 0.616; on this branch 4.93 mm (ratio 1.000) and the far point stayed 0.400.
- [~] Not proved: multiplayer, the 2 m moisture map, a real Rainstar pull and Irrigate Now in game, save and reload of the background in game.

## 2026-12-10: field water in millimetres with real daily demand (#273, part A of #261)

- [x] The field moisture value now holds plant-available water: 0% is the wilting point, 80% is field capacity and 100% is saturation, linear in millimetres by the soil (loamy sand 90 mm, loam 155 mm, clay 160 mm at field capacity for the top 1.0 m, FAO-56 Table 19). Water above field capacity drains in one to three real days.
- [x] Rain is 2.3 mm an hour at full rain scale (none in hail or snow hours). Crops take FAO-56 reference evapotranspiration (Hargreaves, from the day's temperature window and the sun at the map's latitude) times the crop split of #249: almost nothing at night or in winter, about 5 mm a day for maize at full cover in midsummer. Peoria, Illinois is the reference climate.
- [x] One game month moves one real month of water at every days-per-month setting: rain, demand, drainage, placed irrigation and its cost, finite source water and its refill, Irrigate Now, and the daily settle. Vehicles carry real litres (1 L per m2 = 1 mm); the sprayer's x5 is gone.
- [x] Irrigate Now is drawn and charged like one running game hour. The evapotranspiration setting and the difficulty's evaporation factor are gone; difficulty keeps its stress multiplier.
- [x] A save from before this change resets each field's water once to the season start, and its saved crop stress to 0. The ground with no cell (#282) is reset with the cells.
- [x] No release gate: the water model is live when it merges, part by part. Part A alone makes maize, soybean, sunflower and potato lose 26 to 29 percent in a normal year (offline simulation, see the PR); the maintainers know.
- [x] Tests: new bar `SCS-273-*` (6 files, 227 assertions); the #281 and #282 bars moved to mm; whole game year against the reference simulation within 0.02 of each monthly mean; batteries `tools/test/mutate_scs273_*.py`; full suite 4567 assertions, 0 failed, 103 files.
- [~] Soil Fertilizer: its establishment-failure threshold must stay above field capacity (0.8) and its leaching changes with wetter soil. That check is on the Soil Fertilizer side, not in this change.
- [~] Not proved: multiplayer, a southern map, the HUD and PDA showing mm.

## 2026-12-10: crop water use slows as the soil dries, FAO-56 Ks and Kr (#274, part B of #261)

- [x] A crop now takes less water as its root zone dries: transpiration is Ks x Kcb x ET0 (FAO-56 eq. 84). Bare or lightly covered ground evaporates only from its top 10 cm: soil evaporation is Ke x ET0 with Kr (eq. 71 to 77), about 19 mm on loam, then it nearly stops. A fallow or stubble field keeps its deeper water in summer; before, it lost half of the reference demand all summer.
- [x] This replaces the half and half split of #249 (soil half 0.5 x ET0 always, transpiration half 0.5 x Kcb x ET0). Full-cover maize at a wet surface now uses 1.20 x ET0 (was 1.075 x ET0). The Kcb table of #249 is kept and gains each crop's height, root depth and p (FAO-56 Tables 12 and 22); grass, alfalfa and clover now have rows and regrow after a cut.
- [x] Two layers: every crop uses the top 1.0 m, the value Soil and FarmTablet read (0 to 1, unchanged). Maize, soybean, sunflower, wheat, barley, canola, alfalfa and the other crops whose Table 22 depth reaches 1.3 m also use a 0.5 m lower layer, one value per field. Drainage fills the lower layer first. Potato and sugar beet use 1.0 m.
- [x] Ks and Kr are integrated over each tick, so a long sleep takes the same water as the same hours one by one. On the value map the stress range is split into 8 bands, each counted and changed with one filtered call.
- [x] The HUD and the PDA show the root-zone water in mm; the consultant says when the topsoil is dry but the subsoil still supplies the crop. `getFieldWater` also returns `lowerMm`, `rootZoneMm`, `ks` and `stressPoint` (new fields; the old ones are unchanged). Each field leaves its potential and actual transpiration and Ks of the tick for part D.
- [x] Multiplayer: the server computes; the join event and the hourly push carry the new values, with a small new event when NetworkSync is not installed.
- [x] Tests: new bar `SCS-274-*` (5 files, 310 assertions; with `src` reverted to the part A tip, 77 rows fail across 11 files); battery `tools/test/mutate_scs274_water_ks.py`, 50 of 50 killed; full suite 4875 assertions, 0 failed, 108 files.
- [x] Yield effect, stated plainly: summer crops on loam lose water faster than their roots can replace it in a dry spell, so the offline simulation of the whole model (parts A to D) gives 16 to 24 percent yield loss in a normal year for maize, soybean and sunflower and 16 to 17 percent for potato (FAO-56 root depths). The maintainers accepted this on #274. Silt loam would give maize 8 to 11 percent; a soil-texture change is the later fix.
- [x] Multiplayer clients get the server's surface-layer depletion (De) in the join event, the hourly event and the NetworkSync block, so the moisture forecast strip shows on a client and equals the server's. A client with no De for a field shows no forecast.
- [~] Not proved: multiplayer, the 2 m moisture map with a real engine beyond the in-game run below, a southern map.

## 2026-12-10: winter water from snow, snow melt and frozen ground (#275, part C of #261)

- [x] One snow pack for the whole map, in mm of water. Each snow hour adds 0.34 mm x the snow scale per real hour; above +1 C the same water counts as rain. The base maps have no rain slots in winter, so snow hours carry the winter's rain too (Peoria, Illinois, gets about 165 mm in December to February; the model gives 46 to 51 mm per real month at 3 to 28 days per month).
- [x] The pack melts by a degree-day rule, 3.0 mm per C per day above 0 C on each real hour's temperature, and loses 0.4 mm per real day while it covers the ground. The melt goes into each field like rain. Under snow, soil evaporation and transpiration stop.
- [x] Frozen ground follows the LISFLOOD frost index (Molnau and Bissell form, snow insulation, cap 57, frozen above 56). While the ground is frozen no water enters any field: rain, melt and every irrigation path run off (the irrigation is still paid for), and evaporation, transpiration, drainage and the daily spread stop.
- [x] Every flow uses the real hours of the tick, so a game month holds a real month of winter at every month length. A sleep or time skip takes its snow hours and temperatures from the forecast, not from the slot where it started.
- [x] Crop Stress owns frozen ground and publishes `getSnowWater()`, `isGroundFrozen()` and `getFrostIndex()`; they return nil when Crop Stress is off or not ready. Soil Fertilizer reading `isGroundFrozen()` is its own change after this one.
- [x] The HUD and PDA show "Snow water NN mm", "Ground frozen: water runs off" and "Soil refilling from snow melt". The pack and the frost index are saved on both save paths, and sent to clients at join and on change. A map with no snow slot adds no snow water and logs one line.
- [x] Tests: new bar `SCS-275-water_snow_entry_test.lua` (through the mission's hourly tick, `applyWaterAtCell`, the heat simulation, both save surfaces, the join hook and the event) and `SCS-275-water_snow_spec_test.lua` (the model itself, against an independent run), 197 assertions; on part B's tip neither file can load (no `src/WinterWater.lua`). Battery `tools/test/mutate_scs275_water_snow.py`, 53 of 53 killed; full suite 5074 assertions, 0 failed, 110 files.
- [ ] Ships live with no release gate (decided on #275). The winter soil water rises and the loss of winter crops and, at long months, of summer crops falls; see the PR body for the measurement.
- [~] Not proved: multiplayer; a cold custom map; Soil Fertilizer reading `isGroundFrozen()`.

## 2026-12-10: drought loss from the crop's real water shortfall, FAO-33 Ky (#276, part D of #261)

- [x] The drought loss of a crop is the FAO-33 yield response to the water it did not get: the window's Ky times the share of its potential transpiration that the soil did not give during its drought window (part B's Ks), at most Max Yield Loss. The moisture thresholds, the per-hour rates, the extra divide below moisture 0.30 and the 15 / days-per-month factor of #260 are gone from the drought path. The loss does not depend on the month length: part A's millimetres already follow it.
- [x] The loss is set while the window runs and stays to the harvest. Rain or irrigation inside the window lowers it. The first 100 mm of the window count as a full window, so a few dry hours read small. Nothing builds while growth is disabled. Rice and long-grain rice take no loss of this kind (paddy crops).
- [x] Max Yield Loss is a ceiling only. Difficulty, world events and the Soil Fertilizer nutrient factor act on each hour's shortfall. The Critical Threshold setting no longer touches yield: it sets the soil-water alerts outside a crop's window, and has its own group in the settings panel. Inside a window the consultant alert follows Ks (WARNING below 1, CRITICAL below 0.5).
- [x] Every window Ky has a basis in the code: 10 crops from FAO-33 stage values, 5 from the FAO-56 seasonal value, grass from the forage rule, rice none, and 17 crops with no FAO-33 value are ESTIMATES (listed in the PR). The bar `SCS-276-ky_sources_spec_test.lua` holds the source rows.
- [x] Land with no owning farm (mission and NPC land) shows no loss and takes no cut, but its sums run, so a field sold in a drought and bought back carries its window's loss. The warnings and cut-offs that read `fieldStress` now read the loss, so the Max Yield Loss setting does not move them; each keeps its value at the factory cap.
- [x] Tests: see the PR body. [~] Not proved: multiplayer; Market Dynamics must read the loss in percent (its own change, filed on its side).

## 2026-12-13: the irrigation dialog names each Performance figure one time
- [x] The Performance block of the irrigation schedule dialog read "Flow Rate  Flow Rate: 0.040/hr", "Efficiency  Efficiency: 80%" and "Est. Cost  Est. Cost: $12/hr": a label cell stood before each value cell, and the value text carries its own label in all 26 languages. The three label cells are gone; each value cell takes its label's column and the column's width, so long translations (Danish "Estimerede omkostninger: ...") fit (estimate).
- [x] No translation changed. The hidden wear row is unchanged.
- [x] Tests: new bar `tools/test/irrigation-performance-labels.mjs` (it runs the real dialog code through onOpen against the real XML and translation files), 203 of 203 (development fails 83 rows, 78 of them a figure named twice: 26 languages x 3 figures); battery `tools/test/mutate_scs_irrigation_labels.py`, 15 of 15 killed; full suite 4614 assertions, 0 failed, 100 files.
- [x] In game: an automated A/B opens the dialog through the mod's own entry on a test system and reads the cells the engine built from the XML (result in the PR).
- [~] Not proved: the layout seen on a screen; the text widths are an estimate, not a font measurement.
## 2026-12-13: the moisture list shows the whole crop name or "...", and the footer hint covers no row
- [x] A row label that fits its column shows whole. A longer label ends in "..." and stays clear of the bar. It is measured and cut the way the base game HUD cuts a text (`Utils.limitTextToWidth`). Before, a byte count guessed from the text height cut most names short with no mark ("Fallo", "Parsn"), and on a narrow pane it could split the 2-byte middle dot of the label. The stress mark " !" always shows.
- [x] The footer hint (and the edit hint) has its own band under the rows. Before, it drew on the last row. The panel is 0.012 taller at scale 1; the draw, row select, drag, corners and edges all use the same height.
- [x] Tests: new bar `SCS-HUD-crop_label_footer_entry_test.lua`, 35 of 35 (development fails 15 rows); battery `tools/test/mutate_scs_hud_crop_label_footer.py`, 15 of 15 killed; full suite 4649 assertions, 0 failed, 101 files.
- [~] Not proved: in game with the real font (the bar measures text with a stated width model, not the font).
## 2026-12-12: one crop read per field per hour (perf)
- [x] The hourly tick read each field's crop from the ground up to three times in the same frame (soil moisture, drought stress, heat and frost). `CropStressManager:onHourlyTick` now opens a read scope around the two hours and each field is read once, a point the engine cannot read included; outside the tick every read goes to the ground as before. A scope left open by an error ends with its frame.
- [~] Not covered: multiplayer, other maps.
## 2026-12-12: config/cropStressDefaults.xml marked as documentation
- [x] `config/cropStressDefaults.xml` is not loaded by anything (no script, modDesc.xml entry or build step reads it; `git grep cropStressDefaults` finds only comments). Its header said it was the mod's read-only default configuration and that player preferences are saved to `cropStressConfig.xml`, which no code writes (the mod saves to `cropStressData.xml`). The header now says it is documentation only and names the files that hold the running values. The file is kept, not deleted: `CropStressModifier.lua`, `TODO.md` and the SCS-T1 mutation script refer to it as the documentation table, and the open water-model PR #293 edits it.
- [~] No code runs differently (comment-only change in an XML file); not tested in game.
- [ ] The simulation, HUD, difficulty, alerts, soil type and season sections of the file are older than the constants in `src/`; refreshing or removing them is a separate item.
## 2026-12-12: missing translation keys
- [x] `cs_irr_no_water_source` was defined in no translation file, so Irrigate Now on a pivot with no water source showed `Missing 'cs_irr_no_water_source'`. The Soil table headers `sf_pda_col_weeds`, `sf_pda_col_pests` and `sf_pda_col_disease` (XML and `RfPdaMenuPage.lua`) were missing the same way. All four are now in `translation_en.xml` and every other file. 17 translation files missed 36 keys and 8 missed 3 keys that English defined; each now has the English lines in a marked block at the end (no language is translated by this change).
- [x] New `tools/test/l10n-check.mjs` (run by `npm run all`): every literal key used in code or XML is defined in English (base-game `button_`, `configuration_` and `unit_` keys excepted), every file has every English key, no key in a file that English lacks, no duplicate names. On development it reports 29 problems; on this branch 0. Keys passed through a variable are not checked.
- [~] Not proved: in game (translations only, the harness cannot read a file's text).
- [ ] The other languages still show English for these keys until they are translated.

## 2026-12-19: the field row shows an idle pivot's schedule (#305)
- [x] The Esc field row's Status line read "Covered - no schedule" for a pivot that was switched off between its windows, because the line read the schedule through `getIrrigationSchedule`, which answers nothing for an idle system. It now falls back to the covering system's own schedule, the same one the PIVOT card shows, so the line reads the hours and days with "Rate off". On a merged patch it looks at the pivots over every field of the patch, not only the first, and an active pivot is read before an idle one. `getIrrigationSchedule` is unchanged and its comment now says so.
- [~] Not proved: in game (the bench test drives main.lua and the guest's own `onShow`).

## 2026-12-19: a field that takes drought stress stops showing Healthy (#294)

- [x] The HUD row bar, the Crop Moisture PDA (rows and counts) and the RF PDA page (rows and glance counts) show Warning, not Healthy, while the mod is putting drought stress on the field this hour: the live crop is inside its window and the moisture is under that crop's threshold (`CropStressModifier.lua` `processFieldStress`). Before, they used the fixed bands (0.40 and 0.25) with no crop, so a potato in its window at 0.48 (threshold 0.55) took stress and showed green.
- [x] Warning only, from the crop rule. Critical stays the soil band (below 0.25). No new number. Decided on #294 (R-139).
- [x] Not changed: the 5 day forecast bars and the moisture map (a soil view with no stage per day), and the consultant alerts. The HUD comment that said the colour equals the consultant's alert level is corrected: a crop in its window below its threshold now shows yellow while the consultant stays silent.
- [x] One rule function, `CropStressModifier.droughtRuleActive`, is the only place that says "stress builds at this moisture". Part D (#276, PR #293) replaces the threshold with the transpiration shortfall: only that function changes, not the screens.
- [x] Tests: new bar `SCS-294-status_follows_crop_entry_test.lua`; battery `tools/test/mutate_scs294_status_follows_crop.py`.
- [~] Not covered: a grass field mowed in parts (#262, `ForageLedger`) keeps the soil band: its stress is per part, and the screens do not read the parts. They show no Warning there that no stress backs.
- [~] Not proved: multiplayer client (the crop read is the one the PDA next-step line already uses); FarmTablet's irrigation app has its own colours and was not checked.

## 2026-12-22: the pivot and schedule events resolve the sender through the engine only (#298)

- [x] `CropStressPivotRemoteEvent` and `CropStressScheduleSyncEvent` worked out the sender's farm with a chain: the connection's player farm, the user's farm, the manager's `getLocalFarmId` (which ends in `return 1`) and the mission's player. A player on the spectator farm (farm 0, for example one who has just joined) failed the first two steps and the third answered 1, so that player could start, stop and switch to manual mode any farm 1 pivot, work a standalone Reinke's door, power and spray, and rewrite farm 1's schedules, with farm 1 billed every hour the pivot ran. Both events now resolve the sender with `IrrigationManager:resolveRequesterFarmId`, the engine's `getFarmId(connection)` and nothing else, as Irrigate Now and the rain key already do; nil and farm 0 are refused.
- [x] Tests: new bar `SCS-298-event_sender_farm_test.lua` (35 rows, 20 fail on development); battery `tools/test/mutate_scs298_event_sender_farm.py` 12 of 12 killed. `scs191_events_run_from_readstream_test.lua` models the sender with the engine's `getFarmId` in its pivot and schedule fixtures.
- [~] Not proved: in game with a real spectator on a dedicated server.
- [~] Not part of this change: `getLocalFarmId` still answers farm 1 for the HUD and menus of a spectator and of farm 2 and up (the second part of #298); the owner the events compare with is still the one stored at placement, and a row with no placeable has no owner compare in the pivot event (#299).

## 2026-12-22: the schedule, rain key and pivot events compare the sender with the live owner (#299)

- [x] Each irrigation system stores `ownerFarmId` once, when it is registered. The schedule event and the rain key command compared the sender with that stored value, so after a pivot changed hands with its land the old owner kept control of its schedule and rain key, the new owner was refused, and the bill went to the new owner. The pivot event had no owner compare at all for a row with no placeable behind it. All three now use `IrrigationManager.liveOwnerOf`, the helper Irrigate Now, the hourly plan and the billing already use: the placeable's owner now, the stored id only when no placeable is attached, and farm 0 or "nobody" counts as no owner (#299, item 1).
- [x] Tests: new bar `SCS-299-live_owner_test.lua` (28 rows, 15 fail on development); battery `tools/test/mutate_scs299_live_owner.py` 12 of 12 killed.
- [~] Not proved: in game, selling a field with a placed pivot in multiplayer.
- [~] Not part of this change: the Irrigation Schedule dialog, which on a listen server edits the live schedule row as the hour and day buttons are pressed and opens the first system of any farm with Shift+I (item 2 of #299); `getLocalFarmId` for the HUD and menus (the second part of #298).

## 2026-12-22: the HUD and the PDA read the local farm from the engine (#298)

- [x] The manager's `getLocalFarmId` looked for `g_currentMission.player` (the game never sets it), then for a farm on the user (the engine's user has none), and then answered farm 1. A spectator and every player of farm 2 and up got farm 1's fields in the HUD and the PDA. It now answers the engine's `g_currentMission:getFarmId()` and nothing else; farm 0 and no answer are no farm (nil).
- [x] `isFarmlandOwnedByFarm(id, nil)` is false. It was true for any farmland the owner table does not hold, because nil == nil.
- [x] The PDA's "fields owned" count compared a field `ownerFarmId` that the game's Farmland class does not have (it names it `farmId`), so the count was 0 for everyone. It now uses the manager's owner check with the farmland's id, the same compare the field list uses.
- [x] Tests: new bar `SCS-298-local_farm_id_test.lua` (41 rows, 23 fail on development), started from main.lua's own load and driving the real manager, HUD rows and PDA; battery `tools/test/mutate_scs298_local_farm_id.py` 13 of 13 killed. `SCS-256-live_field_state_entry_test.lua` and `SCS-T1-crop_window_readers_entry_test.lua` give their HUD fixtures a local player farm, the way the engine answers it.
- [~] Not proved: in game as a spectator and as a player of farm 2.
- [~] Not part of this change: the HUD's existing fallback (a farm that owns no tracked field gets the whole tracked list, so a spectator sees that list); `CropConsultant`'s own copy of the helper (it answers farm 1 in single player and reads the same unset player in multiplayer); the Irrigation Schedule dialog (item 2 of #299).

## 2026-12-23: the Irrigation Schedule dialog edits a copy, and opens only the local farm's systems (#299, item 2)

- [x] The dialog's hour and day buttons wrote into the system's live schedule row. On a listen server that row is the server's own, so a press changed the schedule at once, before and without Save, and the ownership check of Save did not undo it. The dialog now edits a copy (`draft`, made when it opens from the system's row) and Save sends the copy through the schedule event, which checks the sender. Closing without Save drops the copy.
- [x] The key and the cross-mod entry (`CropStressManager:onOpenIrrigationDialog`) opened the first registered system of any farm for no id or an unknown id. They now open only a system of the local farm (its placeable's live owner, `IrrigationManager.isOwnedByFarm`): the lowest id of that farm for no id or an unknown id, and nothing for the id of another farm's system. A spectator opens nothing. The dialog itself closes at once for a system that is not the local farm's.
- [x] Tests: new bar `SCS-299-schedule_dialog_copy_test.lua` (50 rows, 18 fail on development) through the real entry, the dialog's handlers, Save and the schedule event; battery `tools/test/mutate_scs299_schedule_dialog_copy.py` 15 of 15 killed.
- [~] Not proved: in game on a listen server with two farms, and the drawn dialog.
