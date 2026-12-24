# MTKFly

**FlymeOS reboot guard for Samsung Galaxy A22 5G (SM-A226B, MediaTek MT6833).**

MTKFly is a Windows console tool that finds out why a FlymeOS GSI port reboots or hangs on the splash screen, and applies runtime / on-device fixes to keep it alive: CPU frequency cap, prevention of the usual reboot causes, a patched `services.jar`, a Wi-Fi fix for the dead TEE/GateKeeper, boot-hang recovery and more.

It is a pretty wrapper (`MTKFly.cmd` + `scripts\MTKFly.ps1`) around a self-contained PowerShell engine (`scripts\06-flyme-reboot.ps1`):

- MTKFly logo, coloured menu, live coloured output
- the same log is mirrored **onto the phone screen** (auto-refreshing HTML page + plain text file, BigText notification as a fallback)
- on the PC the last run is saved to `reports\mtkfly-last-run.log`
- no reflashing, no rebuilding, no Java / compilers — just ADB and Windows PowerShell 5.1

> **Important:** this is NOT a recovery / touchscreen / TWRP tool. It works only while the phone is booted into Android with ADB.

---

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Menu](#menu)
- [Command line](#command-line)
- [What "Quick fix" does](#what-quick-fix-does)
- [Patched JARs (not bundled)](#patched-jars-not-bundled)
- [Live log on the phone screen](#live-log-on-the-phone-screen)
- [Files](#files)
- [What gets written to the phone](#what-gets-written-to-the-phone)
- [Undo / Revert](#undo--revert)
- [Troubleshooting](#troubleshooting)
- [Limitations](#limitations)

---

## Requirements

- Windows 10 / 11 with the built-in Windows PowerShell 5.1
- `adb` (Android platform-tools). If `adb.exe` is not found in the Android SDK or `PATH`, the script downloads it on first run to `tools\platform-tools\` (internet needed)
- The phone booted into Android with **USB debugging** enabled, authorised on the PC (USB cable or Wi-Fi ADB)
- **Root** for the deep fixes: the script runs `adb root` itself (the build must allow it — the port used for development is a debuggable build). Root is re-acquired automatically after every reboot.
  Without root the script still does diagnosis, cache trim, MTK logger / RAM Plus keys, start pack, lock-code verdict and logcat watch.

## Quick start

1. Download or clone this repository.
2. Double-click **`MTKFly.cmd`**.
3. Pick **`1`** (Quick fix) — or just press Enter.
4. If the phone asks to authorise USB debugging, confirm the RSA prompt.
5. Watch the log in the console — and on the phone screen.

If the phone is not detected, connect it once by Wi-Fi ADB and pass the address (it is remembered in `.phone-address` for the next runs):

```bat
MTKFly.cmd -Address 192.168.1.50:5555
```

## Menu

| # | Action | What it does |
|---|--------|--------------|
| `1` | Quick fix | Diagnose the last reboot + prevention + all embedded fixes (the normal choice) |
| `2` | Diagnose | Only collect the logs (props, pstore/ramoops, logcat, temps, battery, system/vendor conflict) and name the cause; report goes to `reports\` |
| `3` | Watch | 90 s of live logcat monitoring |
| `4` | Auto | Wait for the phone and re-apply the fixes after **every** reboot (Ctrl+C to stop) |
| `5` | Wi-Fi fix | Only the patched `service-wifi.jar` + its boot autostart |
| `6` | Recover | Pull the phone out of a boot hang (stuck on the FlymeOS splash) |
| `7` | Start pack | Install F-Droid, Fennec F-Droid, Open Camera, Fossify Gallery |
| `8` | Lock code | Honest verdict on why a PIN / pattern cannot be set (it does **not** bypass GateKeeper) |
| `9` | Revert | Undo everything the script changed |
| `0` | Exit | |

## Command line

Everything from the menu is also available as a flag (the menu is skipped when a flag is given):

```bat
MTKFly.cmd -Quick                 :: quick fix without the menu
MTKFly.cmd -Diagnose              :: only diagnose
MTKFly.cmd -Watch                 :: 90 s live logcat
MTKFly.cmd -Auto                  :: permanent ADB mode
MTKFly.cmd -Recover               :: recover from a boot hang
MTKFly.cmd -WifiFix               :: Wi-Fi fix only
MTKFly.cmd -StartPack             :: F-Droid + Fennec + Open Camera + Fossify Gallery
MTKFly.cmd -PinFix                :: lock-code verdict
MTKFly.cmd -Revert                :: undo everything
```

Wrapper-only flags:

| Flag | Effect |
|------|--------|
| `-NoPhoneLog` | do not mirror the log to the phone |
| `-NoPause` | never wait for Enter at the end |
| `-Quick` | run the quick fix without the menu |

Engine flags:

| Flag | Default | Effect |
|------|---------|--------|
| `-Address <ip:port>` | saved one | phone address for Wi-Fi ADB (saved to `.phone-address`) |
| `-MaxCpuPercent <50-100>` | `80` | CPU frequency cap, % of each policy's max |
| `-WatchSeconds <10-600>` | `90` | duration of `-Watch` |
| `-Interval <5-300>` | `20` | poll interval of `-Auto`, seconds |
| `-Force` | | kept for compatibility (model check is only a warning now) |
| `-NoRoot` | | do not try to get root |

The engine can also be run directly — it is self-contained and has its own menu:

```bat
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\06-flyme-reboot.ps1
```

## What "Quick fix" does

1. **CPU frequency cap** (`80 %` by default, `-MaxCpuPercent N` to change). Less heat → fewer thermal / watchdog resets. On this port a plain write to `scaling_max_freq` is reverted by `mtkpower` / `thermal` within a second, so the **MTK PPM hard limit** (`/proc/ppm/policy/hard_userlimit_max_cpu_freq`) is used when available, with a sysfs fallback and an honest read-back check.
2. **Diagnosis**: collects props, `pstore` / `ramoops`, logcat, temperatures, battery; checks for system/vendor conflicts (fingerprints, VNDK, SELinux `avc denied`, VINTF / HAL errors) and for apps that keep crashing. Report: `reports\flyme-reboot-<date>.txt`, with verdicts.
3. **Prevention**:
   - trims caches and checks free space on `/data` (warns above 90 % used);
   - disables the MediaTek logger (`com.mediatek.mtklogger`) if installed;
   - disables third-party apps that crashed 3+ times in the collected log (revertible);
   - turns off RAM Plus / auto-restart settings keys if such keys exist;
   - sets `persist.vendor.mtklog.log2sd.disabled 1`.
4. **Reboot fix** (`services.jar`): `LockSettingsService.ensureProfileKeystoreUnlocked` is neutralised (`nop` ×35 + `return-void`) so the `AssertionError` from the dead keystore no longer kills `system_server`; stale `services.odex` / `services.vdex` / `services.art` are parked as `.bak`. Applied only when the phone's `services.jar` has the known original sha1; verified by sha1 afterwards.
5. **Wi-Fi fix** (`service-wifi.jar`): `MacAddressUtil.obtainMacRandHashFunction*` return `null` (AOSP then falls back to the default MAC), delivered as a **bind-mount** over `/apex/com.android.wifi/javalib/service-wifi.jar` plus an init-rc that re-mounts it on every boot before zygote starts. The same init service also pushes zygote if the port stalls on the splash (automated, limited `-Recover`).
6. **Autostart**: the prevention script is installed to `/data/adb/service.d/flyme-reboot-fix.sh` (Magisk / KernelSU / APatch) or, when there is no root manager, to `/data/local/tmp/flyme-reboot-fix.sh` with an init-rc in `/system/etc/init/flyme-reboot-fix.rc`. It re-applies the CPU cap and the other settings at `sys.boot_completed=1`.
7. **State** is written to `reports\flyme-fix-state.txt` so `-Revert` knows what to undo.

The phone is never rebooted by the script.

## Patched JARs (not bundled)

The script works with pre-patched framework JARs that are derived from proprietary Samsung / Flyme firmware, so they are **not** part of this repository. Put them into `reports\` (it is git-ignored):

| File | SHA-1 | Used for |
|------|-------|----------|
| `reports\services.jar.bak.patched` | `48cc97bb8731420e776ca23030df305a9e326fbc` | reboot fix |
| `reports\service-wifi.jar.patched` | `846965f3fe8e16fdf17719783bb7812974e218e2` | Wi-Fi / boot-hang fix |

The engine also expects the **originals** in `reports\` (used by `-Revert` and to rebuild the patched copies):

| File | SHA-1 |
|------|-------|
| `reports\services.jar.bak` | `ea96aa4a47aaa04cadbf44581242695a7f01324c` |
| `reports\service-wifi.jar.bak` | `faf3af5e0e848fa3c6abdb94476bc7fa50047082` |

Only builds with exactly these sha1s are touched; on any other build the JAR fixes are skipped with a warning (diagnosis and the rest still work).

### Rebuild the patched copies from your own phone

No Java needed — `scripts\dex-patch.ps1` patches the method bytecode in place (the sizes of `classes.dex` and the jar stay the same; only the method body, DEX signature/checksum and zip CRC are recalculated).

```powershell
# 1) pull the originals from the phone (root needed)
adb root
New-Item -ItemType Directory -Force reports | Out-Null
adb pull /system/framework/services.jar reports\services.jar.bak
adb pull /apex/com.android.wifi/javalib/service-wifi.jar reports\service-wifi.jar.bak

# 2) services.jar: LockSettingsService.ensureProfileKeystoreUnlocked -> nop + return-void
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\dex-patch.ps1 `
  -JarPath reports\services.jar.bak `
  -MethodNames ensureProfileKeystoreUnlocked `
  -Apply -OutPath reports\services.jar.bak.patched

# 3) service-wifi.jar: MacAddressUtil.obtainMacRandHashFunction* -> return null
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\dex-patch.ps1 `
  -JarPath reports\service-wifi.jar.bak `
  -ClassDescriptor "Lcom/android/server/wifi/MacAddressUtil;" `
  -MethodNames obtainMacRandHashFunction,obtainMacRandHashFunctionForSap `
  -Apply -OutPath reports\service-wifi.jar.patched

# 4) check the sha1s match the table above
Get-FileHash -Algorithm SHA1 reports\services.jar.bak.patched, reports\service-wifi.jar.patched
```

`dex-patch.ps1` is a low-level helper; its console messages are in Russian. Run it without `-Apply` for a dry run.

## Live log on the phone screen

While the engine runs, the wrapper mirrors its output to the phone:

- `/sdcard/MTKFly/mtkfly.html` — dark page with the MTKFly header, coloured log lines, `<meta refresh 2>` and auto-scroll to the bottom (the latest lines are always visible). It is opened on the phone once via `am start -a android.intent.action.VIEW -d file:///sdcard/MTKFly/mtkfly.html -t text/html`.
- `/sdcard/MTKFly/mtkfly.log` — plain-text copy of the same log.
- If the phone has no HTML viewer / browser that accepts `file://`, the wrapper falls back to a **BigText notification** (`cmd notification post -S bigtext`, last 25 lines — pull down the notification shade to read it).
- Helper on the phone: `/data/local/tmp/mtkfly-show.sh html|notif`.

The page is pushed every ~2 s when new lines arrive, and once more (static, without refresh) when the run finishes. Disable the whole thing with `-NoPhoneLog`. The PC copy of the run log is `reports\mtkfly-last-run.log`.

## Files

```
MTKFly.cmd                    launcher: double-click -> logo + menu (or pass engine flags)
scripts\MTKFly.ps1            wrapper: logo, menu, coloured streaming, phone log mirror
scripts\06-flyme-reboot.ps1   the engine (self-contained, no external modules)
scripts\dex-patch.ps1         DEX patch helper (to rebuild the patched jars from your own phone)
tools\README.txt              optional local files (adb is downloaded here on first run)
```

Generated at runtime (git-ignored):

```
reports\                      reports, state file, patched JARs, mtkfly-last-run.log
.phone-address                remembered Wi-Fi ADB address
tools\platform-tools\         adb, downloaded automatically if missing
tools\opencamera.apk          optional local APK for the start pack
```

## What gets written to the phone

| Path on the phone | What |
|---|---|
| `/system/framework/services.jar` | patched reboot fix (original is kept in `reports\services.jar.bak` on the PC) |
| `/system/framework/oat/arm64/services.{odex,vdex,art}` | renamed to `.bak` (stale odex would shadow the patched jar) |
| `/data/local/tmp/service-wifi.jar` | patched Wi-Fi jar, bind-mounted over `/apex/com.android.wifi/javalib/service-wifi.jar` |
| `/system/etc/init/flyme-wifi-fix.rc` | re-mounts the Wi-Fi jar at boot, pushes zygote if boot stalls |
| `/data/adb/flyme/wifi-fix.sh` | boot script for the Wi-Fi fix (when `/data/adb` exists) |
| `/data/adb/service.d/flyme-reboot-fix.sh` or `/data/local/tmp/flyme-reboot-fix.sh` | prevention script re-applied at boot |
| `/system/etc/init/flyme-reboot-fix.rc` | init-rc that runs the prevention script (`sys.boot_completed=1`) |
| `/sdcard/MTKFly/mtkfly.html`, `mtkfly.log` | live log page / plain log for the phone screen |
| `/data/local/tmp/mtkfly-show.sh` | helper that opens the page or posts the notification |
| `/data/local/tmp/flyme-fix.log` | what the boot prevention script did after each boot |

Disabled packages and changed settings are recorded in `reports\flyme-fix-state.txt`; CPU limits are recorded there too (`cpu|...`, `ppm|...`).

## Undo / Revert

Menu item `9` or `MTKFly.cmd -Revert`:

- removes the MTK PPM hard limit and restores the max CPU frequencies;
- re-enables disabled packages and restores changed settings;
- removes the Wi-Fi fix (init-rc, script, bind-mount) and the prevention autostart (service.d + init-rc);
- restores the original `services.jar` from `reports\services.jar.bak` (and puts the parked odex/vdex back).

**Keep the `reports\` folder** — it holds the original `services.jar` and the patched JARs needed to revert or re-apply. Note that reverting the fixes brings back the original problems by design (the reboot loop / Wi-Fi boot hang).

There is also a safe manual escape hatch if the PC side is lost: the phone can be reflashed, or the files under `/system/etc/init/flyme-*.rc` removed in recovery.

## Troubleshooting

- **Device not found** — try another USB cable/port, accept the RSA prompt on the phone. For Wi-Fi ADB: `adb connect <phone-ip>:5555` or `MTKFly.cmd -Address <phone-ip>:5555`; the address is remembered in `.phone-address`.
- **Root lost after a reboot** — adbd comes back as `shell`; the engine calls `adb root` itself before root operations (`Ensure-Root`). If your build refuses `adb root`, only the non-root steps run.
- **Phone drops off during a run** (reboot) — the script waits up to ~4 minutes for it to come back over USB or the saved Wi-Fi address and continues.
- **Phone is hot** — the CPU cap is applied before the heavy log collection; use `-MaxCpuPercent 70` for a stricter cap.
- **"missing reports\services.jar.bak.patched"** — the patched JARs are not bundled; rebuild them from your own phone (see [Patched JARs](#patched-jars-not-bundled)) or copy your `reports\` folder in.
- **PowerShell blocks the script** — the launcher already uses `-ExecutionPolicy Bypass`; if downloaded files are blocked: `Unblock-File MTKFly.cmd, scripts\*.ps1`.
- **The log page does not open on the phone** — the wrapper falls back to a notification automatically; check the notification shade.

## Limitations

- Built for the FlymeOS GSI port on **Samsung Galaxy A22 5G (SM-A226B / MT6833, Android 13 GSI, kernel 6.6.50-H3CKED)**. The JAR fixes are tied to the exact firmware builds (sha1 checked); other builds get diagnosis and prevention warnings only.
- **TEE / GateKeeper is dead at the firmware level** on this port — a lock code (PIN / pattern) cannot be fixed by a script. `-PinFix` only explains why; no bypass is attempted (a fake unlock would lock you out).
- Writing the JARs / init-rc needs `/system` writable (`mount -o rw,remount /`; verity off). On a read-only system the script reports it and installs only what it can.
- Kernel panics / hardware watchdogs or a broken system/vendor pair cannot be cured at runtime — the diagnosis report tells you and gives you the evidence to show the port author.
- Touch problems in recovery (stock or custom) are unrelated to this tool and are not covered.
- Console UI is in English. Windows PowerShell 5.1 only (Windows 10/11).

---

*Not affiliated with Samsung, MediaTek or Meizu/Flyme. Use at your own risk — the script modifies system partitions on your phone; keep the `reports\` folder and a firmware backup.*
"# MTKFly-A22-5G" 
