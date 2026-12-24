# Acer Nitro V15 / V16 / V16S / V17 — All AMD & Intel Variants (A31, S41/S61/S71, I31) — BIOS & EC Power Limit Unlock Guide

[![Version](https://img.shields.io/github/v/release/Faxcon/acer-nitro-power-limit-unlock?style=flat-square)](https://github.com/Faxcon/acer-nitro-power-limit-unlock/releases)
![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11-0078D6?style=flat-square)
[![GitHub stars](https://img.shields.io/github/stars/Faxcon/acer-nitro-power-limit-unlock?style=flat-square)](https://github.com/Faxcon/acer-nitro-power-limit-unlock/stargazers)
[![Downloads](https://img.shields.io/github/downloads/Faxcon/acer-nitro-power-limit-unlock/total?style=flat-square)](https://github.com/Faxcon/acer-nitro-power-limit-unlock/releases)
[![License](https://img.shields.io/badge/license-AGPL--3.0-green?style=flat-square)](#7-license)
[![Buy Me a Coffee](https://img.shields.io/badge/Donate-Buy%20Me%20a%20Coffee%20%E2%98%95-FFDD00?style=flat-square&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/faxcon94)

> [!NOTE]
> **Local Changes on Top of Upstream `v0.3.0` (`SmbusIinFix` — Added `180W` Profile):**
> Only [`SmbusIinFix/smbus_iin_ctl.ps1`](SmbusIinFix/smbus_iin_ctl.ps1) and [`SmbusIinFix/smbus_iin_daemon.ps1`](SmbusIinFix/smbus_iin_daemon.ps1) were modified (`ProjectHookFix`, `ACTPFix`, and all updater scripts remain untouched):
> - **New `180W` profile (`0x1200`):** Added `"180W"` alongside `160W` (`0x1000`, default) and `170W` (`0x1100`, fallback) in `smbus_iin_ctl.ps1` (`ValidateSet` + `$ProfileMap`), targeting `IIN_HOST` (`0x3F`) = **`0x1200`** (`4608 × 2 = 9216 mA` effective @ `5 mΩ` shunt, **`~179.7 W` / `~180 W DC @ 19.5 V`**).
> - **Updated safe target ceiling:** Raised `$MaxSafeTarget` from `0x1100` to **`0x1200`** in `smbus_iin_daemon.ps1` so `0x1200` is accepted cleanly on config load, hot-reload, and downgrade transitions, while `$MaxStockRead = 0x1200` (inclusive) continues to reject reads `> 0x1200` as out-of-range/glitch reads.
> - **All `v0.3.0` safety features preserved:** `SmbusIinEcBridgeV3` atomic burst writes/pair reads, mandatory `0x3F` readback verification, 5× retry logic, 150 ms default polling, CIM/WMI variant verification, and legacy `v0.2.0` (`"180W"` + `0x1100` → `"170W"`) migration.
> - **Usage & adapter note:** Use a **230 W barrel adapter** for the `180W` profile (`~179.7 W DC` leaves minimal OCP margin on a 180 W brick). Install directly from this local folder (`.\SmbusIinFix\smbus_iin_ctl.ps1 -Action Install -Profile 180W`) or switch with `-Action SetProfile -Profile 180W` — avoid the upstream GitHub Release one-liner or `-Action Update`, which would overwrite these local changes with upstream `v0.3.0`.

A comprehensive technical guide covering the root causes of the **~135 W input power limit** and **Hybrid Power battery drain** observed across Acer Nitro V15, V16, V16S, and V17 laptops, along with safe runtime unlock solutions, a full BIOS/model compatibility matrix, and setup instructions.

> [!IMPORTANT]
> The tools in this repository **do not modify or flash your BIOS**. They adjust Embedded Controller (EC) or Charger IC power-limit registers at runtime over standard ACPI EC I/O ports (`0x62` / `0x66`) using the official signed **PawnIO** driver (`LpcACPIEC.bin`) on Windows—keeping Windows **Core Isolation (Memory Integrity) ON** *(Linux support is planned for the future)*. Every script verifies your **laptop model variant (CIM/WMI)** and hardware register state before writing, Scheduled Tasks re-apply or maintain the configuration automatically at boot, logon, and wake from Sleep/Hibernate, and **user-approved GitHub Release update notifications** (Windows Toast with one-click update + CLI) keep installations current while preserving your settings.

---

## Table of Contents

1. [What Problem Are We Solving? (Input Power Limit, Hybrid Power & Battery Drain)](#1-what-problem-are-we-solving-input-power-limit-hybrid-power--battery-drain)
2. [Technical Root Causes & How the Solutions Work](#2-technical-root-causes--how-the-solutions-work)
3. [Device & BIOS Variant Compatibility Matrix](#3-device--bios-variant-compatibility-matrix)
4. [Windows Installation & Management (PowerShell + PawnIO)](#4-windows-installation--management-powershell--pawnio)
5. [Important Warnings & Disclaimer](#5-important-warnings--disclaimer)
6. [☕ Donate](#donate)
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
  `ACTPFix/actpfix_pawnio.ps1` verifies the laptop variant, then uses a zero-allocation, `ThreadPriority.Highest` C# helper (`PawnEcFast2`) with **ACPI Burst Mode (`0x82`/`0x83`)** to avoid Windows `acpi.sys` SCI interrupt race timeouts (`OBF` timeout):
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
    - **`0x1000`** (`4096 × 2 = 8192 mA`, **~160 W DC @ 19.5 V** — **`160W` default profile**)
    - **`0x1100`** (`4352 × 2 = 8704 mA`, **~170 W DC @ 19.5 V** — **`170W` optional profile**, leaving ~10 W / ~0.5 A OCP headroom on standard 180 W bricks)
    - **`0x1200`** (`4608 × 2 = 9216 mA`, **~180 W DC @ 19.5 V** — **`180W` optional profile**, for **230 W** barrel adapters)
  - **Contention-Resilient Watchdog Loop (`v0.3.0`):** Because the EC charger loop resets `0x3F` back to `0x0CC0` periodically (~4–5 s on `KH62H`, ~5.4–7.9 s on Intel `$KH63U`), **`SmbusIinFix`** leaves `EC[0x04]` at stock `0x06` and runs a `SYSTEM` daemon (`SmbusIinFix/smbus_iin_daemon.ps1`) with variant verification, fail-safe hardware ID checks, atomic ACPI Burst SMBus mailbox access (`SmbusIinEcBridgeV3`), mandatory write readback verification, and SMBus glitch filtering:
    - **Active (Barrel AC `EC[0x04] == 0x06`):** Polls every **`150 ms`** (releasing `Global\Access_EC` between ticks so HWiNFO64 and NitroSense run smoothly).
    - **Standby (Battery / USB-C PD):** Switches to **`1500 ms` OS-only check** (`GetSystemPowerStatus`) with **zero SMBus traffic**, and automatically resumes when barrel AC is reconnected or after Sleep/Hibernation/Modern Standby resume.
  - **Hardware Coverage:** Live testing on `ANV16-42` (`KH62H`) and `ANV16S-71` (`$KH63U`) confirmed TI `BQ24780S` (`0x0040`/`0x0038`) + `5 mΩ` shunt scaling and successful `IIN_HOST` enforcement. All four AMD packages (`ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`) contain byte-identical **`KH62H.bin`** (Phoenix/Hawk) and **`KH62K.bin`** (Strix/Krackan) images, and Intel Compal **`ANV16S-71`** (`EC+0x086c0`) and **`ANV16-71`** (`EC+0x082db`) share the same `>135 W` `0xFF` lock + `SMPR` mailbox architecture.

### 2.4. Exceptions & Special Cases
- **`ANV16-A31` (`ZKPf` / `ZKP2f`):** Uses `ITE51300` EC and `A01ODMDxeDriver` already writes **`ACTP = 0x07` (`180 W`)** out of the box—no 135 W lock exists.
- **`ANV17-I31` (Intel / Insyde / Quanta `ITE51300-SB`, `ITE51300-SB-V.00220251025`, new variant):** `ME_BIOS.bin` (`d5bd54357b8f`); Quanta `ITE51300` EC family (version block at `0x147760` structurally identical to `ANV16-A31` `ZKPf`/`ZKP2f`, closest profile factory 180 W `ACTP=7`; **not** `ITE EC-V14.0`); ACPI `EC0` = `PNP0C09`, ports `0x62/0x66`. **No `A01ODMDxeDriver`, no `ACTP`, no `FE70856D` / `0xFE70856D` `0x02` write, no `SMPR` charger lock** in the decompressed DXE volume; `MSR_PL1 (0x610)` only read via `rdmsr`, no `wrmsr`; flash package ships **no EC binary**. **Solution:** Quanta ACTP `0x6D` method (`0x6D <- 0x07` / `0x08`)—run `actpfix_pawnio.ps1 -ReadOnly` first (`EC[0x6D] = 0x07` → no ACTP limit; `0x02` → ACTP method; read timeout → abort); **not live-tested yet**.
- **`ANV16S-71` (`BALTIKA_L151`, V1.06 `$KH63U`):** Intel Compal platform with `>135 W` `0xFF` Charger `IIN_HOST` lock (`EC+0x086c0`), `5 mΩ` shunt (`0x0CC0` stock), and periodic EC resets (~5.4–7.9 s). Live testing confirmed `0x0040`/`0x0038` TI `BQ24780S` and `SmbusIinFix` v0.3.0 (`SmbusIinEcBridgeV3` + 150 ms polling + write readback verification) specifically addresses `$KH63U` SMBus bus contention.
- **`ANV16-71` (`COMPAL_JH63T`, V1.11 `$KH62T`):** Intel Compal platform with the same `>135 W` `0xFF` Charger `IIN_HOST` lock (`EC+0x082db`, `0x0CC0` @ `5 mΩ`, periodic EC resets) as `ANV16-42` (`KH62H`). Do **not** raise `EC[0x04]` alone. **`SmbusIinFix`** (`SMPR` `0x3F` polling while keeping `EC[0x04] = 0x06`) is expected to raise Charger `IIN_HOST`.

---

## 3. Device & BIOS Variant Compatibility Matrix

| Model / Variant | Platform & ODM | Analyzed BIOS File / Version | Power Limit Mechanism | Applicable Fix | Live Test Status |
|---|---|---|---|---|---|
| **ANV16-41** | AMD (Phoenix Zen4) / Compal | `anv16-41_1.05_bios.bin` (`V1.05 $JH6FH`) | `ProjectHookDxe`: EC `0x04 = 0x06` (**135 W**) | **`ProjectHookFix`** (`0x04 <- 0x0A`) | **✅ Live-tested (Working)** |
| **ANV16-42 / ANV16-61 (`KH62H`)** | AMD (Phoenix-Hawk Zen4) / Compal | `KH62H.bin` (`V1.11`, `V1.15`, identical across 42/61) | `EC[0x04]=0x06`, EC ROM `0x8682` `>135 W` tags `0xFF`, EC resets BQ24780S `0x3F` to `0x0CC0` (~127 W DC @ `5 mΩ`) every ~4–5 s | **`SmbusIinFix`** (`SMPR` `0x3F <- 0x1000/0x1100`, `160W`/`170W`) *(Do NOT use `ProjectHookFix`)* | **✅ Live-verified mechanism** *(Turbo drain stopped on `ANV16-42` `0x06 + 0x1000`)* |
| **ANV16-42 / ANV16-61 (`KH62K`)** | AMD (Strix-Krackan Zen5) / Compal | `KH62K.bin` (`V1.15`, identical across 42/61) | Same `0x04 = 0x06` + `0x8682` / `82 3f 00 05` / `SMPR` architecture as `KH62H` | **`SmbusIinFix`** (`160W` / `170W`) *(Do NOT use `ProjectHookFix`)* | ⏳ Not live-tested yet *(Statically compatible with `SmbusIinFix`)* |
| **ANV17-41 / ANV17-61** (`KH62H` V1.15) | AMD (Phoenix-Hawk Zen4) / Compal | `KH62H.bin` (`V1.15`, byte-identical to `ANV16-42` / `ANV16-61`) | `ProjectHookDxe` `EC[0x04]=0x06` (**135 W**); EC ROM `0x8682` `>135 W` tags `0xFF`; EC resets BQ24780S `0x3F` to `0x0CC0` every ~4–5 s | **`SmbusIinFix`** (`160W` / `170W`, keep `EC[0x04]=0x06`) *(Do NOT use `ProjectHookFix` alone)* | ⏳ Not live-tested yet *(statically byte-identical to `ANV16-42` `KH62H`)* |
| **ANV17-41 / ANV17-61** (`KH62K` V1.15) | AMD (Strix-Krackan Zen5) / Compal | `KH62K.bin` (`V1.15`, byte-identical to `ANV16-42` / `ANV16-61`) | Same `EC[0x04]=0x06` + `0x8682` / `82 3f 00 05` / `SMPR` architecture as `KH62H` | **`SmbusIinFix`** (`160W` / `170W`, keep `EC[0x04]=0x06`) *(Do NOT use `ProjectHookFix` alone)* | ⏳ Not live-tested yet *(statically compatible with `SmbusIinFix`)* |
| **ANV15-41** | AMD (Rembrandt Zen3+) / Quanta | `ZYT.fd` (`V1.52 $ZYT1`, EC `ZYT $1.11`) | `A01ODMDxe` + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (`0x6D <- 0x07`) | **✅ Live-tested (RWEverything + PawnIO, Working)** |
| **ANV15-42** | AMD (Phoenix Zen4) / Quanta | `ZYTA.fd` (`V1.26 $ZYTA`, EC `ZYTA $1.07`) | `A01ODMDxe` + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (`0x6D <- 0x07`) | ⏳ Not live-tested yet *(Statically compatible — expected to work)* |
| **ANV15-A31** | AMD (Rembrandt Zen3+) / Quanta | `ZKB.fd` (`V1.05 $ZKB`, EC `ZKB $1.05`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (`0x6D <- 0x07`) | ⏳ Not live-tested yet *(Statically compatible — expected to work)* |
| **ANV16S-41** | AMD (Zen5 / Zen4 R5 240) / Quanta | `ZPQf.fd`, `ZPQ2f.fd` (`V1.14`, EC `ZPM $1.08`, twin) | EC boots `0x08`, but `A01ODMDxe` overwrites `ACTP` (`0x056D`) to `0x02` (**135 W**) at boot; no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (`0x6D <- 0x07` or `-TargetValue 0x08`) *(never write `0x06`)* | ⏳ Not live-tested yet *(Deep-audited & statically confirmed for `ACTPFix`)* |
| **ANV16S-61** | AMD (Zen5 / Zen4) / Quanta | `ZPQf.fd`, `ZPQ2f.fd` (`V1.14`, twin) | EC boots `0x08`, but `A01ODMDxe` overwrites `ACTP` (`0x056D`) to `0x02` (**135 W**) at boot; no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (`0x6D <- 0x07` or `-TargetValue 0x08`) *(never write `0x06`)* | ⏳ Not live-tested yet *(Deep-audited & statically confirmed for `ACTPFix`)* |
| **ANV16-A31** | AMD (Zen5 / Zen4) / Quanta (`ITE51300`) | `ZKPf.fd`, `ZKP2f.fd` (`V1.05`) | `A01ODMDxe`: **`ACTP = 0x07` (180 W)** | **Not needed** *(No 135 W lock)* | ℹ️ Factory 180 W |
| **ANV15-51** | Intel (ADL / RPL-P) / Quanta | `ZYPf.fd`, `ZYQf.fd` (`V1.53`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (`0x6D <- 0x07`) | **✅ Live-tested (Working)** |
| **ANV15-52** | Intel (ADL / RPL-P) / Quanta | `ZYPf.fd`, `ZYQf.fd` (`V1.53`) | `A01ODMDxe` + SMM + EC `0x056D = 0x02` (**135 W**) | **`ACTPFix`** (`0x6D <- 0x07`) | **✅ Live-tested (Working)** |
| **ANV16-72** | Intel (ADL / RPL-P) / Quanta | `ZPI_V1_50.fd` (`V1.50 $ZPI`, EC `ZPIA$1.03`) | `A01ODMDxe` + EC boot `ACTP` (`0x056D`) = `0x02` (**135 W**); no periodic reset; Charger `IIN_HOST` `0x07`/`0x08` unlocked | **`ACTPFix`** (`0x6D <- 0x07` or `-TargetValue 0x08`) *(never write `0x06`)* | **✅ Live-tested (Working)** *(0x6D: 0x02 → 0x07; SMPR polling not needed)* |
| **ANV16-71** | Intel (ADL-PX / RPL) / Compal | `abobios.bin` (`V1.11 $KH62T`, `COMPAL_JH63T`) | No DXE lock; EC+`0x082db` `>135 W` Charger `IIN_HOST` tags `0xFF` (`0x3F=0x0CC0` @ `5 mΩ`, periodic EC reset); `EC[0xEC17]=135 W` & `EC[0xF668/69]` hardcoded `53/45` | **`SmbusIinFix` (Expected)** *(via `SMPR` `0x3F <- 0x1000/0x1100`, `160W`/`170W`, keeping `EC[0x04]=0x06`; do NOT use `ProjectHookFix` alone)* | ⏳ Not live-tested yet *(Statically matches `SmbusIinFix` `SMPR`)* |
| **ANV17-I31** (`ITE51300-SB-V.002`, new) | Intel (Insyde UEFI) / Quanta (`ITE51300-SB`) | `ME_BIOS.bin` (`d5bd54357b8f`, Insyde; EC `ITE51300-SB-V.00220251025`) | **No DXE `ACTP=0x02` write / no `A01ODMDxeDriver` / no charger `SMPR` lock**; EC version block structurally identical to `ANV16-A31` `ZKPf`/`ZKP2f`; ACPI `0x62/0x66` | **Quanta ACTP `0x6D <- 0x07` / `0x08`** (run `actpfix_pawnio.ps1 -ReadOnly` first) | ⏳ Not live-tested yet *(static analysis only)* |
| **ANV16S-71** | Intel (ADL / RPL-P) / Compal | `abobios.bin` (`V1.06 $KH63U`, `BALTIKA_L151`) | No DXE lock; EC+`0x086c0` `>135 W` Charger `IIN_HOST` tags `0xFF` (`0x3F=0x0CC0` @ `5 mΩ`, periodic EC reset ~5.4–7.9 s) | **`SmbusIinFix`** *(via `SMPR` `0x3F <- 0x1000/0x1100`, `160W`/`170W`, keeping `EC[0x04]=0x06`; do NOT use `ProjectHookFix` alone)* | **✅ Hardware & v0.3.0 SMBus bridge verified** *(TI `0x0040/0x0038` + `5 mΩ` confirmed)* |

---

## 4. Windows Installation & Management (PowerShell + PawnIO)

> [!NOTE]
> **Prerequisites & Built-In Protections:**
> 1. Open **PowerShell as Administrator** for all commands below.
> 2. Install the official signed **PawnIO** driver from [https://pawnio.eu](https://pawnio.eu) before running any fix.
> 3. **Automatic Laptop Variant Check:** All three packages automatically detect your Acer Nitro variant (`ANVxx-xx`) via Windows CIM/WMI and abort safely if you accidentally run the wrong fix for your laptop (pass `-Force` only if you are certain).
> 4. **Latest Release Downloads & User-Approved Updates:** The one-step installers below automatically fetch the **latest official GitHub Release** (never the `main` development branch). Installed packages also include a lightweight daily/logon **Update Notifier** that displays a one-time Windows Toast notification when a new release is published—clicking **Update Now** opens an elevated updater that preserves your settings (`config.json` & `LpcACPIEC.bin`), removes old files cleanly, and installs the new release. You can opt out anytime with `-DisableUpdateCheck`.
> 5. **Portable Testing vs. Permanent Installation:** Each fix below includes a **Test Without Installing** section before **Option A (Recommended — Latest Release One-Step Installer)** or **Option B (Manual / Offline)**.

---

### 4.1. ProjectHookFix (`ProjectHookFix/`)

Targets Compal `ANV16-41` with the `ProjectHookDxe` lock (`EC RAM 0x04 <- 0x0A`).

- **Verified Working (Live-Tested):** `ANV16-41` (AMD)
- **Not Supported (Use `SmbusIinFix` Instead):** `ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`, `ANV16S-71`, `ANV16-71` *(automatically blocked by the built-in variant safety check)*

#### Test Without Installing (Portable / No Scheduled Task)
```powershell
cd "<EXTRACTED_PATH>\ProjectHookFix"

# Optional: Read-only check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\projecthookfix_pawnio.ps1 -ReadOnly

# Run once without installing or creating a Scheduled Task (0s delay)
$env:PROJECTHOOKFIX_DELAY = "0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\projecthookfix_pawnio.ps1
Remove-Item Env:PROJECTHOOKFIX_DELAY -ErrorAction SilentlyContinue
```
*(To revert back to stock `0x06` / 135 W at any time, simply **restart Windows**.)*

#### Install

**Option A — Download Latest GitHub Release & Install in One Step (Recommended):**
```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$rel  = Invoke-RestMethod -Uri "https://api.github.com/repos/Faxcon/acer-nitro-power-limit-unlock/releases/latest" -Headers @{"User-Agent"="AcerNitroUnlock"} -UseBasicParsing
$tag  = $rel.tag_name
$url  = ($rel.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1).browser_download_url
if (-not $url) { $url = "https://github.com/Faxcon/acer-nitro-power-limit-unlock/archive/refs/tags/$tag.zip" }
$zip  = "$env:TEMP\acer-nitro-unlock-$tag.zip"
$dest = "$env:TEMP\acer-nitro-unlock-$tag"
Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
Expand-Archive -Path $zip -DestinationPath $dest -Force
$pkgDir = (Get-ChildItem -Path $dest -Directory -Recurse -Filter "ProjectHookFix" | Select-Object -First 1).FullName
Push-Location $pkgDir
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_projecthookfix_task.ps1
Pop-Location
Remove-Item $zip, $dest -Recurse -Force -ErrorAction SilentlyContinue
```

**Option B — From a Manually Downloaded / Extracted Release Folder:**
```powershell
cd "<EXTRACTED_PATH>\ProjectHookFix"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_projecthookfix_task.ps1
```
*(Optional: add `-DisableUpdateCheck` to skip background Toast update notifications.)*

#### Verify, Update & Manage
```powershell
# Trigger task & verify log
Start-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
Get-ScheduledTask -TaskName "ProjectHookFix (PawnIO)" | Get-ScheduledTaskInfo
Get-Content "$env:ProgramData\projecthookfix\projecthookfix.log" -Tail 20

# Check for updates / Update to latest GitHub Release (preserves config & LpcACPIEC.bin)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\projecthookfix_updater.ps1" -Action CheckUpdate
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\projecthookfix_updater.ps1" -Action Update

# Disable / Enable update notifications
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\projecthookfix_updater.ps1" -Action DisableUpdateCheck
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\projecthookfix_updater.ps1" -Action EnableUpdateCheck

# Disable / Enable main scheduled task
Disable-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
Enable-ScheduledTask -TaskName "ProjectHookFix (PawnIO)"
```

#### Uninstall (Remove Tasks, Update Notifier & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\projecthookfix\install_projecthookfix_task.ps1" -Uninstall
```

---

### 4.2. ACTPFix (`ACTPFix/`)

Targets Quanta EC models with the `ACTP` lock (`EC RAM 0x6D <- 0x07`).

- **Verified Working (Live-Tested):** `ANV15-41` (AMD), `ANV15-51` (Intel), `ANV15-52` (Intel), `ANV16-72` (Intel)
- **Expected to Work (Statically Confirmed):** `ANV15-42` (AMD), `ANV15-A31` (AMD), `ANV16S-41` (AMD), `ANV16S-61` (AMD), `ANV17-I31` (Intel — run `-ReadOnly` first)
*(Safety note: Only use `0x07` [180 W] or `0x08` [230 W]; `0x06` is automatically blocked.)*

#### Test Without Installing (Portable / No Scheduled Task)
```powershell
cd "<EXTRACTED_PATH>\ACTPFix"

# Optional: Read-only diagnostic check (recommended first on ANV17-I31)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1 -ReadOnly

# Run once with default 180W profile (0x6D <- 0x07) without installing
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1

# (Optional) Test 230W profile (0x6D <- 0x08) on supported models with a 230W+ charger
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\actpfix_pawnio.ps1 -TargetValue 0x08
```
*(To revert back to stock `0x02` / 135 W at any time, simply **restart Windows**.)*

#### Install

**Option A — Download Latest GitHub Release & Install in One Step (Recommended):**
```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$rel  = Invoke-RestMethod -Uri "https://api.github.com/repos/Faxcon/acer-nitro-power-limit-unlock/releases/latest" -Headers @{"User-Agent"="AcerNitroUnlock"} -UseBasicParsing
$tag  = $rel.tag_name
$url  = ($rel.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1).browser_download_url
if (-not $url) { $url = "https://github.com/Faxcon/acer-nitro-power-limit-unlock/archive/refs/tags/$tag.zip" }
$zip  = "$env:TEMP\acer-nitro-unlock-$tag.zip"
$dest = "$env:TEMP\acer-nitro-unlock-$tag"
Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
Expand-Archive -Path $zip -DestinationPath $dest -Force
$pkgDir = (Get-ChildItem -Path $dest -Directory -Recurse -Filter "ACTPFix" | Select-Object -First 1).FullName
Push-Location $pkgDir
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_actpfix_task.ps1
Pop-Location
Remove-Item $zip, $dest -Recurse -Force -ErrorAction SilentlyContinue
```

**Option B — From a Manually Downloaded / Extracted Release Folder:**
```powershell
cd "<EXTRACTED_PATH>\ACTPFix"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install_actpfix_task.ps1
```
*(Optional: pass `-TargetValue 0x08` for 230 W on supported models, or `-DisableUpdateCheck` to skip background update notifications.)*

#### Verify, Update & Manage
```powershell
# Trigger task & verify log
Start-ScheduledTask -TaskName "ACTPFix (PawnIO)"
Get-ScheduledTask -TaskName "ACTPFix (PawnIO)" | Get-ScheduledTaskInfo
Get-Content "$env:ProgramData\actpfix\actpfix.log" -Tail 20

# Check for updates / Update to latest GitHub Release (preserves TargetValue, DelaySeconds & LpcACPIEC.bin)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\actpfix_updater.ps1" -Action CheckUpdate
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\actpfix_updater.ps1" -Action Update

# Disable / Enable update notifications
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\actpfix_updater.ps1" -Action DisableUpdateCheck
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\actpfix_updater.ps1" -Action EnableUpdateCheck

# Disable / Enable main scheduled task
Disable-ScheduledTask -TaskName "ACTPFix (PawnIO)"
Enable-ScheduledTask -TaskName "ACTPFix (PawnIO)"
```

#### Uninstall (Remove Tasks, Update Notifier & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\actpfix\install_actpfix_task.ps1" -Uninstall
```

---

### 4.3. SmbusIinFix (`SmbusIinFix/`)

Targets Compal models with the EC Flash ROM `0xFF` Charger `IIN_HOST` lock (`ANV16-42`, `ANV16-61`, `ANV17-41`, `ANV17-61`, and Intel Compal `ANV16S-71` / `ANV16-71`) by keeping `EC[0x04]` at stock `0x06` and raising TI `BQ24780S` `IIN_HOST` (`0x3F`) via EC SMBus `SMPR`.

- **Verified Hardware (Live-Tested):** `ANV16-42` (`KH62H`), `ANV16S-71` (`$KH63U`)
- **Expected to Work (Statically Matched):** `ANV16-42` (`KH62K`), `ANV16-61` (`KH62H` / `KH62K`), `ANV17-41` (`KH62H` / `KH62K`), `ANV17-61` (`KH62H` / `KH62K`), `ANV16-71` (`KH62T`)
- **Power Profiles (`5 mΩ` shunt, DC @ 19.5 V):** `160W` (`0x1000` / `8192 mA` / ~160 W DC, default), `170W` (`0x1100` / `8704 mA` / ~170 W DC, optional — preserves ~10 W OCP headroom on standard 180 W bricks), and `180W` (`0x1200` / `9216 mA` / ~179.7 W DC, optional — **requires a 230 W barrel adapter**). **Requires at least a 180 W Acer barrel charger (230 W for `180W`)**—do not use with the stock 135 W charger.

#### Test Without Installing (Portable / No Scheduled Task)
```powershell
cd "<EXTRACTED_PATH>\SmbusIinFix"

# 1. (Optional) Read-only variant & hardware diagnostic check
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Diagnostic

# 2. Run default 160W loop directly without installing (150 ms poll; press Ctrl+C to stop)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_daemon.ps1
```
*(Optional — test the `170W` / `0x1100` profile without installing:)*
```powershell
'{"Profile":"170W","TargetWord":"0x1100","PollIntervalMs":150,"StandbyIntervalMs":1500}' | Set-Content .\test_170w.json -Encoding ASCII
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_daemon.ps1 -ConfigPath .\test_170w.json
```
*(Press **Ctrl + C** in the loop window to stop testing; the EC automatically restores the stock 135 W `0x0CC0` limit within one EC cycle, ~4–8 seconds.)*

#### Install

**Option A — Download Latest GitHub Release & Install in One Step (Recommended):**
*(Automatically fetches the latest GitHub Release, verifies laptop variant & hardware, copies files to `C:\ProgramData\SmbusIinFix`, registers `SmbusIinFix_Watchdog` + `SmbusIinFix_UpdateCheck`, and starts the `160W` daemon. Add `-Profile 170W` if you want the 170 W profile.)*
```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$rel  = Invoke-RestMethod -Uri "https://api.github.com/repos/Faxcon/acer-nitro-power-limit-unlock/releases/latest" -Headers @{"User-Agent"="AcerNitroUnlock"} -UseBasicParsing
$tag  = $rel.tag_name
$url  = ($rel.assets | Where-Object { $_.name -like "*.zip" } | Select-Object -First 1).browser_download_url
if (-not $url) { $url = "https://github.com/Faxcon/acer-nitro-power-limit-unlock/archive/refs/tags/$tag.zip" }
$zip  = "$env:TEMP\acer-nitro-unlock-$tag.zip"
$dest = "$env:TEMP\acer-nitro-unlock-$tag"
Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
Expand-Archive -Path $zip -DestinationPath $dest -Force
$pkgDir = (Get-ChildItem -Path $dest -Directory -Recurse -Filter "SmbusIinFix" | Select-Object -First 1).FullName
Push-Location $pkgDir
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Install
Pop-Location
Remove-Item $zip, $dest -Recurse -Force -ErrorAction SilentlyContinue
```

**Option B — From This Local Folder (Required for the `180W` Profile):**
```powershell
cd "<EXTRACTED_PATH>\SmbusIinFix"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smbus_iin_ctl.ps1 -Action Install
```
*(Optional: add `-Profile 170W`, `-Profile 180W` [with a 230 W adapter], or `-DisableUpdateCheck`.)*

#### Verify, Update & Manage (`C:\ProgramData\SmbusIinFix`)
```powershell
# Check status, active profile, update availability, and live hardware telemetry
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Status
Get-Content "C:\ProgramData\SmbusIinFix\smbus_iin_daemon.log" -Tail 20

# Switch power profile dynamically (hot-reloads within ~2 seconds)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 180W
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 170W
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action SetProfile -Profile 160W

# Check for updates / Update to latest GitHub Release (preserves config.json & LpcACPIEC.bin)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action CheckUpdate
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Update

# Disable / Enable background Toast update notifications
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action DisableUpdateCheck
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action EnableUpdateCheck

# Stop / Start loop or Disable / Re-enable auto-start task
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Start
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action DisableAutoStart
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action EnableAutoStart
```

#### Uninstall (Remove Tasks, Update Notifier & Installed Folder)
```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\SmbusIinFix\smbus_iin_ctl.ps1" -Action Uninstall
```

> [!TIP]
> If this guide unlocked your power limit and stopped battery drain, consider [buying me a coffee ☕](#donate).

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

## Donate

If you find this project useful, you can support its development by buying me a coffee ☕ via **Buy Me a Coffee** or **cryptocurrency**:

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-faxcon94-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/faxcon94)

<details open>
<summary><b>☕ Show Crypto Wallet Addresses</b></summary>
<br>

| Network | Supported Assets | Deposit Address |
| :--- | :--- | :--- |
| **BNB Smart Chain (`BEP20`)** | `USDT`, `USDC`, `ETH`, `SOL`, `BNB` | `0x0ec7f4908d373c389fa4159276611e9d34b7030f` |
| **Arbitrum One** | `ETH`, `USDC` *(Native)*, `USDT` | `0x0ec7f4908d373c389fa4159276611e9d34b7030f` |
| **Base** | `ETH`, `USDC` *(Native)* | `0x0ec7f4908d373c389fa4159276611e9d34b7030f` |
| **Polygon (`PoS`)** | `USDC` *(Native)*, `USDT` | `0x0ec7f4908d373c389fa4159276611e9d34b7030f` |
| **Ethereum (`ERC20`)** | `ETH`, `USDC`, `USDT` | `0x0ec7f4908d373c389fa4159276611e9d34b7030f` |
| **Solana (`SOL`)** | `SOL` | `FZRXHT9BM8Hn734xBqLQFFpd6uRutQRM8BYVYd9dnxA5` |
| **Tron (`TRC20`)** | `USDT`, `TRX` | `TE1fbXFgZBHFgf3xYSGThU2KpoPCyDjRxM` |

> **Important:** Please send **only** the listed assets over the exact networks specified above (e.g., native USDC rather than bridged USDC.e). Transfers sent via unsupported networks or unlisted contracts cannot be credited.

</details>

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
