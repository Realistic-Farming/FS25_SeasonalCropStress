<div align="center">

# 🌱 FS25 Seasonal Crop Stress
### *Soil Moisture & Irrigation Manager*

[![Downloads](https://img.shields.io/github/downloads/TheCodingDad-TisonK/FS25_SeasonalCropStress/total?style=for-the-badge&logo=github&color=4caf50&logoColor=white)](https://github.com/TheCodingDad-TisonK/FS25_SeasonalCropStress/releases)
[![Release](https://img.shields.io/github/v/release/TheCodingDad-TisonK/FS25_SeasonalCropStress?style=for-the-badge&logo=tag&color=76c442&logoColor=white)](https://github.com/TheCodingDad-TisonK/FS25_SeasonalCropStress/releases/latest)
[![License](https://img.shields.io/badge/license-CC%20BY--NC--ND%204.0-lightgrey?style=for-the-badge&logo=creativecommons&logoColor=white)](https://creativecommons.org/licenses/by-nc-nd/4.0/)
<a href="https://paypal.me/TheCodingDad">
  <img src="https://www.paypalobjects.com/en_US/i/btn/btn_donate_LG.gif" alt="Donate via PayPal" height="50">
</a>

<br>

> *"I planted wheat in June and had a perfect field by August : until I didn't. Three days without rain during heading and I lost 40% of my yield. Never ignored the moisture gauge again."*

<br>

**FS25 farms look lush even when your crops are quietly dying of thirst. This mod changes that.**

Real soil moisture physics. Heat evaporates. Rain replenishes. Sandy soil drains fast; clay holds longer. When the soil cannot give a crop all the water it wants during the windows that matter most : wheat during heading, corn during pollination : the crop loses yield in proportion to the water it missed. Place a center-pivot irrigator, schedule it, and protect what you've grown.

`Singleplayer` • `Multiplayer (host-authoritative)` • `Persistent saves` • `EN / DE / FR / IT / NL / PL`

</div>

> [!TIP]
> Want to be part of our community? Share tips, report issues, and chat with other farmers on the **[FS25 Modding Community Discord](https://discord.gg/Th2pnq36)**!

---

## ✨ Features

### 💧 Soil Moisture Simulation

Every field independently tracks its moisture level (0-100%) driven by real in-game conditions.

| | Feature | Description |
|---|---|---|
| 💧 | **Per-field moisture tracking** | Each field has its own moisture level driven by weather |
| 🌡️ | **Seasonal evapotranspiration** | Heat and season affect how fast fields dry out |
| 🪨 | **Soil type modifiers** | Sandy drains 40% faster · Clay retains 30% longer · Loam is baseline |
| ☁️ | **Weather integration** | Rain events replenish moisture automatically |
| 💾 | **Full persistence** | Moisture and stress state saves with your farm |

### 🌾 Crop Stress & Yield

Each crop in the table has a critical growth window where water is essential. For most crops it runs from stem extension (or bud, or tuber start) to the end of grain, seed or tuber fill. Let them dry out and pay at harvest.

| Crop | Critical Window (growth stages) | Yield response (Ky) |
|---|---|---|
| 🌾 Wheat | Stem extension to grain fill (green middle 2 to green big 2) | 0.55 |
| 🌾 Barley | Stem extension to grain fill (green middle 2 to green big 2) | 0.55 |
| 🌽 Maize | Tasselling and silking (green big to harvest-ready green) | 1.0 |
| 🌼 Canola | Bolting to flowering and pod fill (green middle 2 to green big 2) | 1.0 |
| 🌻 Sunflower | Bud to seed fill (green middle 2 to green big 2) | 0.9 |
| 🫘 Soybean | Flowering to seed fill (green middle 2 to green big 2) | 0.9 |
| 🟣 Sugar Beet | Early growth (stages 2 to 4) | 1.0 |
| 🥔 Potato | Tuber start and bulking (green middle to green big) | 0.7 |

For the crops above, a crop in its winter state or its ripe (harvest-ready) state takes no drought loss. Maize can be chopped for silage at harvest-ready green, which is still inside its window (silking). Inside the window the mod adds up the water the crop wanted (potential transpiration) and the water the soil gave it (FAO-56 Ks). The loss is Ky times the share the crop missed (FAO-33), with the first 100 mm of the window counted as a full window. It can fall again when later rain or irrigation covers the rest of the window, and it is kept from the window's end to the harvest. The Max Yield Loss setting (30% by default, up to 75%) is a ceiling on the loss. Fields with no shortfall harvest at full yield.

### 🌡️ Heat and Frost

Wheat, barley and maize also take heat and frost stress, next to drought:

- **Heat** builds up at flowering in hot hours. For wheat and barley it starts above 30 °C and gets to the full rate at 34 °C. For maize it starts at 35 °C, at the full rate. When the soil moisture is above the moisture threshold of the crop in the table above, heat builds up at half rate.
- **Frost** builds up when the temperature stays at or below the frost threshold of the current growth stage for 2 hours in a row. The first cold hour costs nothing. The thresholds go from -11 °C (wheat and barley at tillering) to -2 °C (the later stages of wheat and barley, and all of the maize stages that take frost). The other stages take no frost stress.
- When the game gives no temperature reading, no heat or frost stress builds up. A tick that covers more than one game hour (a time skip) counts as one observed hour, and sleeping still ticks hour by hour, so heat and frost build up during sleep.
- Each of heat and frost costs at most 30% of the yield. At harvest, the three stresses multiply, and **Max Yield Loss** caps the combined loss.

Other crops take no heat or frost stress. On a map that gives a crop other growth-stage names, that crop can take less heat or frost stress, or none.

### 💦 Irrigation Infrastructure

Three placeables in **Shop to Buildings to Tools**:

| Placeable | Description |
|---|---|
| **Center Pivot** | Large circular coverage up to 200m radius |
| **Water Pump** | Powers nearby irrigation systems : place near any water source |
| **Drip Line** | Precise linear coverage along a field row |

Set irrigation schedules per system (active days and hours), including overnight wrap-around schedules. Use *Irrigate Now* for instant manual activation.

### 📊 Moisture HUD

Press `Alt+M` to open the field overlay. Shows every field growing a stress-tracked crop with:
- Color-coded moisture bar: **green** (≥40%) · **yellow** (≥25%) · **red** (<25%)
- Current growth stage
- Stress indicator (`!`) when drought stress is actively building
- **5-day moisture forecast** strip for the selected field

Drag the panel anywhere on screen: press `Shift+Alt+M` (or use FS25_MasterHUD's suite *Edit HUD Layout* action) to enter Edit Mode, then left-click drag. Right-click exits Edit Mode.

### 🌿 Crop Consultant

Open the Crop Consultant (*Open Crop Consultant* action - no default key, assign one under Options > Controls > Mods) for a risk-ranked field summary with plain-language recommendations.

Three alert tiers fire automatically as fields dry out:

```
💙 INFO     (40-50%)  "Field X getting dry : monitor conditions"       4s
🟡 WARNING  (25-40%)  "Field X moisture low : irrigation recommended"  6s
🔴 CRITICAL  (<25%)   "Field X at drought threshold : irrigate NOW!"   10s
```

12-hour per-field cooldown prevents alert spam. Alerts can be disabled or adjusted in Settings.

---

## ⚙️ Settings

Open via **ESC to Settings to Game Settings to Seasonal Crop Stress**.

| Setting | Options | Notes |
|---|---|---|
| **Enable mod** | On / Off | Stops simulation and hides HUD when disabled |
| **Difficulty** | Easy / Normal / Hard | Scales the yield cost of a water shortfall (x0.5 / x1 / x1.5) |
| **Evaporation Rate** | Slow / Normal / Fast | Fine-tune independently of difficulty |
| **Max Yield Loss** | 30% / 45% / 60% / 75% | Cap the combined harvest loss from drought, heat and frost |
| **Critical Threshold** | 15% / 25% / 35% | Moisture level of the critical alert outside a crop's drought window |
| **Irrigation Costs** | On / Off | Enable or disable hourly running costs |
| **Crop Alerts** | On / Off | Toggle the alert system entirely |
| **Alert Cooldown** | 4h / 8h / 12h / 24h | Control how often the same field can alert |
| **Debug Mode** | On / Off | Verbose simulation logging to `log.txt` |

> [!NOTE]
> Settings are **server-authoritative** in multiplayer : the host's settings are pushed to all clients on join.

---

## 🔌 Optional Mod Integration

All integrations are detected at runtime and fail gracefully if the mod is not installed.

| Mod | What it adds |
|---|---|
| **FS25_RealisticWeather** | Temperature and rainfall read from RW when present. SCS owns its own moisture simulation; irrigation stays within SCS. Harvest penalty deferred to RW when active. |
| **FS25_NPCFavor** | Alex Chen appears as an Agronomist NPC with favor quests: soil samples, irrigation checks, emergency water calls. |
| **FS25_SoilFertilizer** | Soil pH and organic matter adjust evapotranspiration per field. |
| **CoursePlay / AutoDrive** | Vehicle positions used for irrigation coverage refinement. |
| **UsedPlus** | Used-equipment marketplace listings only. Irrigation costs go through the vanilla fund system, and pump output does not track equipment wear. |

---

## 🛠️ Installation

**1. Download** `FS25_SeasonalCropStress.zip` from the [latest release](https://github.com/TheCodingDad-TisonK/FS25_SeasonalCropStress/releases/latest).

**2. Copy** the ZIP (do not extract) to your mods folder:

| Platform | Path |
|---|---|
| 🪟 Windows | `%USERPROFILE%\Documents\My Games\FarmingSimulator2025\mods\` |
| 🍎 macOS | `~/Library/Application Support/FarmingSimulator2025/mods/` |

**3. Enable** *Seasonal Crop Stress* in the in-game mod manager.

**4. Load** any career save : the mod activates automatically on load.

---

## 🎮 Quick Start

```
1. Load your farm : moisture monitoring activates immediately
2. Press Alt+M     to open the Field Moisture HUD
3. Click a field   to see its 5-day moisture forecast strip
4. Open the Crop Consultant (assign its key in Controls) to risk summary
5. Green = healthy · Yellow = needs attention · Red = irrigate NOW
6. Place a Water Pump near water, then a Center Pivot within 500m
7. Press E near the pivot (or your Irrigation Schedule key) to set your schedule
8. At harvest, drought-stressed fields yield less : plan ahead
```

> [!TIP]
> Open **ESC to Help to Seasonal Crop Stress** for a full in-game guide covering everything from reading the HUD to understanding growth stages.

---

## ⌨️ Key Bindings

| Keys | Action |
|---|---|
| `Alt+M` | Toggle the Field Moisture HUD |
| `Shift+Alt+M` | Toggle HUD Edit Mode - drag with `LMB` to reposition, `RMB` exits |
| *Open Irrigation Schedule* action | Open Irrigation Schedule dialog (no default key - assign under Options > Controls > Mods) |
| *Open Crop Consultant* action | Open Crop Consultant dialog (no default key - assign under Options > Controls > Mods) |
| *Open Crop Stress Settings* action | Open the settings panel (no default key - assign under Options > Controls > Mods) |
| `E` *(near pivot)* | Open schedule for that specific system |

---

## 🖥️ Console Commands

Open the developer console with the **`~`** key:

| Command | Arguments | Description |
|---|---|---|
| `csHelp` | : | List all Crop Stress commands |
| `csStatus` | : | System overview: fields, moisture, stress totals |
| `csSetMoisture` | `<fieldId> <0-1>` | Manually set a field's moisture level |
| `csForceStress` | `<fieldId>` | Hold a field's loss at the cap until its next sowing or regrowth (server) |
| `csSimulateHeat` | `[days]` | Simulate N days of extreme heat (38 °C, no rain). It also builds heat stress on wheat, barley and maize at flowering, if the game has a real temperature reading |
| `csDebugLog` | : | Toggle verbose debug logging to `log.txt` |

---

## ⚠️ Known Limitations

| Issue | Details |
|---|---|
| 🎨 **Placeholder 3D assets** | Irrigation placeables use minimal geometry. Center pivot arm does not rotate visually. Final art is in production. |
| 🔮 **Weather forecast** | 5-day forecast uses linear projection : does not reflect FS25's internal rain forecast events. |
| 🌐 **Multiplayer** | Simulation runs on host only. Clients see synced state but have no direct simulation authority. |
| 🤝 **NPCFavor progress** | NPC favor quest progress does not persist across savegame reloads in v1.0. |

---

## 🤝 Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup instructions, code standards, and the PR checklist.

Found a bug? [Open an issue](https://github.com/TheCodingDad-TisonK/FS25_SeasonalCropStress/issues/new/choose) : the template will guide you through what information is needed.

---

## 📋 Changelog

- **1.2.5.0** - Release gate. Experimental systems ship locked until deliberately released. Turn them on under the mod's settings, independent of difficulty. No systems are gated yet; the future #89 rebuild and moisture coupling rows are noted but not built. The F93 temperature fix stays in the stable baseline.

---

## 📝 License

This mod is licensed under **[CC BY-NC-ND 4.0](https://creativecommons.org/licenses/by-nc-nd/4.0/)**.

You may share it in its original form with attribution. You may not sell it, modify and redistribute it, or reupload it under a different name or authorship. Contributions via pull request are explicitly permitted and encouraged.

**Author:** TisonK · **Version:** 1.2.5.0

© 2026 TisonK : See [LICENSE](LICENSE) for full terms.

---

<div align="center">

*Farming Simulator 25 is published by GIANTS Software. This is an independent fan creation, not affiliated with or endorsed by GIANTS Software.*

*Water your fields or lose your harvest.* 🌾

</div>
