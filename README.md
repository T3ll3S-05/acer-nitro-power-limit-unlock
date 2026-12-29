# Acer Nitro V15 / V16 / V16S / V17 — All AMD & Intel Variants (A31, S41/S61/S71, I31) — BIOS & EC Power Limit Unlock Guide

[![Version](https://img.shields.io/github/v/release/T3ll3S-05/acer-nitro-power-limit-unlock?style=flat-square)](https://github.com/T3ll3S-05/acer-nitro-power-limit-unlock/releases)
![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11-0078D6?style=flat-square)
[![GitHub stars](https://img.shields.io/github/stars/T3ll3S-05/acer-nitro-power-limit-unlock?style=flat-square)](https://github.com/T3ll3S-05/acer-nitro-power-limit-unlock/stargazers)
[![Downloads](https://img.shields.io/github/downloads/T3ll3S-05/acer-nitro-power-limit-unlock/total?style=flat-square)](https://github.com/T3ll3S-05/acer-nitro-power-limit-unlock/releases)
[![Upstream](https://img.shields.io/badge/upstream-Faxcon%2Facer--nitro--power--limit--unlock-blue?style=flat-square)](https://github.com/Faxcon/acer-nitro-power-limit-unlock)
[![License](https://img.shields.io/badge/license-AGPL--3.0-green?style=flat-square)](#7-license)

> [!NOTE]
> **Hardened Fork (`v0.4.6-fork`, based on upstream `v0.3.0`)** — Re-engineered for **zero-drain reliability (Adaptive Dual-Pace Always-On default)**, **outlier-safe Phase-Lock & Thermal-Aggressive EC Guard**, **dynamic AMD/Intel ACPI thermal discovery**, **maximum stability (`~90%+` less EC traffic than `v0.3.0`)**, **always-on session stats & sanitized diagnostic reports**, and **model-aware hardware safety**.

### ✨ What's New in This Fork (`v0.3.0` → `v0.4.6-fork`)

| Feature | What It Does | Impact |
| :--- | :--- | :--- |
| **⚡ Adaptive Dual-Pace Always-On (Default)** | Keeps `IIN_HOST` armed continuously on barrel AC using two zero-drain speeds: **Load Pace** (`150 ms` + up to `3800 ms` quiet) whenever `dGPU >= 28 W`, `Est. DC >= 78 W`, `+20 W` ramp (`>= 68 W`), warm/hot silicon (`>= 75 C` GPU), or any discharge; and **Idle Pace** (`500 ms` wait interruptible in **`100 ms`** zero-EC telemetry slices + up to `4200 ms` quiet) for desktop, browser, media playback, and external displays. Any 3D launch, load spike, discharge, or `>= 40 mWh` drop cancels the `500 ms` wait in `<= 100 ms`. | **Zero mid-load dead zone**, **`~90%+` less EC traffic** than `v0.3.0`, `0.00 W` battery drain |
| **🌡️ Thermal-Aggressive EC Guard & Dynamic ACPI Zones** | Automatically discovers **all** AMD & Intel ACPI thermal zones via wildcard English PDH (`\Thermal Zone Information(*)\Temperature`) and tightens Phase-Lock quiet sleep whenever the EC heats up (`<= 2000 ms` at `>= 80 C` GPU / `>= 84 C` CPU; `<= 1200 ms` at `>= 84 C` GPU / `>= 88 C` CPU), with outlier-resistant cold Phase-Lock (`2nd-min`), gentle cold early-reset step-down, and **2-strike fast hot recalibration**. | Prevents late catches & drain during hot gaming without cold rapid-poll storms |
| **🛡️ OS Event Shield (`SystemEventShieldV1`)** | 7 native Windows kernel callbacks + x64-aligned WTS session monitoring (`<0.35 ms`, `0` EC calls). Automatically closes `PawnIO` and pauses EC writes for `1.5–5 s` during **NitroSense / Power Plan switches** *(filtering Windows Game Mode `mode >= 5` Alt+Tab focus transitions!)*, **`Win+L` Lock/Unlock**, **Fast User Switching**, **Lid Close/Open** *(automatically skipped in clamshell mode when an external display is connected)*, **Display Off/Wake**, **Energy Saver**, and **Sleep/Modern Standby**. | Prevents EC / `ACPI.sys` race collisions with zero false Alt+Tab or clamshell pauses |
| **🔒 Phase-Locked 2-Burst EC (`SmbusIinEcBridgeV7`)** | Self-calibrates the EC reset cycle (`~5.1–5.6 s` on `ANV16-42`, `~5.4–7.9 s` on Intel `ANV16S-71`) only after syncing to a true EC clock edge, retains a 30-cycle (`~2.5 min`) outlier-resistant window, aborts silent sleep on `>= 40 mWh` capacity drops, and uses atomic **2-burst** SMBus transactions + `25 ms` post-write settle + `WaitEcPortQuiet(40)` (`0x33` mask, no `DrainObf()`) + spin-throttled waits. | **`0` `ACPI 15` errors**; ultra-low `WriteVerifyRetries` & zero `DrainObf()` corruption |
| **💤 Upgraded Optional `Smart` Mode (`-Mode Smart`)** | Still available for users who want `0` EC / `PawnIO` traffic at idle (`EcoStandby`). Now also wakes on **`dGPU >= 28 W & Est. DC >= 74 W`** (mid-load 3D / emulators), **`dGPU >= 18 W & Est. DC >= 92 W`** (Intel HX + light GPU), and **`>= 40 mWh` capacity drop**, with adaptive `20 s` in-game cooldown at `dGPU >= 25 W & Est. DC >= 65 W` (`5 s` on game close). | Optional `0` EC idle mode without mid-load micro-bleed |
| **📊 Live Power Monitor, Stats, Reports & 1-Click Menu** | Flicker-free color-coded `-Action Power` live dashboard (`<= 82` cols, dynamic ACPI thermal label), always-on daemon logger (**`-Action Stats`** / **`-Action History`**), sanitized **`-Action ExportReport`** for GitHub Issues, and optional **`SmbusIinFix_Menu.cmd`** 1-click launcher. | **No Admin required** to view live power, full history, or export reports (`0` EC calls) |
| **🧭 Model-Aware Limits & Hardened Fork** | Fast Registry SMBIOS + WMI variant detection, hard `180W` ceiling (`ANV16S-71` capped at `170W`), removed upstream auto-overwrite updaters (`-Action CheckUpstream` read-only), hardened `%ProgramData%` NTFS ACLs, and `WaitEcPortQuiet(100)` ported to `ACTPFix`/`ProjectHookFix`. | Never overwritten by upstream; rock-solid boot/wake/session reliability |

> **Live-Test Note:** In `SmbusIinFix`, **only `ANV16-42` (`KH62H`)** has been live-tested at **`180W` (`0x1200`)** — verified across 6+ continuous hours at **`0 mWh` lost / `0.00 W` battery drain** and **`0` ACPI EventID 15 errors**.

<details>
<summary><b>📋 Full Technical Changelog (v0.3.0 → v0.4.6-fork)</b></summary>

- **`SmbusIinFix` (`ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`, `ANV16S-71`, `ANV16-71`):**
  - **`v0.4.6-fork`:** Hardened Phase-Lock calibration based on 6+ hour live telemetry: added **outlier-resistant `Get-PhaseCalibrationBaselineMs`** (`2nd-min` over the 30-cycle window when cold so a single transient glitch never collapses `PhaseQuiet` to `0 ms` and triggers a 2.5-minute rapid-poll storm; strict `min` immediately when hot or during early resets), **gentle cold early-reset step-down** (`baseSleep - 800 ms`, floor `1500 ms` on cold jitter while keeping aggressive `2-strike` reset when hot `>= 80 C`), refined Idle-pace `calDelta` subtraction (`IdlePoll / 3` instead of `IdlePoll - 50`, restoring `~3.8–4.2 s` `PhaseQuiet` and cutting Idle EC traffic further), and increased post-write SMBus settle (`10 ms → 25 ms`, cutting torn-word readback retries & benign `[WARN]` log noise while still counting every retry in `session_stats.json`). Upgraded `SystemPowerTelemetryV1` and `CtlPowerMonitorV2` to **wildcard English PDH thermal discovery** (`\Thermal Zone Information(*)\Temperature` via `PdhGetFormattedCounterArrayW` with reusable unmanaged buffer, dynamically displaying the active AMD/Intel ACPI zone). Added **`dGPU >= 18 W & Est. DC >= 92 W`** wake (`16 W & 84 W` hold) in optional `Smart` mode for Intel Raptor Lake-HX + light GPU workloads. Added sanitized **`-Action ExportReport`** (`-Action Report`, no Admin required) and optional **`SmbusIinFix_Menu.cmd`** 1-click launcher (copied to `%ProgramData%\SmbusIinFix` on install). Preserves user-selected `Mode` across `v0.4.5+` upgrades and syncs live `PhaseQuietMs` in `session_stats.json`.
  - **`v0.4.5-fork`:** Switched default mode to **Adaptive Dual-Pace Always-On** (`Mode = "AlwaysOn"`: `150 ms` Load Pace / `500 ms` `100 ms`-sliced interruptible Idle Pace with `10 s` hold hysteresis, `IdlePollIntervalMs` config option, Idle-pace `calDelta` subtraction so the learned EC period never drifts high, and `TimeActiveLoadSec` / `TimeActiveIdleSec` tracking in `session_stats.json`). Added **Thermal-Aggressive EC Guard** (tightens quiet sleep to `<= 2000 ms` at `>= 80 C` GPU / `>= 84 C` CPU and `<= 1200 ms` at `>= 84 C` GPU / `>= 88 C` CPU, plus 2-strike fast recalibration on consecutive early EC resets and `>= 40 mWh` abort threshold with non-double-shrinking drain-abort tracking). Fixed **Windows Game Mode (`mode >= 5`)** false-positive `Event Shield` pauses during Alt+Tab / fullscreen switches. Fixed **Suspend / Resume / `EventPaused` state-machine bugs**: always restores `daemon_state.json` & `session_stats.json` on `Event Shield` resume (eliminating stuck purple `EVENTPAUSED`), auto-recovers missed `_isSuspended` wake callbacks (`OnWallOrMonoJumpDetected()`, `Display Wake`, and `~15 s` live display-ON watchdog while keeping Modern Standby S0ix safe), publishes `Standby` on post-resume diagnostic error, immediately closes `PawnIO` when unplugging from USB-C PD, and deduplicated repeated phase-lock reset blocks. Upgraded optional `Smart` mode with `dGPU >= 28 W & Est. DC >= 74 W` wake, `>= 40 mWh` `EcoStandby` wake, and `dGPU >= 25 W & Est. DC >= 65 W` `20 s` adaptive cooldown. Updated `-Action Power` legend, `-Action Stats` Load/Idle breakdown, and `-Action Status` pace readout.
  - Added **Always-On Persistent Stats & Drain Audit Logger (`session_stats.json` + 1-min rolling `telemetry_history.csv`)** inside the daemon (`0` extra EC calls): continuously records ALL AVG vs ACTIVE AVG vs MAX power (APU, dGPU, Silicon, Sys DC, DPM-clamped Est. DC), GPU & CPU/ACPI (`\_TZ.TZ01`) temps, Active vs EcoStandby vs EventPaused time breakdown, peak silicon context, and a timestamped **AC Drain Events timeline**. Viewable anytime without Admin via **`-Action Stats`** / **`-Action History`** (`-Tail N`) and zeroed cleanly without restarting via **`-Action ResetStats`**.
  - Added **Total-DC On-Demand Smart Mode (`Mode = "Smart"`, optional)** with `EcoStandby` (`PawnIO` closed, `0` EC calls), `SystemPowerTelemetryV1` (English PDH `Energy Meter` + `Thermal Zone Information`, `DEVPKEY_Device_PowerData` D0-gated `NVML`, Acer `SYSTEM_BATTERY_STATE` sign-aware drain + `RemainingCapacity` mWh fix, and unified `CPU%*0.80` DC fallback), instant Tier-1 wake (`>= 112 W` DC, predictive `+15 W` ramp at `>= 96 W` DC, `>= 0.15 W` drain, or `>= 40 mWh` drop), `400 ms`-debounced Tier-2 wake (`>= 102 W` DC or `dGPU >= 28 W & Est. DC >= 74 W`), and adaptive cooldown (`5 s` on game close; `20 s` in-game grace while `dGPU >= 25 W && EstDC >= 65 W`).
  - Added **`SystemEventShieldV1`** (Session-0 safe, zero-HWND): `PowerRegisterSuspendResumeNotification` (crisp `3.5 s` resume settle override), `PowerSettingRegisterNotification` (Display, PowerScheme, AC/DC, Energy Saver, and external-display-aware Lid Open/Close via Session-0 `cfgmgr32` PnP — skips Lid pause automatically when an external display is connected while keeping `PBT_APMSUSPEND` sleep safety), `PowerRegisterForEffectivePowerModeNotifications`, `PowerGetActiveScheme`, and x64-aligned `WTSINFOEXW` Console Session / `Win+L` Lock detection.
  - Upgraded to **`SmbusIinEcBridgeV7`**: atomic 2-burst SMBus reads/writes, `WaitEcPortQuiet(40)` (`0x33` mask), removed `DrainObf()`, `BeginBurst()` pre-quiet check, `Thread.SpinWait(64)` VM-EXIT throttling, tighter burst timeouts, `EcBusyForOsException` polite yield, and phase-synced `PhaseLock` quiet sleep (30-cycle minimum retention, `3800 ms` cap, instant `>= 50 mWh` drop abort, and `Priority 5` task scheduling so `AboveNormal` burst threads are never preempted by normal-priority games).
  - Added **`-Action Power`** (`Watts`/`Monitor` — flicker-free color-coded `82`-col dashboard with session timer, Curr/Min/Avg/Max for APU, dGPU, Silicon Total, calibrated load-scaled `Est. Total DC` with DPM stale-charge clamp, GPU & CPU/ACPI temperatures, true `RemainingCapacity` `mWh`/`Wh` Battery Drain Guard `Ever Drained?` tracker, live profile/mode sync, `[R]` live reset, `[Q]` exit, and separated static legend), **`-Action SetMode`**, **`-Action Recommend`**, **`-Action Restart`**, **`-Action CheckUpstream`**, interactive profile selector (`150W` / `160W` / `170W` / `180W`, hard cap `180W` / `0x1200`), live `daemon_state.json` status, `PT20S` boot delay, early `Global\SmbusIinFix_Daemon` mutex guard, PID-reuse fix, USB-C PD low-churn Standby, cold-boot PawnIO retries, monotonic `Stopwatch` timers, and atomic `config.json` writes.
- **`ACTPFix` & `ProjectHookFix`:**
  - Ported `WaitEcPortQuiet(100)` (`0x33` mask), removed `DrainObf()`, lowered priority to `AboveNormal`, and fixed retry backoff (`ActpEcBridgeV3`, `ProjectHookEcBridgeV3`).
  - Added model-aware wattage ceilings (`ACTPFix`: compact `ANV15-*` / slim `ANV16S-*` / `ANV17-I31` capped at `0x07` [180 W] without `-Force`, `0x08` [230 W] allowed on `ANV16-72`; `ProjectHookFix`: `0x08` [180 W] default / `0x0A` [230 W] allowlist) + interactive selectors.
  - Added Modern Standby wake trigger (`Kernel-Power` Event ID `507`), boot-only delay, fast non-admin fail-fast, 512 KB log rotation, `WorldSid` mutex ACL, and `SYSTEM` SID (`S-1-5-18`) detection fix.
- **Security & Fork Hygiene (All 3 Packages):**
  - Removed upstream auto-overwrite updater scripts (`*_updater.ps1`), Toast tasks, and `acernitrofix://` URI handler (auto-cleaned on `Install`/`Uninstall`).
  - Hardened `%ProgramData%` NTFS ACLs (`SYSTEM` + `Administrators` FullControl, `Users` ReadAndExecute only) and prioritized official `Program Files\PawnIO\PawnIOLib.dll`.

</details>

A comprehensive technical guide covering the root causes of the **~135 W input power limit** and **Hybrid Power battery drain** observed across Acer Nitro V15, V16, V16S, and V17 laptops, along with safe runtime unlock solutions, a full BIOS/model compatibility matrix, and setup instructions.

> [!IMPORTANT]
> The tools in this repository **do not modify or flash your BIOS**. They adjust Embedded Controller (EC) or Charger IC power-limit registers at runtime over standard ACPI EC I/O ports (`0x62` / `0x66`) using the official signed **PawnIO** driver (`LpcACPIEC.bin`) on Windows—keeping Windows **Core Isolation (Memory Integrity) ON** *(Linux support is planned for the future)*. Every script verifies your **laptop model variant (CIM/WMI)**, enforces **per-model safe wattage ceilings**, hardens install folder NTFS permissions, and uses Scheduled Tasks to re-apply or maintain the configuration automatically at boot, logon, and wake from Sleep/Hibernate/Modern Standby.

---

## Table of Contents

1. [What Problem Are We Solving? (Input Power Limit, Hybrid Power & Battery Drain)](#1-what-problem-are-we-solving-input-power-limit-hybrid-power--battery-drain)
2. [Technical Root Causes & How the Solutions Work](#2-technical-root-causes--how-the-solutions-work)
3. [Device & BIOS Variant Compatibility Matrix](#3-device--bios-variant-compatibility-matrix)
4. [Windows Installation & Management (PowerShell + PawnIO)](#4-windows-installation--management-powershell--pawnio)
5. [Important Warnings & Disclaimer](#5-important-warnings--disclaimer)
6. [Credits & Upstream Attribution](#6-credits--upstream-attribution)
7. [License](#7-license)

---

## 1. What Problem Are We Solving? (Input Power Limit, Hybrid Power & Battery Drain)

On many Acer Nitro V15, V16, V16S, and V17 laptops, total wall/adapter power delivery is artificially capped at **~135 W** under heavy gaming, rendering, or combined CPU+GPU workloads—even when the hardware and power adapter are capable of more.

- **Input Power Limit:**  
  In wall-meter measurements on the reference `ANV16-41` unit (BIOS `1.04` → `1.05`), BIOS `1.04` could pull over 200 W from the wall with a 230 W adapter. After updating to BIOS `1.05`, the exact same hardware was restricted to ~138 W at the wall with the stock charger and ~143 W with a 230 W charger—corresponding to a fixed **~135 W** input limit inside the laptop.
- **Hybrid Power & Battery Drain:**  
  Under sustained full load, a modern CPU and dedicated NVIDIA RTX GPU can easily draw 150 W–200 W+ combined. When the laptop refuses to pull more than ~135 W from the DC barrel input, Acer's **Hybrid Power** mechanism makes up the deficit by **discharging the internal battery even while plugged in**. Over time, this causes **battery drain during gaming/heavy load** and sudden performance throttling once the battery drops below a protection threshold.
- **Why Simply Buying a Higher-Wattage Charger Fails:**  
  Because the cap is enforced in firmware (**UEFI DXE and/or Embedded Controller**) rather than purely by the external brick, plugging in a 180 W, 230 W, or 330 W power adapter does **not** raise the limit on affected models until the corresponding EC byte is updated.

---

## 2. Technical Root Causes & How the Solutions Work

Static reverse-engineering of UEFI DXE, SMM, ACPI, and EC firmware across Acer Nitro BIOS builds revealed that Acer uses two different ODM platforms—**Compal** and **Quanta**—even within the same model series, and that newer Compal EC firmware (`KH62H`/`KH62K`) locks its internal adapter table in EC Flash ROM. Consequently, there are **three** separate fix packages:

### Why Not Patch & Flash the BIOS?
Directly modifying UEFI DXE modules (`ProjectHookDxe` or `A01ODMDxeDriver`) or the EC firmware region (`HFDM`-verified SHA-256 + PKCS#7 RSA-signed capsules) triggers **AMD PSP**, **Intel Boot Guard**, or Insyde Secure Flash verification failures, which block flashing or prevent the laptop from booting (**brick risk**).  
Instead, our scripts use the signed kernel driver **[PawnIO](https://pawnio.eu)** and its official signed **`LpcACPIEC.bin`** module to safely access ACPI EC ports (`0x62` Data / `0x66` Command-Status) at runtime. No firmware is overwritten on the SPI flash chip.

### 2.1. `ProjectHookFix` (Compal `ANV16-41` — EC RAM `0x04`)
- **How the Limit Is Implemented:**  
  On AMD Compal models (`ANV16-41`, `ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`), the UEFI DXE driver **`ProjectHookDxe`** writes a hardcoded **`0x06`** (~135 W limit) to `0xFC7E0804` (**EC RAM offset `0x04`**) on every boot (`mov dl, 6; mov cl, 4`). *(In `ANV16-41` BIOS `1.04`, it wrote `0x0A`.)*
  - **Adapter-budget scaling (`EC[0xED35]`):** the adapter-power budget scales with `EC[0x04]` (`0x06 → 135 W`, `0x08 → 180 W`, `0x0A → 230 W`); on `ANV16-41` (`V1.05`) `0xF668/0xF669` current/power thresholds are raised dynamically accordingly, but on `ANV16-42` / `ANV16-61` / `ANV17-41` / `ANV17-61` (`KH62H`/`KH62K`) `0xF668/F669` is hardcoded `0x35/0x2D` and `EC[0xED35]` effectively stays at 135 W while `EC[0x04] = 0x06`.
- **How We Bypass It (and Why `ANV16-42` / `ANV16-61` / `ANV17-41` / `ANV17-61` Need `SmbusIinFix` Instead):**  
  `ProjectHookFix/projecthookfix_pawnio.ps1` verifies the laptop model (`ANV16-41`), acquires the `\BaseNamedObjects\Access_EC` mutex, executes the ACPI EC write sequence (`0x66 <- 0x81`, `0x62 <- 0x04`, `0x62 <- 0x0A`), and reads back `0x04` via command `0x80` to verify `0x0A`.
  - On **`ANV16-41`**, the EC dynamically scales `0xF668/0xF669` and the Charger IC input current limit, removing the 135 W cap until the next reboot/EC reset.
  - On **`ANV16-42` / `ANV16-61` / `ANV17-41` / `ANV17-61` (`KH62H` / `KH62K`)**, changing `EC[0x04]` to `0x08`/`0x0A` **must NOT be used** because EC Flash ROM locks drop AC draw to ~60 W fallback (`-63.6 W` battery drain). Instead, leave `EC[0x04] = 0x06` and use **`SmbusIinFix`** (see [Section 2.3](#23-smbusiinfix-compal-ec-smbus-smpr)).

### 2.2. `ACTPFix` (Quanta 8051 EC Platforms — `ACTP` / EC RAM `0x6D`)
- **How the Limit Is Implemented:**  
  On Quanta `ITE EC-V14.0` (8051 EC) models—spanning both AMD (`ANV15-41`, `ANV15-42`, `ANV15-A31`, `ANV16S-41`, `ANV16S-61`) and Intel (`ANV15-51`, `ANV15-52`, `ANV16-72`)—adapter wattage is controlled via the **`ACTP`** byte:
  - Internal EC XDATA **`0x056D`**, MMIO **`0xFE70856D`**, and ACPI port `0x62/0x66` offset **`0x6D`** all refer to the same byte (`MOV DPH, #0x05`).
  - During boot, **`A01ODMDxeDriver`** writes **`0x02` (`135 W`)** to `0xFE70856D` (and `out 0x6E, 0x98`). Even on `ANV16S-41 / ANV16S-61`, where the EC firmware (`ZPM $1.08`) initially boots with `0x08` (`230 W`), `A01ODMDxeDriver` **overwrites it back down to `0x02` (`135 W`)** during DXE boot!
  - The EC polling loop checks `EC[0x056D] != EC[0x0361]` and automatically updates the active adapter wattage table and charger input current limit whenever `0x6D` changes.
  - Quanta `ACTP` codes (full mapping tables):  
    - **Old Quanta table** (`ZYT.fd`, `ZYTA.fd`): `0x00 = 65 W`, `0x01 = 90 W`, `0x02 = 135 W`, **`0x07` *(and `default`)* = 180 W (`0x00B4`)**, `0x08 = 230 W`, `0x05 = 280 W`, `0x09 = 330 W`.  
    - **New Quanta table** (`ZKB.fd`, `ZPQf.fd`, `ZYQf.fd`, `ZPI_V1_50.fd`): `0x04 = 45 W`, `0x00` *(and `default`)* `= 65 W`, `0x01 = 90 W`, `0x06 = 100 W`, `0x02 = 135 W`, `0x0A = 140 W`, **`0x07 = 180 W` (`0x00B4`)**, **`0x08 = 230 W` (`0x00E6`)**.  
    - **Everyday use:** `0x02 = 135 W`, **`0x07 = 180 W`**, **`0x08 = 230 W`**; *(Warning: **`0x06` [100 W] maps to `0x0280` [640] in the Charger `IIN_HOST` table—never write `0x06`**; `actpfix_pawnio.ps1` now blocks `0x06` automatically)*.
  - Deep EC audits and live testing on **`ANV16-72` (`ZPI_V1_50`, verified working)** plus deep EC audits on **`ANV16S-61` (`ZPQf`/`ZPQ2f`)** confirmed **zero runtime resets** of `EC[0x056D]` (no `SMPR` polling needed—**`ACTPFix`** is the complete solution). Unlike Compal `KH62H`/`KH62K`, their Charger `IIN_HOST` tables (`0x07 -> 0x1180`, `0x08 -> 0x1600`) and DXE/SMM current tables (`0x07 -> 9470 mA`, `0x08 -> 12110 mA`) are **unlocked** (no `0xFF` entries).
- **How We Bypass It:**  
  `ACTPFix/actpfix_pawnio.ps1` verifies the laptop variant and model wattage limits, then uses a zero-allocation C# helper (`ActpEcBridgeV3`) with **EC quiet-wait (`0x33` mask) + ACPI Burst Mode (`0x82`/`0x83`, guaranteed cleanup in `finally`)** to avoid Windows `acpi.sys` SCI interrupt race timeouts (`OBF` timeout):
  1. Reads `EC RAM 0x6D` first as a safety check (aborts unless `Before` is `0x02` or already at target, unless `-Force` is passed; supports `-ReadOnly` for safe inspection).
  2. Writes **`0x07` (`180 W`)** by default (or **`0x08` (`230 W`)** with `-TargetValue 0x08`) and reads back to confirm.

### 2.3. `SmbusIinFix` (Compal EC SMBus `SMPR`)
- **Why `ProjectHookFix` Failed on `ANV16-42` / `ANV16-61` / `ANV17-41` / `ANV17-61` (`KH62H` V1.11 & V1.15, `KH62K` V1.15):**  
  1. **EC Flash ROM Locks (`0x8682..0x8707`):** In `KH62H` (both `V1.11` and `V1.15`) and `KH62K` (`V1.15`), the `IIN_HOST` lookup table only enables the `135 W` row (`idx 4`, `tag = 0x26`), while all `180–330 W` rows (`idx 5..8`, `13..16`) have their tag bytes patched to **`0xFF` (disabled)**. Setting `EC[0x04]` to `0x08`/`0x0A` causes a table miss and drops AC wall input to **~55–60 W** (`-63.6 W` battery drain on live `Ryzen 7 260 + RTX 5060` hardware).
  2. **Hardcoded Thresholds & Isolated MMIO/Bridges:** `0xF668/0xF669` is unconditionally overwritten with `0x35/0x2D` (`53/45`), the `ERIB/ERBD` indirect bridge (`0xD0`/`0xA1`) returns `0x00`, and `H2RAM` MMIO blocks `0xF6xx/0xF7xx` return `0xFF`. Downgrading BIOS from `V1.15` to `V1.11` has no effect because the `0x8682` table and charger loop are identical.
- **How `SmbusIinFix` Solves It (EC ACPI SMBus Mailbox `SMPR` -> TI `BQ24780S` `0x3F`):**  
  Although direct EC Flash/MMIO regions are locked, the EC's ACPI SMBus mailbox (**`SMPR` `EC[0xF460..0xF488]`**, commands `0x08` WriteWord / `0x09` ReadWord) works over **PawnIO + `LpcACPIEC.bin`**:
  - **Verified Hardware & `5 mΩ` Shunt Scaling:** On SMBus channel `0`, slave `0x12`, the Charger IC reports `0xFE = 0x0040` (**Texas Instruments**) and `0xFF = 0x0038` (**`BQ24780S` / `BQ2478x`**). Because `KH62H` (`0x1483d`, `EC[0xF7FC] = 0x05`) scales table values by `0.5×` and the board uses `Rac = 5 mΩ`, **effective input current = `2 × register value`**:
    - `0x0CC0` (`3264 × 2 = 6528 mA`, ~127 W DC @ 19.5 V — EC stock 135 W profile)
    - **`0x0F00`** (`3840 × 2 = 7680 mA`, **~150 W DC @ 19.5 V** — **`150W` conservative profile**, lowest VRM/brick heat, min 180 W brick)
    - **`0x1000`** (`4096 × 2 = 8192 mA`, **~160 W DC @ 19.5 V** — **`160W` balanced default profile**, min 180 W brick)
    - **`0x1100`** (`4352 × 2 = 8704 mA`, **~170 W DC @ 19.5 V** — **`170W` max safe profile for 180 W bricks** [~10 W OCP headroom] & recommended ceiling for slim **`ANV16S-71`**)
    - **`0x1200`** (`4608 × 2 = 9216 mA`, **~180 W DC @ 19.5 V** — **`180W` hard ceiling profile**, **requires a 230 W barrel adapter**; values `> 0x1200` / >180 W are strictly blocked to protect 135 W-class motherboard DC-in stages)
  - **Adaptive Dual-Pace Always-On Engine, Thermal Guard, OS Event Shield & Phase-Locked Watchdog (`SmbusIinEcBridgeV7` + `SystemEventShieldV1`):** Because the EC charger loop resets `0x3F` back to `0x0CC0` periodically (~5.6 s on `KH62H`, ~5.4–7.9 s on Intel `$KH63U`), **`SmbusIinFix`** leaves `EC[0x04]` at stock `0x06` and runs a `SYSTEM` daemon (`SmbusIinFix/smbus_iin_daemon.ps1`) with variant + per-model wattage ceiling verification, boot PawnIO open retries, fail-safe hardware ID checks, polite EC quiet-wait + atomic **2-burst** SMBus transactions (`SmbusIinEcBridgeV7`), OS Event Shield (`SystemEventShieldV1`), mandatory write readback verification, monotonic `Stopwatch` timers, and SMBus glitch filtering:
    - **Active — Adaptive Dual-Pace (`Mode = "AlwaysOn"`, default on Barrel AC):** Keeps `IIN_HOST` raised continuously (zero mid-load dead zone) with **two zero-drain paces** + **Thermal-Aggressive EC Guard**:
      - **Load Pace (`150 ms` + up to `3800 ms` quiet):** Used for `dGPU >= 28 W`, `Est. DC >= 78 W`, `+20 W` ramp (`>= 68 W`), warm/hot silicon (`>= 75 C` GPU), or any discharge (plus initial 10 s calibration).
      - **Idle Pace (`500 ms` interruptible in `100 ms` zero-EC slices + up to `4200 ms` quiet):** Used for desktop, browser, media playback, and external displays (`~90%+` less EC traffic than `v0.3.0`). Any 3D launch, load spike, discharge, or `>= 40 mWh` drop cancels the `500 ms` wait in `<= 100 ms`.
      - **Thermal Guard & Outlier-Safe Phase-Lock:** Dynamically discovers all AMD & Intel ACPI thermal zones, tightens quiet sleep to `<= 2000 ms` at `>= 80 C` GPU / `>= 84 C` CPU (`<= 1200 ms` at `>= 84 C` GPU / `>= 88 C` CPU), ignores single cold outlier glitches (`2nd-min`), steps down gently when cold, and uses `2-strike` fast recalibration when hot.
    - **EcoStandby (`Mode = "Smart"`, optional — Idle / Browser / Light Use):** Closes the `PawnIO` handle completely (**`0` `PawnIO` IOCTLs, `0` EC port `0x62/0x66` accesses, `0` `ACPI EventID 15`**). Polls native Windows zero-EC power sensors every `200 ms`, wakes **instantly (`0 ms`)** on `>= 112 W` Est. DC, fast upward ramp (`>= 96 W` with `+15 W` jump), `>= 0.15 W` discharge, or `>= 40 mWh` drop (or after `400 ms` sustained `>= 102 W` DC / **`dGPU >= 28 W & Est. DC >= 74 W`** / **`dGPU >= 18 W & Est. DC >= 92 W`**), and uses adaptive cooldown (`5 s` on game close; `20 s` in-game grace while `dGPU >= 25 W & Est. DC >= 65 W`).
    - **EventPaused (`SystemEventShieldV1`):** Automatically closes `PawnIO` and pauses EC traffic for `1.5–5 s` during Suspend/Resume, Lid Close/Open *(skipped when an external display is connected)*, Display Off/Wake, NitroSense/Power Plan switches *(ignoring Windows Game Mode `mode >= 5` Alt+Tab toggles)*, Energy Saver toggles, `Win+L` Lock/Unlock, and Fast User Switching.
    - **Standby (Battery / USB-C PD):** On battery, PawnIO handle closed and OS-only check every `1500 ms`; on USB-C PD (`ACLine=1`, `EC[0x04] != 0x06`), checks only `EC[0x04]` every `>= 3000 ms` with **zero SMBus traffic and zero log spam**, and automatically resumes when barrel AC is reconnected or after Sleep/Hibernation/Modern Standby resume.
  - **Hardware Coverage:** Live testing on `ANV16-42` (`KH62H`) and `ANV16S-71` (`$KH63U`) confirmed TI `BQ24780S` (`0x0040`/`0x0038`) + `5 mΩ` shunt scaling and successful `IIN_HOST` enforcement. All four AMD packages (`ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`) contain byte-identical **`KH62H.bin`** (Phoenix/Hawk) and **`KH62K.bin`** (Strix/Krackan) images, and Intel Compal **`ANV16S-71`** (`EC+0x086c0`) and **`ANV16-71`** (`EC+0x082db`) share the same `>135 W` `0xFF` lock + `SMPR` mailbox architecture.

### 2.4. Exceptions & Special Cases
- **`ANV16-A31` (`ZKPf` / `ZKP2f`):** Uses `ITE51300` EC and `A01ODMDxeDriver` already writes **`ACTP = 0x07` (`180 W`)** out of the box—no 135 W lock exists.
- **`ANV17-I31` (Intel / Insyde / Quanta `ITE51300-SB`, `ITE51300-SB-V.00220251025`, new variant):** `ME_BIOS.bin` (`d5bd54357b8f`); Quanta `ITE51300` EC family (version block at `0x147760` structurally identical to `ANV16-A31` `ZKPf`/`ZKP2f`, closest profile factory 180 W `ACTP=7`; **not** `ITE EC-V14.0`); ACPI `EC0` = `PNP0C09`, ports `0x62/0x66`. **No `A01ODMDxeDriver`, no `ACTP`, no `FE70856D` / `0xFE70856D` `0x02` write, no `SMPR` charger lock** in the decompressed DXE volume; `MSR_PL1 (0x610)` only read via `rdmsr`, no `wrmsr`; flash package ships **no EC binary**. **Solution:** Quanta ACTP `0x6D` method (`0x6D <- 0x07` / `0x08`)—run `actpfix_pawnio.ps1 -ReadOnly` first (`EC[0x6D] = 0x07` → no ACTP limit; `0x02` → ACTP method; read timeout → abort); **not live-tested yet**.
- **`ANV16S-71` (`BALTIKA_L151`, V1.06 `$KH63U`):** Intel Compal platform with `>135 W` `0xFF` Charger `IIN_HOST` lock (`EC+0x086c0`), `5 mΩ` shunt (`0x0CC0` stock), and periodic EC resets (~5.4–7.9 s). Live testing confirmed `0x0040`/`0x0038` TI `BQ24780S` and `SmbusIinFix` v0.3.0 (`SmbusIinEcBridgeV3` + 150 ms polling + write readback verification) specifically addresses `$KH63U` SMBus bus contention.
- **`ANV16-71` (`COMPAL_JH63T`, V1.11 `$KH62T`):** Intel Compal platform with the same `>135 W` `0xFF` Charger `IIN_HOST` lock (`EC+0x082db`, `0x0CC0` @ `5 mΩ`, periodic EC resets) as `ANV16-42` (`KH62H`). Do **not** raise `EC[0x04]` alone. **`SmbusIinFix`** (`SMPR` `0x3F` polling while keeping `EC[0x04] = 0x06`) is expected to raise Charger `IIN_HOST`.

---

## 3. Device & BIOS Variant Compatibility Matrix

| Model / Variant | Platform & ODM | Analyzed BIOS File / Version | Power Limit Mechanism | Applicable Fix & Safe Limits | Live Test Status |
|---|---|---|---|---|---|
| **ANV16-41** | AMD (Phoenix Zen4, 85 W GPU) / Compal | `anv16-41_1.05_bios.bin` (`V1.05 $JH6FH`) | `ProjectHookDxe`: EC `0x04 = 0x06` (**135 W**) | **`ProjectHookFix`** (`0x08` [180 W] for 180 W brick; `0x0A` [230 W, BIOS 1.04 default] for 230 W brick) | **✅ Live-tested (Working)** |
| **ANV16-42 (`KH62H`)** | AMD (Phoenix-Hawk Zen4, up to 95 W GPU) / Compal | `KH62H.bin` (`V1.11`, `V1.15`) | `EC[0x04]=0x06`, EC ROM `0x8682` `>135 W` tags `0xFF`, EC resets BQ24780S `0x3F` to `0x0CC0` (~127 W DC @ `5 mΩ`) every ~4–5 s | **`SmbusIinFix`** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked; do NOT use `ProjectHookFix`) | **✅ Live-tested at `180W` (`0x1200`)** *(only model live-tested at `180W` — `0.00 W` drain; also verified at `160W`)* |
| **ANV16-61 (`KH62H`)** | AMD (Phoenix-Hawk Zen4, 85–95 W GPU) / Compal | `KH62H.bin` (`V1.11`, `V1.15`, byte-identical to `ANV16-42`) | Same `EC[0x04]=0x06` + `0x8682` `0xFF` lock + periodic `0x0CC0` reset as `ANV16-42` `KH62H` | **`SmbusIinFix`** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked; do NOT use `ProjectHookFix`) | ⏳ Not live-tested yet *(byte-identical `KH62H` to `ANV16-42`; **not live-tested at `180W`**)* |
| **ANV16-42 / ANV16-61 (`KH62K`)** | AMD (Strix-Krackan Zen5, 85–95 W GPU) / Compal | `KH62K.bin` (`V1.15`, identical across 42/61) | Same `0x04 = 0x06` + `0x8682` / `82 3f 00 05` / `SMPR` architecture as `KH62H` | **`SmbusIinFix`** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked) | ⏳ Not live-tested yet *(Statically compatible with `SmbusIinFix`; **not live-tested at `180W`**)* |
| **ANV17-41 / ANV17-61** (`KH62H` V1.15) | AMD (Phoenix-Hawk Zen4, 85–95 W GPU) / Compal | `KH62H.bin` (`V1.15`, byte-identical to `ANV16-42` / `ANV16-61`) | `ProjectHookDxe` `EC[0x04]=0x06` (**135 W**); EC ROM `0x8682` `>135 W` tags `0xFF`; EC resets BQ24780S `0x3F` to `0x0CC0` every ~4–5 s | **`SmbusIinFix`** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked) | ⏳ Not live-tested yet *(byte-identical `KH62H` to `ANV16-42`; **not live-tested at `180W`**)* |
| **ANV17-41 / ANV17-61** (`KH62K` V1.15) | AMD (Strix-Krackan Zen5, 85–95 W GPU) / Compal | `KH62K.bin` (`V1.15`, byte-identical to `ANV16-42` / `ANV16-61`) | Same `0x04 = 0x06` + `0x8682` / `82 3f 00 05` / `SMPR` architecture as `KH62H` | **`SmbusIinFix`** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked) | ⏳ Not live-tested yet *(Statically compatible with `SmbusIinFix`; **not live-tested at `180W`**)* |
| **ANV15-41** | AMD (Rembrandt Zen3+, 65–75 W GPU) / Quanta | `ZYT.fd` (`V1.52 $ZYT1`, EC `ZYT $1.11`) | `A01ODMDxe` + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (**`0x07` [180 W] ONLY**; `0x08` blocked w/o `-Force`) | **✅ Live-tested (RWEverything + PawnIO, Working)** |
| **ANV15-42** | AMD (Phoenix Zen4, 75 W GPU) / Quanta | `ZYTA.fd` (`V1.26 $ZYTA`, EC `ZYTA $1.07`) | `A01ODMDxe` + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (**`0x07` [180 W] ONLY**; `0x08` blocked w/o `-Force`) | ⏳ Not live-tested yet *(Statically compatible — expected to work)* |
| **ANV15-A31** | AMD (Rembrandt Zen3+, 65–75 W GPU) / Quanta | `ZKB.fd` (`V1.05 $ZKB`, EC `ZKB $1.05`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (**`0x07` [180 W] ONLY**; `0x08` blocked w/o `-Force`) | ⏳ Not live-tested yet *(Statically compatible — expected to work)* |
| **ANV16S-41** | AMD (Zen5 / Zen4, **Slim**, 85 W GPU) / Quanta | `ZPQf.fd`, `ZPQ2f.fd` (`V1.14`, EC `ZPM $1.08`, twin) | EC boots `0x08`, but `A01ODMDxe` overwrites `ACTP` (`0x056D`) to `0x02` (**135 W**) at boot; no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (**`0x07` [180 W] recommended**; `0x08` blocked w/o `-Force` on slim chassis; never write `0x06`) | ⏳ Not live-tested yet *(Deep-audited & statically confirmed for `ACTPFix`)* |
| **ANV16S-61** | AMD (Zen5 / Zen4, **Slim**, 85 W GPU) / Quanta | `ZPQf.fd`, `ZPQ2f.fd` (`V1.14`, twin) | EC boots `0x08`, but `A01ODMDxe` overwrites `ACTP` (`0x056D`) to `0x02` (**135 W**) at boot; no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (**`0x07` [180 W] recommended**; `0x08` blocked w/o `-Force` on slim chassis; never write `0x06`) | ⏳ Not live-tested yet *(Deep-audited & statically confirmed for `ACTPFix`)* |
| **ANV16-A31** | AMD (Zen5 / Zen4, 85 W GPU) / Quanta (`ITE51300`) | `ZKPf.fd`, `ZKP2f.fd` (`V1.05`) | `A01ODMDxe`: **`ACTP = 0x07` (180 W)** | **Not needed** *(Factory 180 W — no 135 W lock)* | ℹ️ Factory 180 W |
| **ANV15-51** | Intel (ADL / RPL-P, 75 W GPU) / Quanta | `ZYPf.fd`, `ZYQf.fd` (`V1.53`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (**`0x07` [180 W] ONLY**; `0x08` blocked w/o `-Force`) | **✅ Live-tested (Working)** |
| **ANV15-52** | Intel (ADL / RPL-P, 65–75 W GPU) / Quanta | `ZYPf.fd`, `ZYQf.fd` (`V1.53`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (**`0x07` [180 W] ONLY**; `0x08` blocked w/o `-Force`) | **✅ Live-tested (Working)** |
| **ANV16-72** | Intel (Core H, 75–85 W GPU) / Quanta | `ZPI_V1_50.fd` (`V1.50 $ZPI`, EC `ZPIA$1.03`) | `A01ODMDxe` + EC boot `ACTP` (`0x056D`) = `0x02` (**135 W**); no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (`0x07` [180 W] default; `0x08` [230 W] optional w/ 230 W+ brick; never write `0x06`) | **✅ Live-tested (Working)** *(0x6D: 0x02 → 0x07; SMPR polling not needed)* |
| **ANV16-71** | Intel (Raptor Lake-HX, 85 W GPU) / Compal | `abobios.bin` (`V1.11 $KH62T`, `COMPAL_JH63T`) | No DXE lock; EC+`0x082db` `>135 W` Charger `IIN_HOST` tags `0xFF` (`0x3F=0x0CC0` @ `5 mΩ`, periodic EC reset); `EC[0xEC17]=135 W` & `EC[0xF668/69]` hardcoded `53/45` | **`SmbusIinFix` (Expected)** (`150W`–`170W` w/ 180 W brick; **`180W` max w/ 230 W brick**; >180 W blocked) | ⏳ Not live-tested yet *(Statically matches `SmbusIinFix` `SMPR`; **not live-tested at `180W`**)* |
| **ANV17-I31** (`ITE51300-SB-V.002`, new) | Intel (Insyde UEFI, 75–95 W GPU) / Quanta (`ITE51300-SB`) | `ME_BIOS.bin` (`d5bd54357b8f`, Insyde; EC `ITE51300-SB-V.00220251025`) | **No DXE `ACTP=0x02` write / no `A01ODMDxeDriver` / no charger `SMPR` lock**; EC version block structurally identical to `ANV16-A31` `ZKPf`/`ZKP2f`; ACPI `0x62/0x66` | **`ACTPFix`** (run `-ReadOnly` first; **`0x07` [180 W]**; `0x08` blocked w/o `-Force`) | ⏳ Not live-tested yet *(static analysis only)* |
| **ANV16S-71** | Intel (Core H, **Slim 20 mm**, 85 W GPU) / Compal | `abobios.bin` (`V1.06 $KH63U`, `BALTIKA_L151`) | No DXE lock; EC+`0x086c0` `>135 W` Charger `IIN_HOST` tags `0xFF` (`0x3F=0x0CC0` @ `5 mΩ`, periodic EC reset ~5.4–7.9 s) | **`SmbusIinFix`** (`150W`–`160W` recommended; **`170W` max w/o `-Force`** on slim chassis; >180 W blocked) | **✅ Hardware & SMBus bridge verified** *(TI `0x0040/0x0038` + `5 mΩ` confirmed up to `160W`/`170W`; **not live-tested at `180W`**)* |

---

## 4. Windows Installation & Management (PowerShell + PawnIO)

> [!NOTE]
> **Prerequisites & Built-In Protections:**
> 1. Open **PowerShell as Administrator** for install/control commands below.
> 2. Install the official signed **PawnIO** driver from [https://pawnio.eu](https://pawnio.eu) before running any fix.
> 3. **Automatic Laptop Variant & Per-Model Wattage Protection:** All three packages automatically detect your Acer Nitro variant (`ANVxx-xx`) via Windows CIM/WMI, display model-specific GPU TGP / adapter / wattage guidance, open an interactive profile selector when invoked without explicit wattage flags, and abort safely if you run the wrong fix or exceed your laptop's safe wattage cap (pass `-Force` only if you are certain).
> 4. **Fork Releases & Read-Only Upstream Check:** Download and install from this fork's [GitHub Releases](https://github.com/T3ll3S-05/acer-nitro-power-limit-unlock/releases) (or a local clone of this repo). The old auto-overwrite updater scripts (`*_updater.ps1`) were removed so upstream releases never overwrite your fork. Run `-Action CheckUpstream` (in `SmbusIinFix`) or `-CheckUpstream` (in `ACTPFix`/`ProjectHookFix`) anytime to check if upstream [`Faxcon/acer-nitro-power-limit-unlock`](https://github.com/Faxcon/acer-nitro-power-limit-unlock/releases) published a newer release.
> 5. **Portable Testing vs. Permanent Installation:** Each fix below includes a **Test Without Installing** section before installing the Scheduled Task.

---

### 4.1. ProjectHookFix (`ProjectHookFix/`)

Targets Compal `ANV16-41` with the `ProjectHookDxe` lock (`EC RAM 0x04 <- 0x08` [180 W] or `0x0A` [230 W]).

- **Verified Working (Live-Tested):** `ANV16-41` (AMD, GPU TGP up to 85 W, stock 135 W brick)
- **Recommended Wattages:** `0x08` (**180 W**, default — safe for 180 W & 230 W bricks) or `0x0A` (**230 W**, original BIOS 1.04 factory code — requires a 230 W brick)
- **Not Supported (Use `SmbusIinFix` Instead):** `ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`, `ANV16S-71`, `ANV16-71` *(automatically blocked by the built-in variant safety check)*

#### Test Without Installing (Portable / No Scheduled Task)
```powershell
cd "<REPO_PATH>\ProjectHookFix"

# Optional: Read-only check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\projecthookfix_pawnio.ps1 -ReadOnly

# Run once without installing (default 0x08 = 180W, or pass -TargetValue 0x0A for 230W with a 230W brick)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\projecthookfix_pawnio.ps1 -DelaySeconds 0
```
*(To revert back to stock `0x06` / 135 W at any time, simply **restart Windows**.)*

#### Install (Interactive Selector or Explicit Target)
```powershell
cd "<REPO_PATH>\ProjectHookFix"

# Interactive model-aware selector (lets you choose 0x08 [180W] or 0x0A [230W])
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_projecthookfix_task.ps1

# Or non-interactive with explicit target:
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_projecthookfix_task.ps1 -TargetValue 0x08
```

#### Verify, Check Upstream & Manage
```powershell
# Trigger task & verify log
Start-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
Get-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" | Get-ScheduledTaskInfo
Get-Content "$env:ProgramData\projecthookfix\projecthookfix.log" -Tail 20

# Read-only check for newer upstream releases (never overwrites fork)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\projecthookfix_pawnio.ps1" -CheckUpstream

# Disable / Enable main scheduled task
Disable-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
Enable-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
```

#### Uninstall (Remove Tasks & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\install_projecthookfix_task.ps1" -Uninstall
```

---

### 4.2. ACTPFix (`ACTPFix/`)

Targets Quanta EC models with the `ACTP` lock (`EC RAM 0x6D <- 0x07` [180 W], or `0x08` [230 W] on eligible models).

- **Verified Working (Live-Tested):** `ANV15-41` (AMD), `ANV15-51` (Intel), `ANV15-52` (Intel), `ANV16-72` (Intel)
- **Expected to Work (Statically Confirmed):** `ANV15-42` (AMD), `ANV15-A31` (AMD), `ANV16S-41` (AMD), `ANV16S-61` (AMD), `ANV17-I31` (Intel — run `-ReadOnly` first)
- **Model-Aware Wattage Caps:** Compact `ANV15-*` (65–75 W GPU), slim `ANV16S-41`/`ANV16S-61` (85 W GPU), and live-untested `ANV17-I31` are capped at **`0x07` (180 W)** unless `-Force` is passed. `0x08` (230 W) is allowed without `-Force` only on **`ANV16-72`** (requires a 230 W+ brick). `0x06` (100 W) and unknown codes are automatically blocked.

#### Test Without Installing (Portable / No Scheduled Task)
```powershell
cd "<REPO_PATH>\ACTPFix"

# Optional: Read-only diagnostic check (recommended first on ANV17-I31)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1 -ReadOnly

# Run once with default 180W profile (0x6D <- 0x07) without installing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1

# (Optional) Test 230W profile (0x6D <- 0x08) on ANV16-72 with a 230W+ charger
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1 -TargetValue 0x08
```
*(To revert back to stock `0x02` / 135 W at any time, simply **restart Windows**.)*

#### Install (Interactive Selector or Explicit Target)
```powershell
cd "<REPO_PATH>\ACTPFix"

# Interactive model-aware selector
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_actpfix_task.ps1

# Or non-interactive with explicit target:
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_actpfix_task.ps1 -TargetValue 0x07
```

#### Verify, Check Upstream & Manage
```powershell
# Trigger task & verify log
Start-ScheduledTask -TaskName "ACTPFix (PawnIO)"
Get-ScheduledTask -TaskName "ACTPFix (PawnIO)" | Get-ScheduledTaskInfo
Get-Content "$env:ProgramData\actpfix\actpfix.log" -Tail 20

# Read-only check for newer upstream releases (never overwrites fork)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\actpfix_pawnio.ps1" -CheckUpstream

# Disable / Enable main scheduled task
Disable-ScheduledTask -TaskName "ACTPFix (PawnIO)"
Enable-ScheduledTask -TaskName "ACTPFix (PawnIO)"
```

#### Uninstall (Remove Tasks & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\install_actpfix_task.ps1" -Uninstall
```

---

### 4.3. SmbusIinFix (`SmbusIinFix/`)

Targets Compal models with the EC Flash ROM `0xFF` Charger `IIN_HOST` lock (`ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`, and Intel Compal `ANV16S-71` / `ANV16-71`) by keeping `EC[0x04]` at stock `0x06` and raising TI `BQ24780S` `IIN_HOST` (`0x3F`) via EC SMBus `SMPR`.

- **Verified Hardware (Live-Tested):** `ANV16-42` (`KH62H` — **only model live-tested at `180W` / `0x1200`**, `0.00 W` battery drain; also verified at `160W`), `ANV16S-71` (`$KH63U` — hardware/SMBus bridge verified up to `160W`/`170W`, **not** live-tested at `180W`)
- **Expected to Work (Statically Matched):** `ANV16-42` (`KH62K`), `ANV16-61` (`KH62H` / `KH62K`), `ANV17-41` (`KH62H` / `KH62K`), `ANV17-61` (`KH62H` / `KH62K`), `ANV16-71` (`KH62T`)
- **Power Profiles (`5 mΩ` shunt, DC @ 19.5 V — hard cap `180W`, >180 W / 230 W strictly blocked):**
  - `150W` (`0x0F00` / `7680 mA` / ~150 W DC) — conservative, lowest VRM & adapter heat (min **180 W** brick)
  - `160W` (`0x1000` / `8192 mA` / ~160 W DC) — balanced default (min **180 W** brick)
  - `170W` (`0x1100` / `8704 mA` / ~170 W DC) — max safe for **180 W** bricks (~10 W OCP headroom) & recommended cap for slim **`ANV16S-71`**
  - `180W` (`0x1200` / `9216 mA` / ~179.7 W DC) — zero-drain ceiling for heavy loads (**requires a 230 W barrel adapter**; requires `-Force` on slim `ANV16S-71`)

#### Inspect Model Recommendation & Test Without Installing
```powershell
cd "<REPO_PATH>\SmbusIinFix"

# 1. View detected model specs, applicable fix, and safe wattage profiles (read-only, no admin required)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Recommend

# 2. Live real-time power monitor: APU/CPU W, NVIDIA dGPU W, Battery Drain/Charge W, Est. Total DC W (no admin, 0 EC traffic)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Power

# 3. Read-only variant & hardware diagnostic check (Admin)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Diagnostic

# 4. Run default 160W AlwaysOn Dual-Pace loop directly without installing (press Ctrl+C to stop)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_daemon.ps1
```
*(Press **Ctrl + C** in the loop window to stop testing; the EC automatically restores the stock 135 W `0x0CC0` limit within one EC cycle, ~4–8 seconds.)*

#### Install (1-Click Menu, Interactive Selector, or Explicit Profile)
*(For a guided menu without typing commands, double-click **`SmbusIinFix\SmbusIinFix_Menu.cmd`**.)*
```powershell
cd "<REPO_PATH>\SmbusIinFix"

# Interactive selector (detects your model, displays safe recommendations & warnings, lets you choose 150W-180W)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Install

# Or non-interactive with an explicit profile (e.g. 160W, 170W, or 180W with a 230W brick):
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Install -Profile 180W
```

#### Verify, Switch Profile, Check Upstream & Manage (`%ProgramData%\SmbusIinFix`)
```powershell
# Check status, active profile, model guidance, and live hardware telemetry (instant, no network hang)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Status
Get-Content "$env:ProgramData\SmbusIinFix\smbus_iin_daemon.log" -Tail 20

# Switch power profile dynamically (interactive selector if -Profile omitted; hot-reloads within ~2 seconds)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 180W
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 170W
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 160W
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 150W

# Live real-time total power monitor (works without Admin; aliases: -Action Watts / -Action Monitor)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Power

# Persistent cumulative stats since daemon start / apply (no Admin; aliases: -Action Log / -Action History)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Stats
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Stats -Tail 20
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action ResetStats

# Switch engine mode dynamically: AlwaysOn (default, Dual-Pace 150ms/500ms + Thermal Guard) or Smart (0 EC idle)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetMode -Mode AlwaysOn
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetMode -Mode Smart
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetMode -Mode Smart -CooldownSec 5

# Export a sanitized diagnostic report for troubleshooting / GitHub Issues (no Admin required)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action ExportReport

# Read-only check for newer upstream releases (never overwrites your fork)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action CheckUpstream

# Stop / Start / Clean Restart loop or Disable / Re-enable auto-start task
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Start
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Restart
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action DisableAutoStart
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action EnableAutoStart
```

#### Uninstall (Remove Tasks & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Uninstall
```

---

## 5. Important Warnings & Disclaimer

> [!WARNING]
> Please read all safety requirements and liability terms carefully before using these scripts or modifying EC power limit registers.

1. **Disclaimer of Liability:**  
   All firmware analyses, documentation, and scripts in this repository are provided strictly for educational and research purposes **"AS IS"**, without warranty of any kind. Modifying Embedded Controller (EC) power-limit parameters bypasses manufacturer-configured limits and may subject internal hardware components to higher electrical and thermal loads. The authors and contributors assume **no responsibility or liability** for any hardware damage, VRM/charger failure, system instability, data loss, or warranty voidance resulting from the use of this information or software. You proceed entirely at your own risk.
2. **Minimum 180 W Power Adapter Required:**  
   Once the 135 W firmware limit is lifted, the laptop will draw well above 135 W under combined CPU and GPU loads. You **must use at least a 180 W power adapter** (or a compatible, genuine/certified 230 W+ adapter). Operating with the stock 135 W (or lower) adapter after unlocking the limit may cause adapter overheating, over-current/over-temperature protection shutdowns (OCP/OTP), or continued battery drain.
3. **Do Not Put the System Under Heavy Load While Charging the Battery:**  
   Running games, rendering tasks, or stress tests while the battery is actively charging forces the power adapter and motherboard input/charging circuitry to supply full system load **and** battery charging current simultaneously, resulting in abnormally high total input power draw and excessive heat. **Wait until the battery has finished charging (or reached full charge) before placing the system under heavy load.**
4. **Monitor Temperatures and Use Active Cooling:**  
   Higher sustained power budgets increase thermal output across the CPU, GPU, motherboard VRMs, and power brick. Regularly monitor your system temperatures (using tools such as HWiNFO) and, whenever possible, **use a cooling pad** (or elevate the rear of the laptop) to ensure adequate bottom intake airflow.

---

## 6. Credits & Upstream Attribution

- **Original Upstream Project (`v0.3.0`):** Created by **[Faxcon](https://github.com/Faxcon/acer-nitro-power-limit-unlock)** — firmware reverse-engineering of Acer Nitro Compal/Quanta UEFI DXE & EC power limits, device/BIOS compatibility matrix, and the original `v0.3.0` `ProjectHookFix`, `ACTPFix`, and `SmbusIinFix` foundation.
- **Signed Kernel Driver:** **[PawnIO](https://pawnio.eu)** and **`LpcACPIEC.bin`** by **[namazso](https://github.com/namazso/PawnIO.Modules)**.
- **Hardened Fork (`v0.4.6-fork`):** Maintained at [`T3ll3S-05/acer-nitro-power-limit-unlock`](https://github.com/T3ll3S-05/acer-nitro-power-limit-unlock).

---

## 7. License

> **Note on Licensing:** Under the GNU Affero General Public License v3.0 (AGPL-3.0), all derivative works, redistributions, and network/hosted deployments must preserve copyright and attribution notices and be released under the same license.

```text
Acer Nitro Power Limit Unlock Guide & Scripts
Copyright (C) 2026 Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public License
along with this program.  If not, see <https://www.gnu.org/licenses/>.
```
