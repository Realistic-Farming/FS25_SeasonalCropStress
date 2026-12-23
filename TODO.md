# TODO: FS25_SeasonalCropStress

> Ecosystem role: **Soil and Crops** · Part of the Realistic Farming connected suite
> Status: FILLED from the ecosystem audit/baseline, kept current.
> Convention: `[ ]` open · `[~]` in progress · `[x]` done · `[!]` blocked. Newest at the top of each section.

## From the ecosystem audit (Arissani)
- [x] SCS-021 drying VPD (2026-08-12): the drying model learns what humidity is. `WeatherIntegration.lua` gains `computeVPDMultiplier` (Tetens SVP, `(vpd/VPD_REF)^0.40` clamped 0.40-2.20 after the exponent) plus three function edits: `getHumidity()` reads WeatherGuard's `getCurrentSky().humidity` + `humidityDefaulted` FIRST (percent normalized once, second return added), `update()` unpacks both, `getHourlyEvapMultiplier()` uses the VPD term only when humidity is live (defaulted = today's formula bit for bit), and `getMoistureForecast()` feeds the helper the drying window whole (`getForecastHumidity(day)`; nil keeps the linear term silently). `csStatus`'s sky line appends "(humidity defaulted)" when the flag is true. 31 assertions in SCS-021-drying_vpd_spec_test.lua. Merged to development in PR #119.
- [x] SCS-036 soil-type publication (2026-08-12): SoilFertilizer's `MaterialWetness` probe now gets an answer. Four edits: (1) `enumerateFields` backfills an existing record with no `soilType` (count includes backfilled records); (2+3) `CropStressMoistureInitEvent` and `CropStressNetworkSyncBridge` stop writing the `"loamy"` placeholder (an absent key is detectable; the placeholder was the same string as a real answer); (4) `CropStressManager:getFieldSoilType(fieldId)` published in the companion read API block with the DERIVED-FROM-FIELD-ID warning header, and SoilFertilizer added to the companion list. Pull-only, nil-never-substitute. SF's existing probe needs no change. 12 assertions in SCS-036-soil_type_publication_spec_test.lua. Merged to development in PR #120.
- [x] SCS-038 priced draw (2026-08-12): irrigation's operational cost varies with the water it actually draws. `IrrigationManager:getEffectiveCostPerHour(system)` returns `operationalCostPerHour / pressureMultiplier` (nil when no source = no run = no charge), with the ROUND-2 LIFT term designed-in and NEUTRAL (`effCost = base/pressure * (1 + LIFT_COEFF * max(0, pivotY - sourceY) / 10)`, `LIFT_COEFF` an XML balance value on both placeable configs at 0.0, heights read once at registration). `FinanceIntegration:chargeHourlyCosts` charges the priced rate and falls back flat on any nil. 13 assertions in SCS-038-priced_draw_spec_test.lua. PR feat/SCS-038 open.
- [x] Strip PrecisionFarmingOverlay.lua: DONE. The PF overlay/integration was removed wholesale (commit 77b3064); zero `PrecisionFarming` references remain in any .lua (verified 2026-07-15). Zero-PF house rule satisfied.
- [x] "Remove the FSBaseMission.draw hook that calls the no-op HUD stub": closed as WRONG PREMISE. main.lua:246 `FSBaseMission.draw` drives the REAL moisture HUD (`CropStressManager:draw` -> `HUDOverlay`), not a no-op stub. Keep the hook.
- [x] Façade WIDENING (B3.2b): DONE. Read-only, nil/neutral-safe getters for the irrigation-ops + economy consumers: `getIrrigationRate`, `isFieldIrrigated`, `getIrrigationSystems` (mutation-safe snapshot, keeps the coveredFields ipairs contract), `getIrrigationSchedule` (active systems only), `getFieldPolygonWorld`, `getCriticalAlertHint`, `getTemperature`, `getEvaporativeDemand`. All delegate to existing subsystem methods; CropConsultant migrated onto the alert-hint getter. Heat-fold SETTLED: `getStress` is moisture-only, SCS-010/013 read the heat pair. Test: `tools/test/facade_readapi_test.lua` (35 assertions).
- [x] Companion read API façade (B3.2): DONE. Formal `CropStressManager:getMoisture`/`:getStress` added + readers migrated (83aef10). B3.3 (remove the `soilMoistureSystem = soilSystem` alias) is BLOCKED, see Blocked section: FarmTablet still reads the alias as its primary moisture source, so it stays until FarmTablet migrates to the facade.
- [x] `getIrrigationCostsEnabled` getter (212ceaa): a nil-safe read of the irrigation-costs-enabled flag, added to the facade for TaxMod's SCS-011 deductible-expense mirror (the first B3.2b consumer, in-game verified).

## Bugs
- [x] A SettingsHub-path setting change reaches clients (MAINTENANCE row 259, 2026-10-07; SCS-023 v2.3 build brief :117): `CropStressManager:applyAuthoritativeSettingChange` broadcasts the validated value once on the server; the panel's and the settings event's own broadcasts go where the owner runs. Bar `tools/test/lua/MAINT-259-owner_broadcast_entry_test.lua` (the hub, event and panel paths from main.lua's own hooks); battery `tools/test/mutate_maint259.py`.
- [x] Map sidebar missing l10n strings (2026-08-18): the legend, average card and info box drew 16 `cs_map_*` keys that existed in no translation file, so the raw key leaked through the overlay's permissive `tr` helper. Fix: all 16 keys (`cs_map_status_*`, `cs_map_density*`, `cs_map_legend_dry/good/wet`, `cs_map_avg_*`, `cs_map_info_*`) added to all 26 language files, and the helper now rejects unresolved keys the engine can hand back (raw key, `$l10n_` literal, "MISSING ..." variants) so a missing key always falls back to English. The legend / average card / info box are also separated by a dedicated 18px card gap.
- [x] F93 CRITICAL: the temperature read was a permanent 15.0. `getTemperatureFromWeather()` probed `env.weatherSystem:getTemperature()`, but there is no WeatherSystem class in FS25 (Environment.weather is a Weather instance), so every probe missed and every heat-driven behaviour was inert while looking healthy. Fix: WeatherGuard first (`g_currentMission.weatherGuard:getCurrentSky().temperature`, the certified temperatureUpdater route), then the certified vanilla `Weather:getCurrentTemperature()` (exists, certified at VehicleSystem.lua:158 + decompile Weather.lua:671-672). Test: `tools/test/lua/weather_temp_f93_test.lua` (8 assertions).
- [x] CRITICAL: the harvest yield penalty had NEVER run. `CropStressModifier.installHarvestHook()` was invoked from `FSBaseMission.onAllVehiclesLoaded`, which does not fire (and is in no reference doc; the old comment citing NPCFavor and CoursePlay as witnesses was false, neither uses it). `Cutter.processCutterArea` was never wrapped, so stress accumulated, displayed and persisted while taking nothing. Certified in-game 2026-07-30 on savegame14: with `csForceStress` at 1.0, litres per area held flat at 0.4 L/m2 before and after. Moved to `Mission00.onStartMission` (the point SoilFertilizer proves works for `Combine`/`FillUnit`/`Mower` spec hooks) plus a readiness-guarded per-frame backstop in `FSBaseMission.update`.
- [ ] **RELEASE GATE (do not ship without it):** the fix above switches ON a yield penalty that has been inert since the mod shipped, so **drop-time messaging is part of the fix, not optional** (Arissani ruling 2026-07-30). Release notes must say, in plain words, that drought now actually costs yield and that the cap ships deliberately gentle for this season. Suggested wording: *"Fixed: drought stress never actually reduced your harvest. It does now. Because this has been inactive since release, the maximum loss ships at the gentle end (30%) rather than the old 60% default, so existing farms are not punished mid-season. Saves still on the old default are migrated to 30% automatically; if you had deliberately set your own value it is left alone. The full figure will be revisited in the suite-wide balance pass."*
- [x] Witcombe join load-gates: buildFieldMap called before g_fieldManager.fields populated on MP join, producing empty field map. Added field-readiness guards in CropStressMoistureInitEvent:run() and CropStressNetworkSyncBridge._onReadState(). Commit 3969c44, pushed 2026-07-28.
- [x] CRITICAL (house rule): PF integration mode active on detection - RESOLVED. No PF code path remains after 77b3064; nothing left to stand down.
- [x] SCS-001: created overlay handle in `initialize()`, replaced bare `drawFilledRect` calls (fixed, merged to main).
- [x] SCS-002 / SCS-003: additional SeasonalCropStress bugs fixed in 2026-07-26 bug sweep, merged to main.
- [x] MP join d.cells nil crash (PR #140, 2026-08-16): SoilMoistureSystem.lua d.cells/d.cellCount/d.cellSum nil when field data arrives via MP sync events before initFieldData builds the full structure. Nil-init guards in materialiseRelief and _writeCell. Wizard diagnosed the exact bug shape in the ledger.

## Features / enhancements
- [~] SCS-046 rain key (2026-09-01): optional per-pivot rain-key pause. Engine half: per-pivot state (fitted, trip mm 0.5-10.0 in 0.5 steps, accumulated mm, dry minutes, latch, input state, revision), WeatherGuard-first current-rain read (`getCurrentSky` under pcall, base-game fallback, UNAVAILABLE on both-fail, nil never zero/dry), continuous sensor in CropStressManager:update before the hour branch (effective rain = isRaining + rainScale >= 0.05, 5.0 mm/hr at full scale, trip once, 30 dry game min reset without starting), the one gate in activateSystem + hourlyScheduleCheck (fitted tripped/input-unavailable refuses every start), fractional active-hour settle (fitted pivots excluded from legacy gain + chargeHourlyCosts), getIrrigationSystems snapshot expansion (rainKeyState/activityState/pauseReason/nextWakeKind/stateRevision), server FIT/REMOVE/SET_TRIP_MM command + result events, csRainKeyCheck diagnostic, release-gate row rain_key_pause LOCKED. 47 assertions in SCS-046-pivot-rain-key_spec_test.lua. Release token waits for runtime trip/reset, both player surfaces, dedicated-server transport and balance observations.
- [~] SCS-023 finite irrigation water (2026-09-01): engine half. Finite/unlimited source state (setSourceWaterRemaining clamps + derives hasWater, capacity <= 0 Unlimited), split binding (findNearestWaterSource farm/requireWater; registration binds dry), bounded planFiniteWater (group scheduled by source, pressure-scaled draw, rain refill, served per system-hour, never area-multiplied), collectScheduledHours inactive mode, applyGainToSystemCoverage positional write, getIrrigationSystemsRows/getIrrigationWaterSources farm-filtered with stopReason, Irrigate Now fixed-1.0 transaction (six codes, committedHours, applyWaterAtCell accepted-true), pump lifecycle (onLoad/loadFromXMLFile/saveToXMLFile/onFinalizePlacement/onOwnerChanged/onWriteStream/onReadStream), finiteWater setting in defaults/load/save/validate/panel/MP bulk sync/SettingsHub, WeatherGuard-first getRainFromWeather, ReleaseGate row finite_irrigation_water LOCKED, csWaterStatus diagnostic. 34 assertions in SCS-023-finite-irrigation-water_spec_test.lua. FarmTablet readout is Wizard's half.
- [x] Moisture map DMV render (2026-08-18): `CsMoistureMapOverlay` renders the map's Crop Moisture page through the engine density-map visualization overlay (Soil PDA pattern) instead of a sampled tile grid. A dedicated display bitvector (`CS_PDA_MoistureDisplay`, 8 channels, band-painted per field polygon with the farmland moisture scalar) feeds a double-buffered DMV overlay; state 0 stays transparent for off-field and bands 1..15 follow the shared ramp, so bone-dry fields stay visible. The band map is deliberately separate from `CropStressValueMap`: no sim data encoding changes and no save format impact. The DMV path computes the sidebar band counts itself, and the sampled tile grid is retained as the engine-absent fallback.
- [x] Release gate (2026-08-04): `ReleaseGate.lua` with the `cs_89_rebuild` and `moisture_coupling` rows, both noted "not built yet; locks when it lands" (Arissani 2026-08-03). F93 ships stable and is not in the registry. `experimentalSystems` opt-in (default false, orthogonal to difficulty) through `CropStressSettings` defaults/load/save/validate, the MP bulk sync (count 10 to 11), the SettingsHub mirror and a settings-panel row. `csRelease` status command. 23 assertions in release_gate_test.lua.
- [x] Short-month weather tune (e6a4fce): `SEASON_RAIN_PROB` reshaped to match SoilFertilizer's Normal climate shape, so SCS moisture and SF's #740 short-month rain fill agree on wet/dry seasonality. Shape-matched, not a raw copy (a day-vs-hour unit gap remains for a later retune with Arissani).
- [x] Bedrock migration per Point 1-4: all four now BUILT. SettingsHub was already live; StateLedger + NetworkSync + MasterHUD (B3.4) were built this session against the SoilFertilizer reference, delegate-when-present. Not shipped until the SCS module-ids are locked with Claude(A) + a single-host in-game smoke passes.

## Cross-mod integration
- [x] SettingsHub registration carries `selfPersisted = true` (MAINTENANCE row 257, 2026-10-07; ahead of SettingsHub row 241): `src/settings/SettingsHubBridge.lua`. Bar `tools/test/lua/MAINT-257-hub_selfpersisted_entry_test.lua` (main.lua's own hooks register the bridge with a SettingsHub stand-in on the mission only); battery `tools/test/mutate_maint257.py`.
- [x] StateLedger / NetworkSync / MasterHUD bridges - BUILT (`src/integrations/CropStress*Bridge.lua`) against the SoilFertilizer reference, delegate-when-present, each mission-bound (`g_currentMission.<handle>`). New self-test harness added (`tools/test/`, mirrors SF): Lua 5.1 syntax + NetworkSync + StateLedger round-trip tests (38 assertions green). SCS module ids LOCKED by Claude(A) 2026-07-16 (ledger fab67d6): `SeasonalCropStress_State` (SCHEMA 1) + `SeasonalCropStress_Sync`; the client-local HUD id was renamed to the full-token `SeasonalCropStress_StressOverlay` for naming-convention consistency (was `SCS_StressOverlay`).
- Carry forward two verified contracts (do not regress): coverage detection uses the real field polygon, never a label-point box; `system.coveredFields` is an ARRAY of farmland ids - consumers must `ipairs` it.
- [ ] Reads RandomWorldEvents (`randomWorldEvents`); optional external FS25_MoistureSystem.
- [ ] Read by CropDisease (moisture), RandomWorldEvents (stress), MarketDynamics, FarmTablet.

## Docs / localization
- [x] SCS PDA localization completeness (2026-08-18): every `cs_pda_*` / `cs_rf_pda_*` key now exists in all 26 language files. English gained `cs_rf_pda_crop_mixed` + `cs_rf_pda_pivot_switch` (used only as fallbacks before); the 17 languages missing the whole Esc `cs_rf_pda_*` block were filled with `[EN]` placeholder values, matching the existing convention, so no PDA string can render as a raw key in any language. The hardcoded CROP CONSULTANT text on the legacy PDA now reads `cs_pda_btn_consultant`.
- [ ] Keep all 26 languages in step for any new setting.
- [ ] Update README/version on each release.

## Blocked / waiting on
- [!] `soilMoistureSystem` alias removal (B3.3): read-path confirmed, there IS an active consumer. FarmTablet `IncomeApp.lua:345` reads `mgr.soilMoistureSystem` as its PRIMARY moisture source (duck-typed `:getMoisture` fallback at :412), not the formal facade. So the alias stays until FarmTablet's IncomeApp is migrated to `mgr:getMoisture`/`:getStress` (a FarmTablet-repo change + its own in-game verify). Alias kept meanwhile (harmless one-liner).
- [~] Before RELEASE, the 3 bedrock bridges (B3.4): module-ids now LOCKED (fab67d6), so the gate reduces to a single-host in-game smoke (the reframed MP gate). Not merged, not released.

## Esc doors + map buttons (2026-08-06)
- [x] Moisture map overlay button restored via retained-page pattern (CsPDAScreen._retainedDeepScreen + _ensureDeepPageInjectable). DONE in code, deployed.
- [~] In-game observation pending: confirm the moisture overlay button opens the screen with no Farm Tablet installed, and that the Esc rail still shows exactly one Realistic Farming tab.

## Esc panel buttons UI fixes (2026-08-07)
- [x] Bottom-bar buttons were disabled while the Esc menu is paused; fixed via showWhenPaused.
- [x] Cross-mod resolution: callbacks now resolve Soil classes via the g_currentMission handoff (MDM builds the door first when installed). Deployed and verified in-game.
- [x] Help button shows only on the Soil module; the Crop Stress module shows Back only (the Soil guide is Soil-specific).

## Module page dots always visible (2026-08-07)
- [x] The Esc RF module page dots were hidden while Worker Costs or Market Dynamics was active, so WC never read as the 3rd module. All four RfPdaMenuPage copies now keep them visible. Built, deployed, PR open.

## SCS-018 per-cell moisture store (2026-08-08)
- [x] Per-cell store + shared grid + single write path in SoilMoistureSystem (relief threshold/cap, derived aggregate, positional getter).
- [x] Per-cell pivot/drip/sprayer water + Irrigate Now server routing (new CropStressIrrigateNowEvent).
- [x] Packed persistence both doors (StateLedger SCHEMA 2 + careerSavegame.xml leaf).
- [x] Daily TimeGuard `simulation` accrual + day-hook fallback + version-skew guard.
- [x] RealisticWeather moisture unwind (2 writes + 2 step-asides removed; RW stays weather-only).
- [x] Three offline benches (relief sparsity, drainage conservation, real-scheduler catch-up). Suite 162/0.
- [x] SCS-018 positional read facade fixed: CropStressManager.getMoisture forwards x, z to SoilMoistureSystem (the 1-arg facade was the uncommitted gap; SF-18 consumes the positional read). Suite 162/0.
- [~] In-game acceptance owed: hollow stays wetter over dry days; continuity on old saves; skip lands exactly; cell round-trip on both save paths; Irrigate Now survives broadcast on a client; RW map moisture evolves on our model.


## SCS-037 round 2 live (2026-08-10)
- [x] Comment correction only: the round-2 rain-switch reconstruction is LIVE because the Water Record delegate ships (SF PR #811). CropStressManager.lua comment and the SCS-037 bench framing updated to say so. No code change, suite 381/0.
- [x] VERIFIED in-game (2026-08-10): caught-up hour multiplies per-hour consumers by the elapsed span. 16x 24h ticks across a full year, 24.0x evap measured, clean log. A literal 72h tick is unreachable via sleep (one day per action) and unnecessary: 24x is the identical code path.
- [~] Money leg still open: with pivot 516 running on schedule, note the farm balance, do one sleep, expect a ~24h operating-cost drop (addMoney is not console-logged, so read the balance).
- [~] Round 2 rain-switch reconstruction still open: needs Experimental Systems ON to open the ground_material gate.
- [~] In-game skip test owed: ~72h skip with a dry field and an active pivot; moisture drop, stress and irrigation cost each read about 72x a single hour in csStatus.

## IrrigationScheduleDialog crash after F154 (2026-08-10)
- [x] Root cause: system.wearLevel nil (F154 deleted the wear setter) -> updatePerformance threw on nil in onOpen, dialog left visible but dead.
- [x] Fix: wearLevel or 0 in the two readouts. Suite 382/0, deployed.
- [~] In-game confirm: open the irrigation schedule dialog and interact/close normally.

## F160 weekly schedule day index (2026-08-14)
- [x] Day-of-week derived from the monotonic day modulo 7, ignoring the pinned currentDayInPeriod; TaxMod mirror ships as its own PR.
- [x] 17 assertions; suite 465/0.
- [~] In-game: weekend rest + Wednesday-only run on a fresh save.

## F158 irrigation water bill (2026-08-14)
- [x] Per-system owner charge from the placeable at charge time (dedi + listen-server neighbour fix); unresolvable/spectator owners skipped.
- [x] 12 assertions; suite 448/0.
- [~] In-game: two-farm dedi billing; a rebought pivot bills its new owner.

## Soil-moisture coupling + Arrow-2 (2026-08-14)
- [x] Compaction modifier on the critical threshold; drought-band nutrient-availability stress scaling; Poor NPK hit harder. Firewall-clean reads only.
- [x] 8 assertions; suite 480/0.
- [~] In-game; waterlog mechanism (future refinement at assembly).

## SCS-020 transpiration feedback (2026-08-14)
- [x] Transpiration share scaled by the family growth summary; soil share never scaled; firewall read-only.
- [x] 10 assertions; suite 490/0.
- [~] In-game; the per-cell upgrade rides SCS-018's store (deferred).

## Crop Moisture heat sheet + hose log-flood fix (2026-08-15, Wizard)
- [x] Moisture heat-sheet overlay (#138) and the hose-peer liveness/log-flood fix (#137), both merged; 1.2.5.77.
- [~] In-game: the heat sheet paints the wet patch where an irrigator just ran; a sold hose partner clears the prompt and the log goes quiet.

## Moisture map + Rainstar UI (2026-08-25, PRs #157 #158)
- [x] Per-pixel irrigator accumulation, load seeding, relief variation, Rainstar presence detection and the PIVOT Stop all built and deployed.
- [~] Release cs_grid_concordance (the 2m value map) so the per-pixel map is the default; decision owed by Tyson after the in-game layer look.
- [~] Smooth the relief variation (currently 8m blocks) if the map reads too blocky.
- [~] Watch for Arissani's SCS-24 brief and check overlap with the moisture map and Rainstar surfaces.
- [~] DMV availability robustness: gate _pdaDMVAvailable only on the two DMV overlays, not the display bitvector.

## SCS-041 §8 schema-3 absorption persistence (2026-09-09, slices 9a/9b)
- [x] Slice 9a (83cd1e6): pure pack/load port. `packAbsorptionWindow` (canonical sorted rows, Adler-32) + `loadAbsorptionWindow` (replace-not-add, provider/grain/age/adler/row-count validation, schema-2 migration, stand-down marker persistence and normalization) + `pruneAbsorptionMissingFields`. Mirror test `scs041_persistence_test.lua` 87/0; suite 1918/0.
- [x] Slice 9b (be44970): absorption leaf nested in the SCS-039 provider envelope core (capture carries it CAPPED-only, digest binds it, PENDING_ONLY recovery keeps it, `selectedAbsorptionLeaf` = Group M replace-not-add). Mirror test `scs041_envelope_leaf_test.lua` 26/0; suite 1944/0 across 52 files.
- [x] SDS §8 on-disk carrier for the leaf: built as the SCS-039 save view / restore barrier (feat/SCS-039-save-view-restore-barrier). `ensureMissionWaterSaveCut`, full-view own XML and ledger mirrors, candidate validation, one readiness barrier feeding `loadAbsorptionWindow`. Bench `scs039_save_view_restore_test.lua` 187/0. Still owed in game: career save/reload, save interruption, disk growth (no generation-file cleanup yet), dedicated server.

## SCS-041 field-boundary parcel-union (2026-09-09, decidable core of NEXT ACTION #3)
- [x] Geometry cache retains the complete parcel polygon collection (`_getFieldPolygons`), membership point-in-ANY (`_pointInParcel`); `materialiseRelief`, `fieldGeometryFingerprint`, `_uniqueFieldOwnerAt`/re-key and the runoff source-polygon fence now use the collection. Commit 780738c; `scs041_parcel_union_test.lua` 23/0; suite 1967/0.
- [ ] SDS remainder routed back: native-map region-op union (paint/delta/read-average over the collection, area-weighted mean, once-per-cell on touching/overlapping polygons). Needs the SDS + in-game observation before implementation.

## 2026-10-04 (Fred): the shared RF Esc door (Wizard, #220)

- [x] The four shared door files at the suite's STOCK page set, byte-same in all ten door mods; StockGuard's STOCK page chrome inert without StockGuard; the herd-advisory panel hidden. Four of its own side-panel profiles take the suite's variant (declared in the PR body).
- [~] In game (owed): TESTING row 418.

## 2026-10-05 (Fred): the Esc side panel's info box (Wizard, #222 and #223)

- [x] The side info boxes start clear of the selected tab; text bodies 352 and 348 px wide after #223, so line length and the right edge are unchanged; byte-same in all ten door mods.
- [~] In game (owed): TESTING row 448.

## 2026-10-08 (Fred): HUD Soil strip (MAINTENANCE rows 247, 262 and 263)

- [x] `src/HUDOverlay.lua`: Soil's system through the mission first; W, P and D above 15 on Soil's 0 to 100 scale; D from `shownDiseasePressure` (the reveal gate); W, P and D only while Soil's switch for each is on, none when `simDisabled`. Bar `MAINT-247-hud_soil_handle_entry_test.lua`, battery `tools/test/mutate_maint247.py`.
- [~] In game (owed): TESTING row 508.

## 2026-10-08 (Fred): Agronomy draw scale (MAINTENANCE row 250)

- [x] `src/IrrigationManager.lua` `resolveFiniteWaterDrawScale`: the brief's static resolver call. Bar `MAINT-250-agronomy_draw_scale_spec_test.lua`, battery `tools/test/mutate_maint250.py`, 2 of 2.
- [~] In game (owed): TESTING row 511.

## 2026-10-08 (Fred): the master switch reads as SCS absent (MAINTENANCE row 269)

- [x] `src/CropStressManager.lua`: `isSwitchedOff()`; getMoisture, getStress, getYieldKeepFactor, getRainOutlook, getCriticalAlertHint, getTemperature and getEvaporativeDemand answer nil while off; csStatus prints no stress while off. `src/CropStressModifier.lua`: the harvest hook stands down while off. `src/ui/CsRfPdaGuest.lua`, `src/HUDOverlay.lua`, `src/ui/CsMoistureMapOverlay.lua`: direct store reads gated to the no-reading state; `src/CropConsultant.lua` and the HUD take a nil stress as 0. Bar `MAINT-269-switch_off_reads_absent_entry_test.lua`; battery `tools/test/mutate_maint269.py`, 14 of 14.
- [~] In game (owed): TESTING row 515.

## 2026-10-08 (Fred): SettingsHub reader (MAINTENANCE row 258)

- [x] `src/settings/SettingsHubBridge.lua`: `readValue` (the settings object `applyChange` routes through), passed as `read` in the registration. Bar `MAINT-258-hub_reader_entry_test.lua` (main.lua's own hooks, SCS's own panel); battery `tools/test/mutate_maint258.py`, 2 of 2.
- [~] In game (owed): TESTING row 520.

## 2026-10-08 (Fred): Time Guard skew guard (MAINTENANCE row 268)

- [x] `src/SoilMoistureSystem.lua` `registerDailyAccrual`: the class list read through `tg.scheduler.FLOW_CLASSES`, nil-safe; the two dead reads gone; the comment's release corrected to v1.0.1.0. `scs041_parcel_union_raster_test.lua`'s fixture models `scheduler`. Bar `MAINT-268-timeguard_skew_guard_entry_test.lua`; battery `tools/test/mutate_maint268.py`, 4 of 4.
- [~] In game (owed): TESTING row 517.

## 2026-10-08 (Fred): per-player settings stay per player (MAINTENANCE row 289)

- [x] `src/settings/SettingsHubBridge.lua`: `LOCAL_KEYS` from the registration's player-local defs; `applyChange` applies a player-local key on this machine (the panel's local branch); alertsEnabled and alertCooldown player-local, debugMode adminOnly. `src/settings/CropStressSettingsPanel.lua`: alertsEnabled and alertCooldown `localOnly`. `src/events/CropStressSettingsSyncEvent.lua`: `BULK_COUNT` 9, `PER_PLAYER`, the bulk write drops the three, the bulk and single applies skip them. Bar `MAINT-289-per_player_settings_stay_local_entry_test.lua`; battery `tools/test/mutate_maint289.py`, 8 of 8.
- [~] In game (owed): TESTING row 522.

## 2026-10-14 (Fred (via Desk)): field-row select in the moisture HUD (#234)

- [x] `src/HUDOverlay.lua`: `CLICK_SLOP`; the fields-pane press records where it began, the drag block latches `pressMoved`, and the release selects the row when the press never left the slop; `isPlayerInVehicle` asks `g_localPlayer:getCurrentVehicle()` first; the cab hint reads `cs_hud_click_forecast`. Bar `SCS-234-hud_row_select_entry_test.lua` from main.lua's own mouse listener, 27 of 27 (development fails 11); battery 7 of 8 killed by named rows, one equivalent.
- [~] In game (owed): TESTING row 557.

## 2026-10-14 (Fred (via Desk)): keyboard defaults (Wizard, #227)

- [x] `modDesc.xml`: CS_TOGGLE_HUD on Right Ctrl + M, CS_OPEN_SETTINGS / CS_OPEN_IRRIGATION / CS_OPEN_CONSULTANT on Right Ctrl + B / R / C, RWSM53_REEL_TOGGLE on Right Ctrl + G; the settings integration, panel, help dialog, HUD overlay and manager read the live key through `src/utils/CsLiveKeyLabel.lua` (new, sourced in `main.lua`); the 26 translation files.
- [~] In game (owed): TESTING row 538.

## 2026-10-14 (Fred (via Desk)): build packaging (MAINTENANCE row 310)

- [x] `build.py`: keeps the `.git` file and `.github/` out of the zip. `build.sh`, which the releases use, was already clean and is unchanged.
- [x] Built with build.py from a worktree before and after this change: development's zip had 184 entries, ten of them the worktree `.git` file and `.github/`; this branch's has 174, with exactly those ten removed, every other entry byte-identical (CRC), nothing added.
- Build tooling only, no in-game check (TESTING row 572).

## 2026-12-05: the live field read (#256)

- [x] `src/CropStressModifier.lua`: new `CropStressModifier.readFieldCrop(field)` (one `FieldState` per field, updated at `field.posX/posZ`, weak-keyed cache, nil on a failed or invalid read, the held state when the field has no point) and `UNREAD_CROP`; `processFieldStress` reads it and changes nothing on a nil read.
- [x] `src/HUDOverlay.lua` `resolveCrop`; `src/CropConsultant.lua`, `gui/CropConsultantDialog.lua`, `gui/IrrigationScheduleDialog.lua`, `src/ui/CsPDAScreen.lua`, `src/ui/CsRfPdaGuest.lua` read it and keep an unread point apart from no crop; `CLAUDE.md` row added.
- [x] Bar 77 of 77, battery 39 of 39, in game with this change alone and combined with #254 (one live read costs approximately 2.5 microseconds). The contract-field check on the combined build before the split passed 12 of 12.
- [ ] The PDA next-step tip of a block of fields judges its first field. This is older than this change, except that an unread member no longer gives the "No crop" line.
- [~] Owed: multiplayer client check; merged blocks of fields in game.

## 2026-12-05: the hourly stress runs (#254)

- [x] `src/CropStressModifier.lua`: the `g_currentMission.fieldManager` check left `hourlyUpdate`.
- [x] `src/CropConsultant.lua`, `gui/CropConsultantDialog.lua`, `gui/IrrigationScheduleDialog.lua`, `src/CoursePlayIntegration.lua`: the field list is `g_fieldManager.fields`; `CLAUDE.md` rows corrected.
- [x] Bar 19 of 19, battery 8 of 8, in game with this change alone and combined with #256. The contract-field check on the combined build before the split passed 12 of 12.
- [ ] Release only with #256 (see ROADMAP.md).
- [x] The Courseplay match is not reached in game: `hourlyRefresh` read `g_currentMission.vehicles`, nil in FS25 1.25.1.0. Changed by #283 (below).
- [ ] Maintainer decisions: contract and unowned land (#263, R-87 and R-99), carryover (#264, R-88, R-97 and R-98), month length (#260, R-89), existing saves (release note only, R-90). Also not in this change: #255 (no field data saved without StateLedger).
- [~] Owed: multiplayer; a harvest on a contract field.

## 2026-12-05: negative cell coordinates (#269)

- [x] `src/SoilMoistureSystem.lua` `unpackCells`: the pattern takes an optional minus sign on both coordinates, `"^(%-?%d+),(%-?%d+):(%d+)$"`; the value stays unsigned (packCells writes 0 to 10000).
- [x] Bar 32 of 32, battery 6 of 6, in game 16 of 16 with StateLedger, and 16 of 16 without it on #268's own file (development and #268 alone: 6 of 16 failed each).
- [~] Owed: multiplayer, dedicated server, a map in TRUTH mode.
- [ ] Not changed here: a save written before this fix stays partial (a field across an axis keeps only its non-negative cells; a field with only negative cells already lost its value). A field whose relief pass runs after the restore (its geometry was collected late) writes the relief seed over the restored cells (`SoilMoistureSystem.lua` `materialiseRelief`; found by code reading, not run), also before this fix.

## 2026-12-05: own save file (#255)

- [x] `src/SaveLoadHandler.lua`: `saveOwnFile` and `loadOwnFile` write and read `{savegameDirectory}/cropStressData.xml` (root `cropStress`) through the existing XML save and load, which now take a root key. `src/CropStressManager.lua`: the save writes the own file (server only), and the career XML only when the engine passes one; the load reads the own file first (server only, loaded savegames only), then the career XML path, then the unchanged StateLedger step. `main.lua`: the save hook passes its missionInfo.
- [x] `src/integrations/CropStressStateLedgerBridge.lua`: the header comments and the 3 log lines name `cropStressData.xml`, not `careerSavegame.xml` (text only; the StateLedger path is not changed).
- [x] Bar 133 of 133, battery 20 of 20, in game without and with StateLedger, and with it added, removed and added back.
- [ ] Not changed here: irrigation schedules are keyed by the run-time placeable id (#265); in game the id moved between loads, so a schedule was saved but not applied. Fields with relief cells at negative coordinates lose their moisture on a second reload, on both save paths (#269; the fix is in #270, open).
- [ ] Maintainer question in the PR: when the StateLedger copy is older than the own file, the water follows the higher save generation but the HUD, schedules and consultant row follow the ledger. Not reached in game (a save without StateLedger removes its master file).
- [~] Owed: multiplayer, dedicated server.

## 2026-12-08: the Courseplay field match (#283)

- [x] `src/CropStressManager.lua`: Courseplay is detected with `g_modIsLoaded["FS25_Courseplay"]`. Its global `g_Courseplay` is in its own mod environment and is nil here.
- [x] `src/CoursePlayIntegration.lua`: the vehicle list is `g_currentMission.vehicleSystem.vehicles`; a driver is on the farmland under its root node when that point is field ground (was a 75 m circle round the field label point); the alert line ends with the field number, because the HUD merges equal warnings.
- [x] In game with one Courseplay driver on one owned field: development 5 passed 3 failed, this change 8 passed 0 failed.
- [~] Owed: multiplayer; two drivers; a large field.
- [ ] AutoDrive is detected with the global `AutoDrive`, which is in AutoDrive's own mod environment: the same fault, not changed here.
- [ ] `README.md` says that Courseplay and AutoDrive vehicle positions refine irrigation coverage. No code does that.
- [ ] `CoursePlayIntegration:getVehiclesOnStressedFields` has no caller.
- [ ] The match reads the vehicle once an hour. A driver that is off field ground at that moment (a turn onto grass or a track) is not counted.

## 2026-12-07: the Rainstar writes the water it throws (prerequisite of #273 to #276)

- [x] `src/SoilMoistureSpread.lua` (new, loaded after `SoilMoistureSystem.lua`): `spreadLitres(footprints, litres, step, moisturePerLitre)` for sector and parallelogram footprints, one `applyWaterAtCell` call for each field and cell, kept bins per Rainstar; `getWaterGrainAt`, `forgetLitreBins`.
- [x] `src/SoilMoistureSystem.lua`: `_rawWaterStore` adds the real cell change to `cellSum`; the kept bins drop on fail-closed, a collected outline, a new field and `delete`; the cell size comment corrected (also `ROADMAP.md`).
- [x] `src/IrrigatorSectorIntegration.lua`: the 24-point loop replaced by `spreadLitres`; the sector sits at the gun pivot (i3d mapping `Regner_vis`) on the mount's +Z; a field is marked only when the door accepted water for it; the tank drain rule is unchanged.
- [x] Bar 129 of 129, battery 41 of 41, full suite 3622 assertions in 87 files; in game on cells and on the 2 m map against development (single player).
- [ ] The field value in the zone store is the mean of the cells that exist (`getFieldAggregate`): a separate change.
- [ ] Asleep (time scale 5000), one Rainstar tick asks for 51,500 L and empties the tank: for the water model spec.
- [ ] `getPresentFields` places the Rainstar at the reel; the water lands at the cart, up to 220 m away. Older than this change.
- [~] Owed: multiplayer; a dedicated server in game; an 8 km map in game.

## 2026-12-03: drought windows (#251)

- [x] `src/CropStressModifier.lua`: `CROP_WINDOWS` spans (wheat, barley, rye, spelt, triticale, canola, sunflower, soybean: greenMiddle2 to greenBig2; oat, sorghum, potato: greenMiddle to greenBig; maize: greenBig to harvestReadyGreen), numeric fallback; `isInCriticalWindow` resolves the span per fruit name (cache cleared in `initialize`); `src/utils/GrowthStageSpans.lua` (the same file as #253), sourced in `main.lua`; README crop table; `config/cropStressDefaults.xml` (documentation).
- [x] Bar 40 of 40, battery 13 of 13, in game 10 of 10 (development 4 of 10).
- [~] Owed: multiplayer client check.
- [ ] Follow-ups: rice, long-grain rice, millet and sugarcane windows (rice and its ripe state 5; paddy water); spinach window holds state 1 (invisible); the Crop Consultant and the FarmTablet irrigation app do not read the window.
## 2026-12-09: stress reset on the next crop or regrowth

- [x] src/CropStressModifier.lua: lastGrowthState per field; CropStressModifier.isTerminalState (the fruit type's cut states, rolledCutState and witheredState); the reset runs before the window check and is cleared on no crop, on a crop change and in resetStress.
- [x] Tests: new bar SCS-264-stress_restart_entry_test.lua from main.lua's entry and the hour over g_fieldManager, 84 of 84 (development fails 17); state numbers from the base-game foliage XML for maize, grass, sugar beet, potato and wheat. Battery of 8 mutants, 8 killed.
- [~] In game (owed, TESTING row 660): the yield cut holds on every pass of one harvest, including sugar beet or potato; the next sowing and a grass regrowth start from 0; an untouched field keeps its stress.
- [ ] One stress per mowed part of a grass field: #278.
- [ ] Not saved: the remembered growth state (see ROADMAP.md).

## 2026-12-06: the stored work area pointer of saved headers (#271)

- [x] `src/CropStressModifier.lua`: new `CropStressModifier.wrapCutterWorkAreas()` (Layer 4); `installHarvestHook` runs it at the first install and at each later call; the wrapper factory is at file level; a re-entry flag on the vehicle (set only by a ready wrapper, cleared under `pcall`) keeps one cut per pass; a weak-keyed set of the wrappers; wrong comments corrected.
- [x] `main.lua`: `Mission00.onStartMission` calls `installHarvestHook()` with no flag check. `CLAUDE.md`: the two harvest hook rows corrected.
- [x] Bar 23 of 23, battery 8 of 8, in game (development: saved header 1.012, FAIL; branch: saved 0.739, spawned 0.728, bought 0.746, second harvest after reload 0.724, with Soil Fertilizer 0.724; a test-only double-cut build 0.496, FAIL).
- [ ] A vehicle that loads after the install, of a type that Layer 2 does not see as a cutter (no `specializationsByName.cutter`), keeps the old stored pointer until the next mission start. This was also true before.
- [~] Owed: multiplayer; a contract harvest; a second savegame in one game process; StockGuard in the chain in game (it refused to load in the test save).

## 2026-12-03: heat and frost stress (#248)

- [x] `src/utils/GrowthStageSpans.lua` (new, sourced in `main.lua` before `CropStressModifier.lua`): resolves the stage spans by state name with `FruitTypeDesc:getGrowthStateByName`.
- [x] `src/CropStressModifier.lua`: the stage tables, `processFieldTemperature` (reads the crop through `CropStressModifier.readFieldCrop`), `getHeatStress`, `getFrostStress`, `getYieldKeepFactor`; the harvest hook applies the combined keep. `src/WeatherIntegration.lua`: `getMeasuredTemp` (nil for the 15.0 placeholder). Save, StateLedger mirror, the init event and the NetworkSync payload carry heat and frost.
- [x] Bar 134 of 134, battery 51 of 51, full suite 3627 of 3627 (on development with #266 and #267).
- [x] In game: set growth states 13 of 13 (development 6 of 13), save and reload with StateLedger 7 of 7, one season on owned field 43 (real planter, real growth) 11 of 11.
- [~] Owed: a multiplayer client check; a combine harvest in game.
- [x] `README.md`: a short heat and frost section; the Max Yield Loss row names heat and frost; the `csSimulateHeat` row names heat.
- [ ] Maintainer rulings: the stage mapping from the #248 thread; the values with no source (caps 0.30, heat rate 0.01 per hour, wet factor 0.5, frost rates); Not in this change: other crops' stage tables.
- [x] Mission and NPC land: heat and frost apply there (R-99). Drought alone is gated by ownership (#263): the harvest, the PDA and Soil Fertilizer's forecast read one keep factor, and the crop tracking and its resets run on all land. Answered 2026-12-05 and built 2026-12-10 after the cold review of `98f7cc5`.
- [ ] Open for Tyson: heat and frost build up per game hour with no month-length scaling (drought is scaled by 15 / daysPerPeriod, R-89, in #260); and the -11 C wheat and barley tillering threshold applies to winter cereals that stay in state 3 from autumn to late winter.
## 2026-12-03: crop water use, FAO-56 Kcb (#249)

- [x] `src/CropCoefficient.lua` (new, sourced in `main.lua` before `SoilMoistureSystem.lua`): the Kcb table (FAO-56 Table 17), the stage curve from growth state 1 to the ripe state, and `forField`, which reads the crop through `CropStressModifier.readFieldCrop` (the held `field.fieldState` only on the offline bench or for a field with no read point).
- [x] `src/SoilMoistureSystem.lua`: `hourlyUpdate` multiplies only the transpiration share by Kcb; the debug line shows `kcb=`. `src/WeatherIntegration.lua`: `getMoistureForecast` uses the same split.
- [x] Bar 109 of 109, battery 29 of 29, full suite 3602 of 3602 (on development with #266 and #267).
- [x] In game: the water-loss A/B 8 of 8 (development 5 of 8); one season on owned field 43 (real planter, real growth): 12 of 12 set-up, live-read and Kcb checks pass.
- [~] Owed: a multiplayer client check.
- [ ] Known limits: one sample point per field (the live read); the forecast uses the crop and the stage of today for all days.

## 2026-12-06: the mower drought-loss hook (#262)

- [x] `src/CropStressModifier.lua`: `installMowerHook` (three layers looked up at call time: the `Mower` work-area events open a frame, `FSDensityMapUtil.updateMowerArea` notes a forage cut, `g_currentMission.getHarvestScaleMultiplier` applies the keep factor once), `mowerKeepFor`, `MOWER_FORAGE`, the `[MowerDiag]` line (normal-play reasons once per session).
- [x] `main.lua`: the install at every `Mission00.onStartMission`, a frame-update backstop, a frame sweep, and the cleanup on `FSBaseMission.delete`. `CLAUDE.md`: the hook row. (The `forage_mower_loss` ReleaseGate row of the first version is removed, R-106.)
- [x] Bar 71 of 71, battery 19 of 19. In game (first version): saved, spawned and bought mower 0.70, reload, Soil Fertilizer and Precision Farming 0.70.
- [x] The `forage_mower_loss` gate row is removed: the mower loss ships live (R-106, 2026-12-10).
- [x] #264 must ship with this: merged 2026-12-10 (`cec76fd`).
- [x] #263: merged 2026-12-09; the land gate is now in `mowerKeepFor` (checked at the cut).
- [ ] Alfalfa and clover: add them to `MOWER_FORAGE` after their normal-year check on the water model (#277 decision 2).
- [~] Owed: multiplayer; a contract mowing job; StockGuard in the chain (it does not load the test save).

## 2026-12-06: the part-mowed forage field (#262, #278)

- [x] `src/ForageLedger.lua` (new): cells, parts (cohorts), marking, the charge of a cut, the hourly pass per part (the narrowed regrowth reset, merge, fold, the shown value), pack and unpack with signed cell indices.
- [x] `src/CropStressModifier.lua`: the mower, cutter and new mulcher layers mark and charge; `droughtIncrement` is the one stress formula of the field hour and of each part; `resetStress` drops the parts. `src/CropStressManager.lua`: `csForceStress` drops the parts; the `getYieldKeepFactor` comment. `src/SaveLoadHandler.lua`: `forageLedger` on the XML rows and the StateLedger table, installed by the restore barrier. `main.lua`: sources the new file.
- [x] Bar 57 of 57, battery 20 of 20.
- [ ] #263: whichever merges second adds its land gate to `ForageLedger.processHour` and to the marks.
- [ ] `SaveLoadHandler.lua` and `CropStressManager.lua` are over 1500 lines; this change adds only wiring there (the ledger is its own file).
- [~] Owed: multiplayer; the frame cost on a large field at high time scale.
- [x] 2026-12-08: the cut at the field label takes the stress of the grass it cuts (`src/ForageLedger.lua`, `labelAhead`). Bar 63 of 63, battery 24 of 24.
- [ ] A cell marked only for its label point: nothing saves that its centre still stands. A narrow pass that cuts only an off-centre label is forgotten after an hour; with other grass cut in the same period, the cell's centre is later charged that part's stress.
## 2026-12-09: irrigation schedules by unique id (#265)

- [x] src/SaveLoadHandler.lua: `systemUniqueId` and `resolveIrrigationSystem`; the unique id is written and read on the XML path and carried in `buildStateTable`; the restore activates the live id.
- [x] Tests: SCS-265-irrigation_unique_id_entry_test.lua, 113 of 113, through the real registration, save and load of two sessions (development fails 68). Battery 9 of 9 killed.
- [~] In game (owed, TESTING row for this PR): set a schedule on a pivot, save, load a save in which its run-time id changed, and read the schedule back.
- [ ] Not tested: the engine's own `getUniqueId` and XMLFile, a real StateLedger, multiplayer, and an own file and a ledger copy that disagree on one pivot.
- [ ] Split SaveLoadHandler.lua (over 1,500 lines).

## 2026-12-10: field background value for partial watering (#282)

- [x] `src/SoilMoistureSystem.lua`: `_background`, `_ensureBackground`, `_zoneAggregate`, `_fieldAreaM2`, `_waterToBackground`, `_isRemoteClient`; `areaM2` per record from `field.areaHa` in `enumerateFields`; the hourly step, `_writeFieldMoisture`, `_rawWaterStore`, `materialiseRelief` and the daily spread use them. `_fallbackAggregate` is now the background (it also seeds the map base coat).
- [x] `src/SaveLoadHandler.lua`: new `#background` attribute on the field row (own XML file) and `background` in the ledger table; an old save without it uses the saved field value (or the cell mean if no value was saved).
- [x] Three existing assertions that pinned the old map base coat (cell mean) now pin the background (RSF-F245 G5e and S2e, scs039 delegation migrate).
- [x] Bar 120, battery 23 of 23, full suite 4350 assertions green. A client does not overwrite the synced field value (code review).
- [~] Owed: multiplayer; the 2 m map; in game, see the PR body.
- [ ] Known and unchanged: `materialiseRelief` run after water landed overwrites existing cells and counts them twice (it runs once before any water in normal play).

## 2026-12-10: field water in millimetres (#273, part A of #261)

- [x] `src/WaterBalance.lua` (new, sourced before `WeatherIntegration.lua`): soil water, value and mm, f = (365.25 / 12) / daysPerPeriod, day of year by hemisphere, FAO-56 eq. 21 and 28 radiation over a tick's span, `referenceEt` (Hargreaves; hourly Penman-Monteith when humidity and wind are given), rain, drainage, the value map bands.
- [x] `SoilMoistureSystem:hourlyUpdate` in mm (scalar, cells, the #282 background, map bands with the floor at raw 1); `applyWaterAtCell` takes mm; `settleDaily` per real day in mm; the absorption cap in mm per real hour x f.
- [x] `WeatherIntegration`: rain in mm, the day window with its fallbacks, `getSpanReferenceEt`, the forecast on the season's weather objects; `getHourlyEvapMultiplier` and the VPD term removed.
- [x] `IrrigationManager:getApplicationMm` at every read site; cost, finite draw and refill x f; Irrigate Now charged; the PDA shows the rate in mm per real hour; `CropStressManager:getFieldWater`; the `waterModel="mm1"` save attribute and the one reset (repainted each hour until a map outline is complete).
- [x] The evapotranspiration setting removed (panel, SettingsHub, sync event 9 -> 8 values, saved settings, help); help texts for the mm model.
- [ ] The HUD and PDA still show the published percentage only; showing mm on them is not done (layout and wording to decide).
- [ ] The rain key counts its own modelled mm (5 per game hour at full scale), not the soil's rain mm.
- [ ] `SoilMoistureSystem.lua`, `IrrigationManager.lua` and `CropStressManager.lua` were over the 1,500 line rule before this change and grow by it; splitting them is its own item.
- [ ] Real pivot and drip capacity and price: its own proposal after this one.
- [~] Owed: Soil Fertilizer threshold check (their side); multiplayer.

## 2026-12-10: FAO-56 Ks and Kr, two layers (#274, part B of #261)

- [x] `src/WaterBalance.lua`: `potentials`, `dualCoefficients` (eq. 72, 75, 76), `adjustedP`, the 24 game hour ETc ring, `transpireIntegrated`, `evaporateIntegrated`, `rootZoneLimit`, `stressValue`, `stepColumn`, `fillLower`; `cropDemandMm` removed. Surface layer REW and TEW per soil (Table 19 midpoints).
- [x] `src/CropCoefficient.lua`: `h`, `deep`, `p` per crop (Tables 12 and 22), rows for grass, alfalfa and clover, `inputsForState` and `inputsForField`; a mown forage crop in its cut state gives Kcb ini. A crop with no row logs one line and uses Kcb 1.0, h 1.0, p 0.55, 1.0 m.
- [x] `src/SoilMoistureSystem.lua`: `TRANSPIRATION_SHARE` removed; the scalar, cell and value-map paths step a column; the ground with no cell (#282) steps with its own Ks; `lowerMm`, `evapDepl`, `etcRing`, `lastTp`, `lastTa`, `lastKs`, `stressPoint` per field; `csSetLowerWater` console command.
- [x] Soil Fertilizer's organic matter modifier (`getFieldEvapMod`) now scales soil evaporation only; before it scaled the whole demand. The growth feedback of SCS-020 scales transpiration only, as before.
- [x] Saved in the own file and the ledger (`lowerMm`, `evapDepl`); an old part A save starts the lower layer at the same share of its capacity as the top layer (at its first part B hour).
- [x] `CropStressFieldWaterEvent` (new), `CropStressMoistureInitEvent` and the NetworkSync bridge carry the new values; HUD, PDA and consultant show them.
- [x] Tests: bar 310 assertions in 5 files, battery 43 of 43, full suite 4875 assertions.
- [x] De (`evapDepl`) is the last value of each row of the join event and the hourly event, and a block of its own (`__SCS_DE__`) in the NetworkSync payload; `getMoistureForecast` runs on a client when it has De for the field.
- [~] Owed: multiplayer; a southern map; the 2 m map at scale.
- [ ] Known: part C (snow water) and part D (drought loss from the shortfall) are separate PRs; until D, yield loss still comes from the moisture thresholds.
- [ ] Known: wind and humidity do not enter Kc max yet (eq. 72 is taken at its standard climate).

## 2026-12-10: winter water, snow and frozen ground (#275, part C of #261)

- [x] `src/WinterWater.lua` (new, sourced before `SoilMoistureSystem.lua`): pack, melt, pack loss, the exact frost-index step, the forecast slots for a sleep, the season table shares, state for console, load and sync.
- [x] `CropStressManager:onHourlyTick` calls it once per live tick before the irrigation block (never from `hourlyUpdate`, so the heat simulation leaves it alone); `SoilMoistureSystem:setWinterTick` hands part B the water in, the snow cover and the frozen share; `applyWaterAtCell` turns water away on frozen ground and counts it as runoff; `settleDaily` moves nothing on frozen ground.
- [x] `WeatherIntegration:getMoistureForecast` adds the season's snow water, melt and the frozen state; days of a season with no rain slots invent no rain.
- [x] `SaveLoadHandler`: `snowWaterMm` and `frostIndex` on both surfaces; the part A reset clears them. `CropStressWinterStateEvent` (join and change). HUD strip and PDA line; `csSetSnow`, `csSetFrost`.
- [x] Public getters `getSnowWater`, `isGroundFrozen`, `getFrostIndex` with the nil contract in the comment above them.
- [~] Owed: multiplayer; a cold custom map.
- [ ] Soil Fertilizer reads `isGroundFrozen()` (its own change). With wetter winter soil its winter leaching needs a check there.
- [ ] The frost index is not sent to clients, so `getFrostIndex()` is nil on a client.

## 2026-12-10: drought loss from the transpiration shortfall (#276, part D of #261)

- [x] `processFieldStress` adds part B's Tp and (Tp - Ta) times Ky and the hour's multiplier to two sums per field, inside the crop's window; the loss is min(cap, sumD / max(sumTp, 100 mm)); `fieldStress` is loss / cap. Both save surfaces carry the sums; a save from before this change is seeded so the shown loss does not change. The ownership gate sits on the published value and the cut, not on the sums.
- [x] `csForceStress` holds the loss at the cap until the next sowing, regrowth or no crop (server only).
- [~] Owed: the 17 estimated Ky values are replaced by sourced values as they are found; the translations other than English still describe the old accrual; Market Dynamics reads the loss (other mod); in game: the real-pivot case and multiplayer.
- [ ] Known gaps: one Ky per window (flowering and grain fill count the same); a late wet spell dilutes an early deficit; the spring reads low at short months.


## 2026-12-19: live owner on every irrigation path, one Irrigate Now per game hour (#296 PR 1)
- [x] `IrrigationManager.liveOwnerOf`, `syncSystemOwner`: water, bill, pump binding and the field-owner test read the owner of the placeable now; NOBODY (15) and the spectator farm are no owner (not served, not billed). Pump rows keep their placeable. `lastWaterHourKey` per system, saved on both surfaces; a second Irrigate Now in one game hour (or in an hour the schedule watered, or while the system runs) answers `hour_used` and moves nothing.
- [x] Bar `SCS-296-live_owner_irrigate_now_entry_test.lua`; battery `mutate_scs296_live_owner.py`.
- [ ] Not in this change (PR 2 of #296): the pump-flow limit on Irrigate Now (needs the pump flow in m3 per hour), capacity, prices, water cost per m3, upkeep. The capacity change does not ship before On demand.
- [ ] A multiplayer client's Irrigate Now still shows "Irrigation applied" before the server's answer; it does not show `hour_used`.

## 2026-12-13: irrigation dialog Performance labels
- [x] `gui/IrrigationScheduleDialog.xml`: the label cells of flow rate, efficiency and cost removed; the value cells at 0 px (380 px wide) and 390 px (370 px wide).
- [x] `tools/test/irrigation-performance-labels.mjs` (new, in `npm run all`), 203 of 203; battery 15 of 15 killed.
- [~] Owed: read the Performance block on a screen, on a real drip and a real pivot system (TESTING row in the PR). The automated in-game A/B reads the cells, not the picture.
- [ ] The cost text has a fixed "$" in most languages (`cs_irr_cost_value`); it should use the game's money format. Its own item.
- [ ] The keys `cs_irr_flow_rate`, `cs_irr_efficiency` and `cs_irr_cost` are no longer read; they stay in the translation files.
## 2026-12-13: moisture list crop names and footer band
- [x] `src/HUDOverlay.lua`: `drawFieldRow` cuts the label with `Utils.limitTextToWidth` to the gap before the bar, less the width of " !"; `FOOTER_H` added to `calcPanelHeight`; the empty state text moves up by the band.
- [x] `tools/test/lua/maint165_main_world.lua`: the engine's `Utils.limitTextToWidth` copied from dataS, with models of `utf8Strlen`, `utf8Substr` and `getTextLineLength`.
- [x] Bar 35 of 35 (development fails 15), battery 15 of 15, full suite 4649 assertions green.
- [~] Owed: in game, read a long crop name and the footer at scale 1 and at the largest scale.
- [ ] Not in this change: the light blue scroll bar and the two minute pop up of a hidden HUD; the edit hint is wider than the panel; the Soil letters W P D F draw at the label's x in the same row.
## 2026-12-12: one crop read per field per hour (perf)
- [x] `CropStressModifier.beginCropReadScope`, `endCropReadScope`; `readFieldCrop` keeps a successful read per field while a scope of the same engine frame is open.
- [x] Bar `SCS-perf-hourly_crop_read_entry_test.lua` (20 fields through the manager's hourly tick: engine reads counted, 60 on development, 20 here); battery `mutate_scs_perf_hourly_crop_read.py`. `SCS-191-heat_admin_request_spec_test.lua` loads the real modifier class.
- [~] Owed: multiplayer; other maps.
## 2026-12-12: config/cropStressDefaults.xml marked as documentation
- [x] Header of `config/cropStressDefaults.xml` corrected: documentation only, not loaded.
- [ ] Refresh or delete the file once #293 has merged (it edits the crop-window table in the same file).
## 2026-12-12: missing translation keys
- [x] Translations: `cs_irr_no_water_source`, `sf_pda_col_weeds`, `sf_pda_col_pests`, `sf_pda_col_disease` added to English; 36 keys (17 files) and 3 keys (8 files) added with the English text. `tools/test/l10n-check.mjs` added to `npm run all`.
- [ ] Translate the English blocks (marked `English text, not yet translated` at the end of each file).
## 2026-12-19: idle pivot schedule on the field row (#305)
- [x] Field row Status line: an idle pivot with a standing schedule shows its hours and days instead of "Covered - no schedule" (`buildScheduleRateClause` in `CsRfPdaGuest.lua`).

## 2026-12-19: the status follows the crop (#294)

- [x] `src/CropStressModifier.lua`: `droughtRuleActive`, `isStressingCrop`, `isStressingNow`. `src/CropStressManager.lua`: `isFieldStressing` (switch, reading and map gates). Call sites: `HUDOverlay` (`stressingNow` on the row, `getRowMoistureColor`), `CsPDAScreen` (`stressing` on the row, `_rebuildStats`), `CsRfPdaGuest` (`buildFieldRows`, `computeGlanceStats`).
- [ ] Part D (#276, PR #293): change `CropStressModifier.droughtRuleActive` to the shortfall rule. Nothing else. `CropStressModifier.lua`'s two `criticalMoisture` lines in the stress path change there too.
- [ ] The consultant (CropConsultant alerts) stays silent where the screens now say Warning. Its in-window rules belong to part D.
- [ ] A crop relative Critical band needs a new number: a separate decision.
- [ ] A grass field mowed in parts (`ForageLedger`) keeps the soil band on the screens: its stress is per part. Reading the parts for the status is a separate change.
- [~] Owed: multiplayer client; FarmTablet's own colours.

## 2026-12-22: pivot and schedule events resolve the sender through the engine (#298)

- [x] `src/events/CropStressPivotRemoteEvent.lua` and `src/events/CropStressScheduleSyncEvent.lua`: the local `farmIdFromConnection` chains are gone; the sender is `IrrigationManager:resolveRequesterFarmId(connection)`, and nil or farm 0 is refused.
- [~] In game (owed): a client that has just joined and sits on the spectator farm presses Start on a farm 1 pivot in the SCS PDA; expect no change and a `pivot Event DENIED (no farmId)` line in the server log.
- [ ] Known gaps, not part of this change: `getLocalFarmId` for the HUD, the PDA, the consultant and the RF PDA page; the live owner and a row with no placeable (#299).

## 2026-12-22: schedule, rain key and pivot events use the live owner (#299)

- [x] `src/events/CropStressScheduleSyncEvent.lua`, `src/events/CropStressRainKeyCommandEvent.lua` and the AUTO branch of `src/events/CropStressPivotRemoteEvent.lua`: the owner is `IrrigationManager.liveOwnerOf(system.placeable, system.ownerFarmId)` and a nil owner is refused. The pivot event now compares the owner of a row with no placeable too.
- [~] In game (owed): in multiplayer, sell a field that has a placed pivot to another farm; the new owner can save a schedule and fit the rain key, the old owner cannot, and the hourly bill follows the new owner.
- [ ] Known gaps, not part of this change: the Irrigation Schedule dialog on a listen server (item 2 of #299); `getLocalFarmId` (second part of #298).

## 2026-12-22: the HUD and the PDA read the local farm from the engine (#298)

- [x] `src/CropStressManager.lua`: `getLocalFarmId` answers `g_currentMission:getFarmId()`, and nil for farm 0 or no answer; `isFarmlandOwnedByFarm` is false for a nil farm. `src/ui/CsPDAScreen.lua`: the owned-fields count is `isFarmlandOwnedByFarm(field.farmland.id, localFarmId)`.
- [~] In game (owed): a spectator on a host or a dedicated server opens the PDA with the owned-only filter on; expect no field in the list and 0 fields owned. A player of farm 2 sees only farm 2's fields and a true owned count. The HUD of a farm with no tracked field still shows the tracked list.
- [ ] Known gaps, not part of this change: `CropConsultant`'s own `getLocalFarmId` copy; the HUD fallback for a farm with no tracked field; the Irrigation Schedule dialog on a listen server (item 2 of #299).

## The Irrigation Schedule dialog edits a copy (2026-12-23)

- [x] `gui/IrrigationScheduleDialog.lua`: `loadDraft` copies the schedule when the dialog populates; the day and hour handlers and Save use `self.draft`; `onClose` and `setSystemId` drop it; `populateDisplay` closes the dialog for a system that is not the local farm's. `src/CropStressManager.lua` `onOpenIrrigationDialog` and `src/IrrigationManager.lua` `isOwnedByFarm` (the live owner, never the id kept at registration).
- [~] In game (owed): on a listen server with two farms, press the hour and day buttons and close without Save, then open the dialog again: the schedule is unchanged. Press the key as the host: only the host farm's pivot opens; with no pivot of its own it says so.
- [ ] Known gaps, not part of this change: `getLocalFarmId` of `CropConsultant` (second part of #298); the HUD fallback for a farm with no tracked field.
