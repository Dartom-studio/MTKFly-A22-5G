# 06-flyme-reboot.ps1 - FlymeOS port on MediaTek (SM-A226B): why it reboots + how to stop it.
#
# What it does:
#   1) finds out why the phone rebooted (props, pstore/ramoops, logcat, temps, battery)
#   1a) checks the usual suspect on such ports - a system/vendor conflict:
#       system and vendor fingerprints, VNDK, SELinux (avc denied), VINTF/HAL errors
#       in the log, and who keeps crashing (repeated FATAL EXCEPTION can kill the shell)
#   2) applies prevention for spontaneous reboots:
#        - caps the max CPU frequency (less heat -> fewer watchdogs / thermal resets)
#        - disables the MTK logger, RAM Plus / auto-restart (if such keys exist)
#        - disables third-party apps that crash over and over (revertible)
#        - trims the cache and checks free space on /data
#        - drops an sh script into /data/adb/service.d so the caps are re-applied
#          after every boot (+ an init-rc in /system/etc/init when there is no Magisk)
#   3) embedded reboot fix: LockSettingsService.ensureProfileKeystoreUnlocked inside
#      services.jar is neutralised (nop x35 + return-void). The script checks the sha1
#      of /system/framework/services.jar and re-applies the patch if it was restored.
#   4) Wi-Fi fix (-WifiFix): the port's TEE/GateKeeper is dead, KeyStore2.getService()
#      returns null and MacAddressUtil throws an NPE inside system_server as soon as
#      Wi-Fi connects -> system_server dies, zygote never comes back, the phone sits
#      on the FlymeOS splash forever.
#      We bind-mount a patched service-wifi.jar (both public wrappers return null;
#      AOSP then falls back to config.getRandomizedMacAddress()) and install an
#      init-rc that re-mounts it on every boot, BEFORE zygote starts.
#      The same init service also pushes zygote when the port fails to finish
#      booting (system_server dead -> the phone sits on the splash forever);
#      that is the automated version of -Recover, limited to two attempts.
#   5) recovery (-Recover): pulls the phone out of that hang - mounts the Wi-Fi patch,
#      starts zygote, waits for system_server, closes the stuck boot animation and
#      takes a screenshot so you can see the result.
#   6) start pack (-StartPack): F-Droid, Fennec F-Droid, Open Camera, Fossify Gallery.
#   7) lock code (-PinFix): honest diagnosis of why a PIN/pattern cannot be set.
#      It does NOT bypass GateKeeper - a bypass would give you a code that fails at
#      unlock time and locks you out of the phone.
#
# SELF-CONTAINED: shared helpers (lib.ps1) are inlined - nothing is imported from outside.
#
# RUN:
#   powershell -ExecutionPolicy Bypass -File scripts\06-flyme-reboot.ps1
#   -> a menu appears, press 1 (or Enter) for the quick fix (diagnosis + all fixes)
#
# Or with a key straight away (no menu):
#   ... -Quick             quick fix without the menu (used by the MTKFly wrapper)
#   ... -Diagnose          only collect the logs and name the cause
#   ... -Watch             90 s of live logcat monitoring
#   ... -Revert            undo everything this script changed
#   ... -Recover           fix a boot hang (phone stuck on the FlymeOS splash)
#   ... -WifiFix           install only the Wi-Fi fix (patched service-wifi.jar)
#   ... -StartPack         install F-Droid, Fennec, Open Camera, Fossify Gallery
#   ... -PinFix            diagnose why a lock code cannot be set
#   ... -Force             (kept for compatibility: the model check is only a warning now)
#   ... -NoRoot            do not try to get root
#   ... -MaxCpuPercent 70  stricter CPU cap (default 80)
#   ... -Auto              permanent ADB mode: waits for the phone and re-applies the
#                          fixes after EVERY reboot. Stop with Ctrl+C
#   ... -Interval 20       how often -Auto checks the connection (seconds)
#
# Wi-Fi ADB: the phone address is remembered in .phone-address in the project root and
# reconnected automatically until the phone shows up over USB or Wi-Fi.

param(
    [switch]$Quick,
    [switch]$Diagnose,
    [switch]$Watch,
    [switch]$Revert,
    [switch]$Recover,
    [switch]$WifiFix,
    [switch]$StartPack,
    [switch]$PinFix,
    [switch]$Force,
    [switch]$NoRoot,
    [string]$Address,
    [ValidateRange(50, 100)]
    [int]$MaxCpuPercent = 80,
    [ValidateRange(10, 600)]
    [int]$WatchSeconds = 90,
    [switch]$Auto,
    [ValidateRange(5, 300)]
    [int]$Interval = 20
)

$ErrorActionPreference = 'Stop'

# ----------------------------------------------------------------- console output

function Write-Step { param([string]$Text) Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Text) Write-Host "  [ok] $Text" -ForegroundColor Green }
function Write-Warn { param([string]$Text) Write-Host "  [!]  $Text" -ForegroundColor Yellow }
function Write-Bad  { param([string]$Text) Write-Host "  [x]  $Text" -ForegroundColor Red }
function Write-Info { param([string]$Text) Write-Host "       $Text" -ForegroundColor Gray }

# ----------------------------------------------------------------- paths and adb

function Get-ProjectRoot { return (Split-Path -Parent $PSScriptRoot) }

function Get-ReportsDir {
    $d = Join-Path (Get-ProjectRoot) 'reports'
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}

function Get-AdbExe {
    $root = Get-ProjectRoot
    $candidates = @(
        (Join-Path $root 'tools\platform-tools\adb.exe'),
        (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'),
        (Join-Path $env:USERPROFILE 'AppData\Local\Android\Sdk\platform-tools\adb.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Install-Adb {
    $root = Get-ProjectRoot
    $tools = Join-Path $root 'tools'
    New-Item -ItemType Directory -Force -Path $tools | Out-Null
    $zip = Join-Path $tools 'platform-tools.zip'

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $url = 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip'
    Write-Info ('downloading ' + $url)
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing

    if (Test-Path -LiteralPath (Join-Path $tools 'platform-tools')) {
        Remove-Item -LiteralPath (Join-Path $tools 'platform-tools') -Recurse -Force
    }
    Expand-Archive -LiteralPath $zip -DestinationPath $tools -Force
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue

    $adb = Join-Path $tools 'platform-tools\adb.exe'
    if (-not (Test-Path -LiteralPath $adb)) { throw 'adb.exe not found after unpacking.' }
    Write-Ok "adb ready: $adb"
    return $adb
}

function Get-AdbOrInstall {
    $adb = Get-AdbExe
    if ($adb) { return $adb }
    return (Install-Adb)
}

# ----------------------------------------------------------------- adb wrappers

function Invoke-Adb {
    param([string[]]$AdbArgs)
    if (-not $global:PHONE_ADB) { throw 'No adb yet. Run Connect-Phone first.' }
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # adb stderr must not kill the script
    try { $out = & $global:PHONE_ADB @AdbArgs 2>&1 } finally { $ErrorActionPreference = $eap }
    return ((($out | ForEach-Object { "$_" }) -join "`n").TrimEnd())
}

# adb says the phone is gone (reboot, cable, adbd restart). The run must survive
# that instead of dying on the next command - this is the main "script crashed"
# cause on this port.
function Test-AdbGone {
    param([string]$Text)
    if (-not $Text) { return $false }
    return ($Text -match '(?i)no devices/emulators found|device .*not found|error: closed|error: device offline|protocol fault|connection reset|device still authorizing')
}

function Wait-PhoneBack {
    param([int]$Seconds = 240)
    $deadline = (Get-Date).AddSeconds($Seconds)
    $announced = $false
    while ((Get-Date) -lt $deadline) {
        $s = Sync-PhoneConnection -PhoneAddress $global:PHONE_ADDRESS
        if ($s -and (Get-PhoneState -Serial $s) -eq 'device') {
            # The phone rebooted: adbd comes back as "shell" and root is gone.
            # Without this every later command silently does nothing (nsenter
            # "Permission denied", mount rc=1, empty CPU cap) - that is exactly
            # why the run "did not work" after an unexpected reboot.
            $global:PHONE_ROOT = $null
            Start-Sleep -Seconds 3
            $global:PHONE_ROOT = Find-Root
            return $s
        }
        if (-not $announced) { Write-Warn 'Waiting for the phone to come back...'; $announced = $true }
        Start-Sleep -Seconds 3
    }
    return $null
}

function Invoke-Phone {
    param([string[]]$PhoneArgs)
    if (-not $global:PHONE_SERIAL) { throw 'Not connected. Run Connect-Phone first.' }
    $out = ''
    for ($a = 0; $a -le 2; $a++) {
        $out = Invoke-Adb (@('-s', $global:PHONE_SERIAL) + $PhoneArgs)
        if (-not (Test-AdbGone $out)) { return $out }
        if ($a -eq 2) { break }
        $null = Wait-PhoneBack
    }
    return $out
}

function Push-File {
    param([string]$Local, [string]$Remote)
    $out = ''
    for ($a = 0; $a -le 2; $a++) {
        $out = Invoke-Adb @('push', $Local, $Remote)
        if (-not (Test-AdbGone $out)) { return $out }
        if ($a -eq 2) { break }
        $null = Wait-PhoneBack
    }
    return $out
}

function Install-Apk {
    param([string]$Path)
    $out = ''
    for ($a = 0; $a -le 2; $a++) {
        $out = Invoke-Adb @('install', '-r', $Path)
        if (-not (Test-AdbGone $out)) { return $out }
        if ($a -eq 2) { break }
        $null = Wait-PhoneBack
    }
    return $out
}

function Invoke-PhoneShell {
    param([string]$Command)
    return (Invoke-Phone -PhoneArgs @('shell', $Command))
}

function Invoke-PhoneSU {
    param([string]$Command)
    if (-not $global:PHONE_ROOT) { return '' }
    if ($global:PHONE_ROOT -eq 'adb') { return (Invoke-PhoneShell $Command) }   # adbd is already root
    if ($global:PHONE_ROOT -eq 'su-0') { $full = "su 0 sh -c '$Command'" }
    else { $full = "su -c '$Command'" }
    return (Invoke-PhoneShell $full)
}

function Split-Out {
    param([string]$Text)
    if (-not $Text) { return @() }
    return @(($Text -split "`r?`n") | Where-Object { $_ -and $_.Trim() })
}

function Get-PhoneProp {
    param([string]$Name)
    $v = Invoke-PhoneShell ('getprop ' + $Name)
    if ($v) { return $v.Trim() }
    return ''
}

# ------------------------------------------------- remembered Wi-Fi address (.phone-address)

function Get-PhoneAddressPath { return (Join-Path (Get-ProjectRoot) '.phone-address') }

function Get-SavedPhoneAddress {
    $f = Get-PhoneAddressPath
    if (Test-Path -LiteralPath $f) {
        $v = (Get-Content -LiteralPath $f -Raw).Trim()
        if ($v) { return $v }
    }
    return $null
}

function Save-PhoneAddress {
    param([string]$Address)
    if (-not $Address -or $Address -notmatch ':') { return }
    Set-Content -LiteralPath (Get-PhoneAddressPath) -Value $Address -Encoding ASCII -NoNewline
}

# ----------------------------------------------------------------- connection

function Get-PhoneState {
    param([string]$Serial)
    $raw = Invoke-Adb @('devices')
    foreach ($line in (Split-Out $raw)) {
        $t = $line.Trim()
        if (-not $t.StartsWith($Serial)) { continue }
        if ($t -match '\sdevice$')       { return 'device' }
        if ($t -match '\sunauthorized$') { return 'unauthorized' }
        if ($t -match '\soffline$')      { return 'offline' }
    }
    return 'missing'
}

function Connect-Phone {
    param([string]$PhoneAddress, [switch]$NoPrompt)

    $adb = Get-AdbOrInstall
    $global:PHONE_ADB = $adb
    $null = Invoke-Adb @('start-server')

    $serial = $null
    $bad = $null
    foreach ($line in (Split-Out (Invoke-Adb @('devices')))) {
        $t = $line.Trim()
        if ($t -match '^(\S+)\s+(device|unauthorized|offline)$') {
            if ($Matches[2] -eq 'device') { $serial = $Matches[1]; break }
            if (-not $bad) { $bad = $Matches[1] }
        }
    }

    # unauthorized/offline are still worth working with - the loop below sorts them out
    if (-not $serial -and $bad) { $serial = $bad }

    if (-not $serial) {
        $addr = $PhoneAddress
        # 1) remembered Wi-Fi address (.phone-address) - try it without asking
        if (-not $addr) {
            $saved = Get-SavedPhoneAddress
            if ($saved) {
                Write-Info ("trying the saved address: {0}" -f $saved)
                $null = Invoke-Adb @('connect', $saved)
                Start-Sleep -Seconds 2
                if ((Get-PhoneState -Serial $saved) -eq 'device') { $serial = $saved }
            }
        }
        if (-not $serial -and $NoPrompt) {
            Write-Warn 'No device and the saved address did not answer - will retry later.'
            return $null
        }
        if (-not $serial) {
            if (-not $addr) {
                Write-Host ''
                Write-Info 'Phone is not visible over USB. Enable USB debugging and plug the cable in.'
                $addr = Read-Host '  Or type an IP for Wi-Fi ADB (Enter = cancel)'
                if ($addr) { $addr = $addr.Trim() } else { $addr = '' }
            }
            if (-not $addr) { throw 'Device not found.' }
            if ($addr -notmatch ':') { $addr = $addr + ':5555' }
            $null = Invoke-Adb @('connect', $addr)
            Start-Sleep -Seconds 2
            $serial = $addr
        }
    }

    Write-Step "Connecting to $serial"
    $asked = $false
    for ($i = 1; $i -le 15; $i++) {
        $state = Get-PhoneState -Serial $serial
        if ($state -eq 'device') { break }

        if ($state -eq 'unauthorized') {
            if (-not $asked) {
                Write-Warn 'The phone is waiting for debugging permission.'
                Write-Info 'On the screen: "Allow USB debugging?" -> tick "Always allow" -> OK'
                if (-not $NoPrompt) { Read-Host '  Press Enter once you allowed it' }
                $asked = $true
            }
            Start-Sleep -Seconds 2
        }
        elseif ($state -eq 'offline') {
            Write-Warn "Device is offline, reconnecting ($i/15)..."
            $null = Invoke-Adb @('reconnect', 'offline')
            Start-Sleep -Seconds 3
        }
        else {
            Write-Warn "No device $serial ($i/15) - check the cable and USB debugging"
            $null = Invoke-Adb @('reconnect')
            Start-Sleep -Seconds 3
        }
    }

    $state = Get-PhoneState -Serial $serial
    if ($state -ne 'device') {
        if ($NoPrompt) { Write-Warn "Not connected ($serial, $state) - waiting."; return $null }
        Write-Bad "Could not connect (state: $state)."
        Write-Info 'Check: a real data cable (not charge-only), USB debugging, the prompt on the screen.'
        throw 'Connection failed.'
    }

    $global:PHONE_SERIAL = $serial
    if ($serial -match ':') { Save-PhoneAddress $serial }   # remember the Wi-Fi address
    Write-Ok "Connected ($serial)"
    return $serial
}

# ------------------------------------------- auto-connect (for -Auto and reconnects)

function Sync-PhoneConnection {
    param([string]$PhoneAddress)

    if (-not $global:PHONE_ADB) {
        $global:PHONE_ADB = Get-AdbOrInstall
        $null = Invoke-Adb @('start-server')
    }

    # USB is preferred
    foreach ($line in (Split-Out (Invoke-Adb @('devices')))) {
        $t = $line.Trim()
        if ($t -match '^(\S+)\s+device$' -and $Matches[1] -notmatch ':') {
            if ($global:PHONE_SERIAL -ne $Matches[1]) { $global:PHONE_SERIAL = $Matches[1]; Write-Ok ('ADB USB: ' + $Matches[1]) }
            return $Matches[1]
        }
    }

    # Wi-Fi: explicit -Address first, then the remembered one
    $candidates = @()
    if ($PhoneAddress) { $a = $PhoneAddress; if ($a -notmatch ':') { $a = $a + ':5555' }; $candidates += $a }
    $saved = Get-SavedPhoneAddress
    if ($saved) { $candidates += $saved }
    foreach ($a in ($candidates | Select-Object -Unique)) {
        $null = Invoke-Adb @('connect', $a)   # output is noisy when the phone is away
        if ((Get-PhoneState -Serial $a) -eq 'device') {
            if ($global:PHONE_SERIAL -ne $a) { $global:PHONE_SERIAL = $a; Write-Ok ('ADB Wi-Fi: ' + $a) }
            Save-PhoneAddress $a
            return $a
        }
    }
    return $null
}

# ----------------------------------------------------------------- device check

function Assert-Device {
    $model   = Get-PhoneProp 'ro.product.model'
    $device  = Get-PhoneProp 'ro.product.device'
    $rel     = Get-PhoneProp 'ro.build.version.release'
    $sdk     = Get-PhoneProp 'ro.build.version.sdk'
    $display = Get-PhoneProp 'ro.build.display.id'
    $flyme   = Get-PhoneProp 'ro.flyme.version'
    if (-not $flyme) { $flyme = Get-PhoneProp 'ro.flyme.ui.version.name' }
    if (-not $flyme -and $display -match '(?i)flyme') { $flyme = $display }

    Write-Step 'Device'
    Write-Info ("model:    {0} ({1})" -f $model, $device)
    Write-Info ("Android:  {0} (SDK {1})" -f $rel, $sdk)
    Write-Info ("build:    {0}" -f $display)
    if ($flyme) { Write-Info ("Flyme:    {0}" -f $flyme) }

    if ($model -notmatch 'SM-A226B') {
        # Ports can only be trusted partially: model props are often inherited from
        # the donor device. This used to be a hard stop - that is why it "did not work".
        Write-Warn ("Model in props: {0} ({1}) - expected SM-A226B." -f $model, $device)
        Write-Info 'A port may replace the name/model - that itself is a system/vendor conflict symptom.'
        Write-Info 'Working with whatever is connected (everything reverts with -Revert).'
    }
    if ($rel -and $rel -ne '13') { Write-Warn "Android 13 expected, got $rel - some commands may not match." }
    if (-not $flyme) { Write-Warn 'No Flyme properties found (ports often strip them) - continuing.' }

    return @{ Model = $model; Android = $rel; Display = $display; Flyme = $flyme }
}

function Find-Root {
    if ($NoRoot) { Write-Info 'Not looking for root (-NoRoot).'; return $null }
    Write-Step 'Looking for root'

    # 1) adbd is already root (e.g. after adb root in this session)
    $id = Invoke-Phone -PhoneArgs @('shell', 'id')
    if ($id -match 'uid=0') { Write-Ok 'root found (adbd)'; return 'adb' }

    # 2) try to raise root through adb root (debuggable builds, like a GSI)
    $null = Invoke-Phone -PhoneArgs @('root')
    for ($i = 0; $i -lt 5; $i++) {
        Start-Sleep -Seconds 2
        $id = Invoke-Phone -PhoneArgs @('shell', 'id')
        if ($id -match 'uid=0') { Write-Ok 'root found (adb root)'; return 'adb' }
        if ($id -match 'uid=\d+') { break }   # adbd came up without root - fall through to su
    }

    # 3) su (Magisk/KernelSU/etc.)
    Write-Info 'if it hangs - a prompt appears on the phone screen, tap "Allow"'
    $out = Invoke-Adb @('shell', 'su -c id')
    if ($out -match 'uid=0') { Write-Ok 'root found (su -c)'; return 'su-c' }
    $out = Invoke-Adb @('shell', 'su 0 id')
    if ($out -match 'uid=0') { Write-Ok 'root found (su 0)'; return 'su-0' }
    Write-Warn 'No root: only diagnosis and safe edits remain.'
    Write-Info 'If a prompt did appear on the phone - allow it and restart the script.'
    return $null
}

function Find-RootKind {
    # M = Magisk, K = KernelSU, A = APatch, S = /data/adb/service.d exists
    if (-not $global:PHONE_ROOT) { return '' }
    $out = Invoke-PhoneSU '[ -d /data/adb/magisk ] && echo M; [ -d /data/adb/ksu ] && echo K; [ -d /data/adb/ap ] && echo A; [ -d /data/adb/service.d ] && echo S; true'
    return ((Split-Out $out) -join '')
}

# Root can silently disappear in the middle of a run (the phone reboots, adbd
# comes back as "shell"). Re-check it instead of trusting $global:PHONE_ROOT.
function Ensure-Root {
    if ($NoRoot) { return $false }
    if ($global:PHONE_ROOT) {
        $id = Invoke-PhoneShell 'id'
        if (-not $id) { return $true }          # no answer - cannot tell, keep going
        if ($id -match 'uid=0') { return $true }
        Write-Warn 'Root is gone (the phone rebooted) - getting it back...'
    }
    $global:PHONE_ROOT = Find-Root
    return [bool]$global:PHONE_ROOT
}

# ----------------------------------------------------------------- diagnostics

function Get-RebootVerdict {
    param(
        [string]$Reasons,
        [string]$Pstore,
        [string]$Crash,
        [string]$Vintf,
        [int]$Avcs,
        $Level,
        $Voltage,
        [double]$MaxTemp,
        [int]$DataPct,
        [hashtable]$Crashers
    )

    $v = @()
    $all = $Reasons + "`n" + $Pstore

    if ($all -match '(?i)kernel panic|panic - not syncing') {
        $v += 'KERNEL PANIC - a failure at kernel level (a driver or a port blob). Prevention only lowers the odds; the cure is updating the port. Send the pstore file from reports to the port author.'
    }
    if ($all -match '(?i)watchdog|\bwdt\b|swt:|wdt_bark|hw_reboot') {
        $v += 'WATCHDOG (MTK) - the kernel froze and was reset. Frequent causes: overheating and broken drivers. The CPU frequency cap is exactly for this.'
    }
    if ($all -match '(?i)unable to handle kernel|kernel oops|\bBUG: |general protection fault') {
        $v += 'KERNEL OOPS - a driver/module crashed. Look at the Call trace in pstore: the module name is there.'
    }
    if ($all -match '(?i)thermal|over.?temp|trip point|temp.*shutdown|shutting down.*deg') {
        $v += 'OVERHEATING - thermal protection kick-in looks like a sudden reboot. Check the temperature above, take the case off, do not game while charging.'
    }
    if ($all -match '(?i)out of memory|oom-killer|lowmemorykiller|lmk') {
        $v += 'OUT OF MEMORY - a critical process was killed. Turn off RAM Plus/remove extra apps, drop heavy modules.'
    }
    if ($all -match '(?i)ext4-fs error|i/o error|blk_update_request|mmc.*error|f2fs.*error') {
        $v += 'STORAGE FAILURE - eMMC/filesystem errors. Check free space on /data, wipe cache in recovery; on repeats the storage is wearing out.'
    }
    if ($Vintf -match '(?i)vintf|compatibility matrix|required.*hal|hal.*not found|failed to (get|register|declare)') {
        $v += 'SYSTEM/VENDOR CONFLICT: the system requires HAL/interfaces the vendor does not have (or has different ones). This is a ROM bug - vendor must come from the same base as the system. Prevention will not cure it; it is fixed by aligning the vendor / a new port release.'
    }
    if ($Avcs -ge 20) {
        $v += ("SYSTEM/VENDOR CONFLICT (SELinux): {0} avc denied refusals - the system speaks to the drivers in a different language than the vendor expects. A frequent cause of HAL crashes and reboots on ports." -f $Avcs)
    }
    if ($Crash -match '(?i)system_server') {
        $v += 'CRASHING system_server - the shell restarts (the phone "reboots" in front of you). See which apps are in the crash log.'
    }
    if ($Crashers -and $Crashers.Count -gt 0) {
        $top = $null
        foreach ($e in $Crashers.GetEnumerator()) {
            if (-not $top -or $e.Value -gt $top.Value) { $top = $e }
        }
        if ($top -and $top.Value -ge 3 -and $top.Key -notmatch '^(system_server|android|com\.android\.systemui)$') {
            $v += ("CRASHING PROCESS: {0} ({1} crashes) - repeated crashes can take the shell down. Third-party ones are disabled by the prevention step (revert with -Revert), system ones are described in the report." -f $top.Key, $top.Value)
        }
    }
    if ($Reasons -match '(?i)low_?battery|\bbattery\b|power_loss|\bvolt') {
        $v += 'POWER - reboot on power/battery. If the voltage under load is below ~3500 mV it is a sag (battery/contacts).'
    }
    if ($Voltage -gt 0 -and $Voltage -lt 3500) {
        $v += ("LOW VOLTAGE ({0} mV) - under load the phone may simply switch off." -f $Voltage)
    }
    if ($MaxTemp -ge 45) {
        $v += ("DEVICE TOO HOT ({0} C) - take breaks from load more often, this is the direct road to a thermal reset." -f $MaxTemp.ToString('F1', [Globalization.CultureInfo]::InvariantCulture))
    }
    if ($DataPct -ge 90) {
        $v += ("LOW SPACE ON /DATA ({0}%) - a full partition also causes strange failures." -f $DataPct)
    }
    if ($Reasons -match '(?i)userrequested|longkey|powerkey|reboot,cold|reboot$|shutdown') {
        $v += 'Normal reboot (requested by the user/buttons) - not an emergency reboot.'
    }
    if ($Reasons -match '(?i)recovery|sideload|ota') {
        $v += 'Reboot into recovery/update - expected behaviour.'
    }

    if ($v.Count -eq 0) {
        $v += 'No obvious traces of a panic. Most likely an ordinary reboot or an app failure: collect the logs right after the next reboot (-Diagnose), pstore is still fresh then.'
    }
    return $v
}

function Get-RebootReport {
    Write-Step 'Collecting logs from the last reboot'
    $Lines = New-Object 'System.Collections.Generic.List[string]'
    $reasons = ''
    $pstoreText = ''
    $crashText = ''
    $maxTemp = 0.0
    $level = 0
    $voltage = 0
    $dataPct = 0

    # ---- device and uptime
    $Lines.Add('=== Device ===')
    foreach ($k in @('ro.product.model', 'ro.product.device', 'ro.build.display.id', 'ro.flyme.version', 'ro.build.version.release', 'ro.build.version.sdk')) {
        $v = Get-PhoneProp $k
        if ($v) { $Lines.Add(('  {0} = {1}' -f $k, $v)) }
    }
    $upRaw = (Invoke-PhoneShell 'cat /proc/uptime')
    $upSec = 0
    if ($upRaw -match '(\d+(?:\.\d+)?)') { $upSec = [int][double]$Matches[1] }
    $Lines.Add(('  uptime: {0} h {1} min (small = the phone rebooted recently)' -f [int]($upSec / 3600), [int](($upSec % 3600) / 60)))

    # ---- reboot reason
    $Lines.Add('=== Reboot reason (props) ===')
    $reasonFound = $false
    foreach ($k in @('ro.boot.bootreason', 'ro.boot.poweroff_reason', 'ro.boot.last_powerup_reason', 'ro.boot.atl_bootreason', 'sys.boot.reason', 'persist.sys.boot.reason', 'vendor.boot.bootreason', 'ro.boot.bootreason_ex')) {
        $val = Get-PhoneProp $k
        if ($val -and $val -notmatch '^(unknown|empty)$') {
            $Lines.Add(('  {0} = {1}' -f $k, $val))
            $reasons += $val + "`n"
            $reasonFound = $true
        }
    }
    if (-not $reasonFound) { $Lines.Add('  (empty - this ROM does not fill these props)') }

    # ---- battery
    $Lines.Add('=== Battery ===')
    foreach ($line in Split-Out (Invoke-PhoneShell 'dumpsys battery')) {
        if ($line -match 'level:\s*(\d+)')          { $level = [int]$Matches[1] }
        if ($line -match 'voltage:\s*(\d+)')        { $voltage = [int]$Matches[1] }
        if ($line -match 'temperature:\s*(\d+)')    { $maxTemp = [int]$Matches[1] / 10.0 }
        if ($line -match '^\s*(level|voltage|temperature|status|health):') { $Lines.Add(('  ' + $line.Trim())) }
    }

    # ---- temperature
    $Lines.Add('=== Temperature (thermal zones) ===')
    $tzCmd = 'for z in /sys/class/thermal/thermal_zone*; do tt=$(cat $z/temp 2>/dev/null); nm=$(cat $z/type 2>/dev/null); [ -n "$tt" ] && echo "$nm $tt"; done'
    $zones = @()
    foreach ($line in Split-Out (Invoke-PhoneShell $tzCmd)) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Count -lt 2) { continue }
        $raw = 0
        if (-not [int]::TryParse($parts[$parts.Count - 1], [ref]$raw)) { continue }
        $deg = if ($raw -gt 1000) { $raw / 1000.0 } else { $raw }
        $name = ($parts[0..($parts.Count - 2)] -join ' ')
        $zones += [pscustomobject]@{ Name = $name; Deg = $deg }
    }
    if ($zones.Count -eq 0) {
        $Lines.Add('  zones not readable (root needed for full access)')
    }
    else {
        foreach ($z in ($zones | Sort-Object -Property Deg -Descending | Select-Object -First 6)) {
            $Lines.Add(('  {0,-28} {1} C' -f $z.Name, $z.Deg.ToString('F1', [Globalization.CultureInfo]::InvariantCulture)))
        }
        $hottest = ($zones | Sort-Object -Property Deg -Descending | Select-Object -First 1).Deg
        if ($hottest -gt $maxTemp) { $maxTemp = $hottest }
    }

    # ---- free space
    $Lines.Add('=== Free space on /data ===')
    $dfLast = (Split-Out (Invoke-PhoneShell 'df -h /data') | Select-Object -Last 1)
    if ($dfLast) {
        $Lines.Add(('  ' + $dfLast.Trim()))
        if ($dfLast -match '(\d+)%') { $dataPct = [int]$Matches[1] }
    }

    # ---- system/vendor conflict
    $Lines.Add('=== System/vendor conflict (VINTF, VNDK, SELinux) ===')
    foreach ($k in @('ro.build.fingerprint', 'ro.system.build.fingerprint', 'ro.system_ext.build.fingerprint', 'ro.vendor.build.fingerprint', 'ro.bootimage.build.fingerprint', 'ro.vndk.version', 'ro.product.first_api_level', 'ro.board.first_api_level', 'ro.treble.enabled')) {
        $val = Get-PhoneProp $k
        if ($val) { $Lines.Add(('  {0} = {1}' -f $k, $val)) }
    }
    $enf = (Invoke-PhoneShell 'getenforce').Trim()
    if ($enf) { $Lines.Add(('  SELinux: ' + $enf)) }

    # VINTF/HAL errors from the current boot log
    $vintfCmd = 'logcat -b all -d -v time | grep -Ei "vintf|compatibility matrix|required.*hal|hal.*not found|hwservicemanager|failed to (get|register|declare)" | tail -40'
    $vintfLines = Split-Out (Invoke-PhoneShell $vintfCmd)
    $Lines.Add(('  system/vendor lines in the log: {0}' -f $vintfLines.Count))
    foreach ($l in $vintfLines) { $Lines.Add(('     ' + $l.Trim())) }
    $vintfText = ($vintfLines -join "`n")

    # avc denials - a sign that system and vendor "speak" differently
    $avcs = 0
    if ($global:PHONE_ROOT) {
        $avcRaw = (Invoke-PhoneSU 'dmesg | grep -c "avc:"')
        if ($avcRaw -match '^\s*(\d+)') { $avcs = [int]$Matches[1] }
        $Lines.Add(('  avc denied in dmesg: {0}' -f $avcs))
        foreach ($a in Split-Out (Invoke-PhoneSU 'dmesg | grep "avc:" | tail -8')) { $Lines.Add(('     ' + $a.Trim())) }
    }
    else { $Lines.Add('  avc denied: root needed (dmesg)') }

    # ---- pstore (previous boot logs)
    $Lines.Add('=== pstore - logs from the previous boot ===')
    if (-not $global:PHONE_ROOT) {
        $Lines.Add('  no root - pstore is normally unreadable, the panic reason cannot be seen.')
    }
    else {
        $psFiles = Split-Out (Invoke-PhoneSU 'ls /sys/fs/pstore 2>/dev/null')
        if ($psFiles.Count -eq 0) {
            $Lines.Add('  pstore is empty (no logs survive a normal reboot).')
        }
        $hitPat = '(?i)kernel panic|watchdog|\bwdt\b|\bswt\b|bug:|unable to handle|oops|out of memory|oom-killer|thermal|over.?temp|trip point|ext4-fs error|i/o error|blk_update_request|call trace|reboot:|system_server|lowmemory'
        foreach ($f in $psFiles) {
            $fname = $f.Trim()
            if ($fname -notmatch '^[A-Za-z0-9._-]+$') { continue }
            $content = Invoke-PhoneSU ('cat /sys/fs/pstore/' + $fname)
            $clines = Split-Out $content
            if ($clines.Count -eq 0) { continue }
            $hits = @($clines | Where-Object { $_ -match $hitPat })
            $Lines.Add(('  -- {0}: {1} lines, matches: {2}' -f $fname, $clines.Count, $hits.Count))
            foreach ($h in ($hits | Select-Object -First 60)) { $Lines.Add(('     ' + $h)) }
            $tail = @($clines | Select-Object -Last 25)
            if ($hits.Count -gt 0 -or $fname -like 'console*') {
                $Lines.Add('     ... tail:')
                foreach ($h in $tail) { $Lines.Add(('     ' + $h)) }
            }
            $pstoreText += (($hits -join "`n") + "`n" + (($tail -join "`n")) + "`n")
        }
    }

    # ---- tombstones
    $Lines.Add('=== Tombstones (crashed native processes) ===')
    $ts = Split-Out (Invoke-PhoneSU 'ls -lt /data/tombstones 2>/dev/null | head -6')
    if ($global:PHONE_ROOT -and $ts.Count -gt 0) { foreach ($t in $ts) { $Lines.Add(('  ' + $t.Trim())) } }
    elseif (-not $global:PHONE_ROOT) { $Lines.Add('  root needed') }
    else { $Lines.Add('  empty') }

    # ---- logcat
    $Lines.Add('=== logcat: crash buffer ===')
    $crashLines = Split-Out (Invoke-PhoneShell 'logcat -b crash -d -v time -t 200')
    $crashText = ($crashLines -join "`n")
    if ($crashText) { foreach ($l in (Split-Out $crashText)) { $Lines.Add(('  ' + $l)) } }
    else { $Lines.Add('  empty') }

    # who keeps crashing (this feeds the disable list in the prevention step)
    $Lines.Add('=== Who keeps crashing (FATAL EXCEPTION, repeats) ===')
    $crashers = @{}
    foreach ($l in $crashLines) {
        if ($l -match 'Process:\s*([A-Za-z0-9._]+)') {
            $pn = $Matches[1]
            if ($crashers.ContainsKey($pn)) { $crashers[$pn] = $crashers[$pn] + 1 } else { $crashers[$pn] = 1 }
        }
    }
    if ($crashers.Count -eq 0) {
        $Lines.Add('  no crashes found')
    }
    else {
        foreach ($e in ($crashers.GetEnumerator() | Sort-Object -Property Value -Descending | Select-Object -First 10)) {
            $Lines.Add(('  {0,-50} {1}x' -f $e.Key, $e.Value))
        }
    }
    $script:Crashers = $crashers

    $Lines.Add('=== logcat: boot/reboot events ===')
    $evCmd = 'logcat -b events -d -v time | grep -E "boot_progress|reboot|shutdown|am_crash|am_anr|poweroff|watchdog" | tail -40'
    $ev = Split-Out (Invoke-PhoneShell $evCmd)
    if ($ev.Count -gt 0) { foreach ($l in $ev) { $Lines.Add(('  ' + $l.Trim())) } }
    else { $Lines.Add('  nothing found') }

    # ---- output
    $verdicts = Get-RebootVerdict -Reasons $reasons -Pstore $pstoreText -Crash $crashText -Vintf $vintfText -Avcs $avcs -Level $level -Voltage $voltage -MaxTemp $maxTemp -DataPct $dataPct -Crashers $crashers
    $Lines.Add('=== Verdict ===')
    $i = 1
    foreach ($v in $verdicts) { $Lines.Add(('  {0}. {1}' -f $i, $v)); $i++ }

    return @{ Text = ($Lines -join "`r`n"); Verdicts = $verdicts; MaxTemp = $maxTemp }
}

function Save-RebootReport {
    param($Report)
    $dir = Get-ReportsDir
    $path = Join-Path $dir ('flyme-reboot-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine(('Report: {0}  device: {1}  ({2})' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $global:PHONE_SERIAL, $global:PHONE_MODEL))
    [void]$sb.AppendLine(('=' * 70))
    [void]$sb.AppendLine($Report.Text)
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($path, $sb.ToString(), $enc)
    return $path
}

# ----------------------------------------------------------------- prevention

$script:StateFile = $null
$script:FixState = New-Object 'System.Collections.Generic.List[string]'
$script:Crashers = @{}

function Load-FixState {
    $script:StateFile = Join-Path (Get-ReportsDir) 'flyme-fix-state.txt'
    $script:FixState.Clear()
    if (Test-Path -LiteralPath $script:StateFile) {
        foreach ($line in Get-Content -LiteralPath $script:StateFile) {
            if ($line -and $line.Trim()) { $script:FixState.Add($line.Trim()) }
        }
    }
}

function Save-FixState {
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($script:StateFile, $script:FixState, $enc)
}

function Add-State {
    param([string]$Line)
    if ($script:FixState -notcontains $Line) { $script:FixState.Add($Line) }
}

# Cap the CPU. Called on its own BEFORE the heavy log collection: this port sits
# at 55-60 C and the report itself (logcat -b all, dmesg, pstore) is enough to
# push a hot phone into a watchdog reset.
function Set-CpuCap {
    if (-not (Ensure-Root)) { return }
    Write-Step ("CPU frequency cap ({0}% of max)" -f $MaxCpuPercent)
    $polDirs = Split-Out (Invoke-PhoneSU 'ls -d /sys/devices/system/cpu/cpufreq/policy* 2>/dev/null')
    if ($polDirs.Count -eq 0) { $polDirs = Split-Out (Invoke-PhoneSU 'ls -d /sys/devices/system/cpu/cpu*/cpufreq 2>/dev/null') }
    if ($polDirs.Count -eq 0) { Write-Warn 'No cpufreq policies found - skipping.'; return }

    # MTK PPM: mtkpower/thermal rewrites scaling_max_freq back to max within a
    # second, so the sysfs write alone looks like "the kernel refused it". The
    # PPM "hard user limit" sticks - prefer it when the kernel exposes it.
    $ppm = ((Invoke-PhoneSU 'test -w /proc/ppm/policy/hard_userlimit_max_cpu_freq && echo PPM') -match 'PPM')
    if ($ppm) { Write-Info 'using the MTK PPM hard limit (a plain scaling_max_freq write gets reverted)' }

    $cluster = -1
    foreach ($p in $polDirs) {
        $cluster++
        $p = $p.Trim()
        if ($p -notmatch '^/sys/devices/system/cpu/') { $cluster--; continue }
        $name = $p.Split('/')[-1]
        $cpuMax = (Invoke-PhoneSU ('cat {0}/cpuinfo_max_freq 2>/dev/null' -f $p)).Trim()
        if ($cpuMax -notmatch '^\d+$') { continue }
        $cpuMin = (Invoke-PhoneSU ('cat {0}/scaling_min_freq 2>/dev/null' -f $p)).Trim()
        # [int] cast is mandatory: '2200000' * 80 in PowerShell repeats the STRING, it does not multiply
        $target = [int][math]::Floor(([double]$cpuMax) * $MaxCpuPercent / 100)
        if ($cpuMin -match '^\d+$' -and $target -lt [int]$cpuMin) { $target = [int]$cpuMin }

        # the kernel prints this list SPACE separated ("300000 740000 ..."), not one
        # per line - splitting on newlines only left one unparsable blob behind
        $avail = @((Invoke-PhoneSU ('cat {0}/scaling_available_frequencies 2>/dev/null' -f $p)) -split '\s+' | Where-Object { $_ })
        $best = 0
        $lowest = 0
        foreach ($a in $avail) {
            $n = 0
            if (-not [int]::TryParse($a.Trim(), [ref]$n)) { continue }
            if ($lowest -eq 0 -or $n -lt $lowest) { $lowest = $n }
            if ($n -le $target -and $n -gt $best) { $best = $n }
        }
        if ($best -eq 0 -and $lowest -gt 0) { $best = $lowest }   # cap below the table -> slowest step
        if ($best -gt 0) { $target = $best }
        # empty table (some MTK kernels hide it) -> keep the computed value; the
        # read-back below says honestly whether the kernel accepted it

        $now = ''
        if ($ppm) {
            $null = Invoke-PhoneSU ('echo "{0} {1}" > /proc/ppm/policy/hard_userlimit_max_cpu_freq' -f $cluster, $target)
            Start-Sleep -Milliseconds 600
            $now = (Invoke-PhoneSU ('cat {0}/scaling_max_freq 2>/dev/null' -f $p)).Trim()
            if ($now -eq [string]$target) { Add-State ('ppm|{0}|{1}' -f $cluster, $cpuMax) }
        }
        if ($now -ne [string]$target) {
            $null = Invoke-PhoneSU ('echo {0} > {1}/scaling_max_freq' -f $target, $p)
            $now = (Invoke-PhoneSU ('cat {0}/scaling_max_freq 2>/dev/null' -f $p)).Trim()
        }

        if ($now -eq $cpuMax) {
            Write-Warn ('{0}: {1} kHz unchanged - the kernel refused the new limit' -f $name, $now)
        }
        else {
            Write-Host ('  {0}: {1} -> {2} kHz' -f $name, $cpuMax, $now)
        }
        Add-State ('cpu|{0}|{1}' -f $p, $cpuMax)
    }
    $null = Invoke-PhoneSU 'setprop persist.vendor.mtklog.log2sd.disabled 1'
    Write-Ok 'frequencies capped (reset on reboot - the autostart re-applies them)'
}

function Apply-Fixes {
    # 1. space and cache
    Write-Step 'Space and cache'
    $null = Invoke-PhoneShell 'pm trim-caches 8G'
    # df lists every bind mount below /data (user/0, local/tmp, mirror/...) - take
    # the row whose mountpoint is exactly /data, else the first data row
    $dfLines = Split-Out (Invoke-PhoneShell 'df -h /data')
    $dfLast = ($dfLines | Where-Object { $_ -match '\s/data$' } | Select-Object -First 1)
    if (-not $dfLast) { $dfLast = ($dfLines | Select-Object -Skip 1 -First 1) }
    if ($dfLast) {
        $dfLast = $dfLast.Trim()
        Write-Info $dfLast
        if ($dfLast -match '(\d+)%' -and [int]$Matches[1] -ge 90) {
            Write-Warn 'More than 90% of /data is used - clean up photos/videos, that alone causes failures.'
        }
    }

    # 2. MTK logger
    Write-Step 'MTK logger (writes logs to disk and loads the system)'
    $disabled = Split-Out (Invoke-PhoneShell 'pm list packages -d')
    $hasLogger = (Invoke-PhoneShell 'pm path com.mediatek.mtklogger') -match 'package:'
    if ($hasLogger) {
        if ($disabled -contains 'package:com.mediatek.mtklogger') {
            Write-Info 'already disabled'
        }
        else {
            $out = Invoke-PhoneShell 'pm disable-user --user 0 com.mediatek.mtklogger'
            if ($out -match 'disabled') { Write-Ok 'com.mediatek.mtklogger disabled'; Add-State 'pkg|com.mediatek.mtklogger' }
            else { Write-Warn ('could not disable: ' + ($out -replace "`r?`n", ' | ')) }
        }
    }
    else { Write-Info 'package not installed - nothing to disable' }

    # 2b. third-party apps that crash over and over (they can take the shell down)
    Write-Step 'Repeated app crashes'
    if ($script:Crashers.Count -eq 0) {
        Write-Info 'no crashes found in the log'
    }
    else {
        $third = @(Split-Out (Invoke-PhoneShell 'pm list packages -3'))
        $disabledNow = @(Split-Out (Invoke-PhoneShell 'pm list packages -d'))
        $did = $false
        foreach ($e in ($script:Crashers.GetEnumerator() | Sort-Object -Property Value -Descending)) {
            $pkg = $e.Key
            $cnt = $e.Value
            if ($cnt -lt 3) { continue }
            if ($pkg -match '^(system_server|android|com\.android\.systemui)$') {
                Write-Warn ("{0} crashed {1} times - that is a system process, read the report, it cannot be disabled." -f $pkg, $cnt)
                continue
            }
            if ($third -notcontains ('package:' + $pkg)) {
                Write-Info ("{0} crashed {1} times but is a system package - not disabling automatically, see the report." -f $pkg, $cnt)
                continue
            }
            if ($disabledNow -contains ('package:' + $pkg)) { Write-Info ("{0} already disabled" -f $pkg); continue }
            $out = Invoke-PhoneShell ('pm disable-user --user 0 ' + $pkg)
            if ($out -match 'disabled') {
                Write-Ok ("disabled crashing {0} ({1} crashes) - re-enable with -Revert" -f $pkg, $cnt)
                Add-State ('pkg|' + $pkg)
                $did = $true
            }
            else {
                Write-Warn ('could not disable: ' + $pkg + ' -> ' + ($out -replace "`r?`n", ' | '))
            }
        }
        if (-not $did) { Write-Info 'no auto-disable was needed' }
    }

    # 3. RAM Plus / auto-restart
    Write-Step 'Virtual memory (RAM Plus) and auto-restart'
    $foundKey = $false
    foreach ($ns in @('system', 'secure', 'global')) {
        foreach ($line in Split-Out (Invoke-PhoneShell ('settings list ' + $ns))) {
            if ($line -notmatch '(?i)^(?:[^=]*\.)?(?:ram_?plus|ram_?guard|memory_?guard|virtual_?ram|auto_?restart|restart_?when_?hung)[^=]*=') { continue }
            $kv = $line -split '=', 2
            $key = $kv[0].Trim()
            $val = $kv[1]
            if ($val -eq '0') { Write-Info ("{0} {1} - already off" -f $ns, $key); continue }
            $null = Invoke-PhoneShell ('settings put {0} {1} 0' -f $ns, $key)
            $now = (Invoke-PhoneShell ('settings get {0} {1}' -f $ns, $key)).Trim()
            Write-Host ('  {0} {1}: {2} -> {3}' -f $ns, $key, $val, $now)
            Add-State ('set|{0}|{1}|{2}' -f $ns, $key, $val)
            $foundKey = $true
        }
    }
    if (-not $foundKey) {
        Write-Info 'no RAM Plus/auto-restart keys found - check by hand:'
        Write-Info 'Settings -> Battery -> Memory (RAM Plus) -> off.'
    }

    # 4. root part
    if (-not $global:PHONE_ROOT) {
        Write-Warn 'Without root: the CPU frequency cap and the boot autostart are unavailable.'
        return
    }

    Set-CpuCap
}

$script:FixSh = @'
#!/system/bin/sh
# flyme-reboot-fix.sh - prevention of spontaneous reboots on the FlymeOS port
# SM-A226B / MediaTek MT6833. Installed to /data/adb/service.d (+ init-rc in /system)
# and run at every boot.
LOG=/data/local/tmp/flyme-fix.log
echo "==== $(date) ====" >> $LOG

# 1) Cap the max CPU frequency: less heat -> fewer watchdog/thermal resets.
# A plain write to scaling_max_freq is reverted by mtkpower/thermal within a
# second, so the MTK PPM "hard user limit" is used when the kernel has it.
PPM=/proc/ppm/policy/hard_userlimit_max_cpu_freq
idx=-1
for p in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -e "$p" ] || continue
    idx=$(( idx + 1 ))
    max=$(cat "$p/cpuinfo_max_freq" 2>/dev/null)
    [ -n "$max" ] || continue
    target=$(( max * __PCT__ / 100 ))
    min=$(cat "$p/scaling_min_freq" 2>/dev/null)
    [ -n "$min" ] && [ "$target" -lt "$min" ] && target=$min
    best=0
    low=0
    for f in $(cat "$p/scaling_available_frequencies" 2>/dev/null); do
        [ "$low" = "0" ] && low=$f
        [ "$f" -lt "$low" ] && low=$f
        [ "$f" -le "$target" ] && [ "$f" -gt "$best" ] && best=$f
    done
    [ "$best" = "0" ] && best=$low
    [ "$best" = "0" ] && best=$target
    if [ -w "$PPM" ]; then
        echo "$idx $best" > "$PPM" 2>/dev/null
        sleep 1
    fi
    cur=$(cat "$p/scaling_max_freq" 2>/dev/null)
    if [ "$cur" != "$best" ]; then
        echo "$best" > "$p/scaling_max_freq" 2>/dev/null
        cur=$(cat "$p/scaling_max_freq" 2>/dev/null)
    fi
    echo "cpu ${p##*/}: max=$max cap=$cur" >> $LOG
done

# 2) Stop MediaTek from writing logs to disk (if that switch exists).
setprop persist.vendor.mtklog.log2sd.disabled 1

# 3) Wait for a full boot - only then touch pm/settings.
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 60 ]; do
    sleep 5
    i=$(( i + 1 ))
done

# 4) Disable the MTK logger if the package is installed.
if pm path com.mediatek.mtklogger > /dev/null 2>&1; then
    pm disable-user --user 0 com.mediatek.mtklogger >> $LOG 2>&1
    echo "mtklogger: $(pm list packages -d | grep mtklogger)" >> $LOG
fi

# 5) Turn off RAM Plus / auto-restart if such keys exist.
for ns in system secure global; do
    for k in $(settings list $ns 2>/dev/null | grep -iE '^(.*\.)?(ram_?plus|ram_?guard|memory_?guard|virtual_?ram|auto_?restart|restart_?when_?hung)' | cut -d= -f1); do
        settings put $ns "$k" 0 >> $LOG 2>&1
        echo "settings $ns $k -> 0" >> $LOG
    done
done

# 6) Do not let /data fill up with cache.
pm trim-caches 4G >> $LOG 2>&1
df /data | tail -1 >> $LOG
echo "==== done ====" >> $LOG
'@

function Push-FixScript {
    Write-Step 'Autostart after reboot'
    if (-not (Ensure-Root)) { Write-Warn 'No root - autostart unavailable.'; return }

    $sh = $script:FixSh -replace '__PCT__', ([string]$MaxCpuPercent)
    $local = Join-Path ([IO.Path]::GetTempPath()) 'flyme-reboot-fix.sh'
    $enc = New-Object System.Text.UTF8Encoding($false)   # no BOM and no CRLF - otherwise sh will not run
    [System.IO.File]::WriteAllText($local, ($sh -replace "`r`n", "`n"), $enc)

    $push = Push-File $local '/data/local/tmp/flyme-reboot-fix.sh'
    if ($push -notmatch '(?i)pushed') { Write-Warn ('push failed: ' + $push); return }

    # run it right now so the cap is active immediately
    $null = Invoke-PhoneSU 'chmod 0755 /data/local/tmp/flyme-reboot-fix.sh'
    $null = Invoke-PhoneSU 'sh /data/local/tmp/flyme-reboot-fix.sh'
    $log = Split-Out (Invoke-PhoneShell 'tail -20 /data/local/tmp/flyme-fix.log 2>/dev/null')
    foreach ($l in $log) { Write-Info $l.Trim() }

    $kind = Find-RootKind

    # Magisk/KernelSU: /data/adb/service.d runs at boot. Without a root manager
    # (fresh /data) /data/adb does not exist at all - then the script lives in
    # /data/local/tmp and our own init-rc starts it.
    $dest = '/data/adb/service.d/flyme-reboot-fix.sh'
    $copied = Invoke-PhoneSU 'mkdir -p /data/adb/service.d && cp /data/local/tmp/flyme-reboot-fix.sh /data/adb/service.d/flyme-reboot-fix.sh && chmod 0755 /data/adb/service.d/flyme-reboot-fix.sh && echo COPIED'
    if ($copied -match 'COPIED') {
        Write-Ok ($dest + ' installed')
        if ($kind -match 'M') { Write-Ok 'service.d will run automatically (Magisk)' }
    }
    else {
        $dest = '/data/local/tmp/flyme-reboot-fix.sh'
        if ($kind -match 'M') { Write-Warn 'could not write /data/adb/service.d - using /data/local/tmp' }
        else { Write-Info 'service.d is not available (no Magisk) - using /data/local/tmp' }
    }

    if ($kind -match 'M') { return }

    # No Magisk: nothing else starts the script, so install our own init-rc.
    $rc = (@(
        ('service flyme-reboot-fix /system/bin/sh ' + $dest)
        '    class late_start'
        '    user root'
        '    group root'
        '    disabled'
        '    oneshot'
        ''
        'on property:sys.boot_completed=1'
        '    start flyme-reboot-fix'
        ''
    ) -join "`n")
    $rcLocal = Join-Path ([IO.Path]::GetTempPath()) 'flyme-reboot-fix.rc'
    $enc = New-Object System.Text.UTF8Encoding($false)   # no BOM, LF only - init rc must be clean
    [System.IO.File]::WriteAllText($rcLocal, $rc, $enc)
    $null = Push-File $rcLocal '/data/local/tmp/flyme-reboot-fix.rc'
    $null = Invoke-PhoneSU 'mount -o rw,remount /'
    $rcOut = Invoke-PhoneSU 'cp /data/local/tmp/flyme-reboot-fix.rc /system/etc/init/flyme-reboot-fix.rc && chmod 0644 /system/etc/init/flyme-reboot-fix.rc && restorecon /system/etc/init/flyme-reboot-fix.rc && echo RC_OK'
    if ($rcOut -match 'RC_OK') {
        Write-Ok 'init-rc installed: /system/etc/init/flyme-reboot-fix.rc'
        Write-Info ('Init runs ' + $dest + ' at sys.boot_completed=1.')
    }
    else {
        Write-Warn '/system is not writable - autostart not installed.'
        Write-Info ('The script is at ' + $dest + ' - run it manually after every boot.')
    }
}

# ----------------------------------------------------------------- embedded JAR fixes

function Get-KnownSha1 {
    # sha1 of the JARs this script manages (verified against the device 2026-11-24)
    return @{
        ServicesPatched  = '48cc97bb8731420e776ca23030df305a9e326fbc'
        ServicesOriginal = 'ea96aa4a47aaa04cadbf44581242695a7f01324c'
        WifiPatched      = '846965f3fe8e16fdf17719783bb7812974e218e2'
        WifiOriginal     = 'faf3af5e0e848fa3c6abdb94476bc7fa50047082'
    }
}

function Get-LocalSha1 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return (Get-FileHash -Algorithm SHA1 -LiteralPath $Path).Hash.ToLower()
}

function Get-PhoneSha1 {
    param([string]$Path, [switch]$InitNs)
    $cmd = 'sha1sum ' + $Path
    if ($InitNs) { $cmd = 'nsenter -t 1 -m -- sha1sum ' + $Path }
    $out = Invoke-PhoneSU ($cmd + ' 2>/dev/null')
    if ($out -match '([0-9a-fA-F]{40})') { return $Matches[1].ToLower() }
    return ''
}

function Write-TempSh {
    param([string]$Name, [string]$Content)
    $p = Join-Path ([IO.Path]::GetTempPath()) $Name
    $enc = New-Object System.Text.UTF8Encoding($false)   # no BOM, LF only
    [System.IO.File]::WriteAllText($p, ($Content -replace "`r`n", "`n"), $enc)
    return $p
}

# --- one-shot: bind-mount into every namespace that can host system_server -------------
$script:MountWifiSh = @'
#!/system/bin/sh
# mount-service-wifi.sh - bind-mount the patched service-wifi.jar into every
# namespace that can host system_server (they do NOT all share init's mount ns).
# The comm of zygote is "main" (argv0 = app_process), so we also match cmdline.
JAR=/data/local/tmp/service-wifi.jar
DST=/apex/com.android.wifi/javalib/service-wifi.jar
TARGETED=0
for p in $(ls /proc | grep -E '^[0-9]+$'); do
  cmd=$(cat /proc/$p/cmdline 2>/dev/null | tr '\0' ' ')
  n=$(cat /proc/$p/comm 2>/dev/null)
  hit=0
  case "$n" in init|system_server|webview_zygote) hit=1 ;; esac
  case "$cmd" in *app_process*) hit=1 ;; esac
  [ "$hit" = "1" ] || continue
  if nsenter -t $p -m -- mount --bind $JAR $DST 2>/dev/null; then
    s=$(nsenter -t $p -m -- sha1sum $DST | cut -c1-12)
    echo "OK   $n pid=$p sha1=$s"
    TARGETED=1
  else
    echo "FAIL $n pid=$p"
  fi
done
if [ "$TARGETED" != "1" ]; then echo "NOT MOUNTED in any namespace!"; exit 1; fi
echo "--- init ns check ---"
nsenter -t 1 -m -- sha1sum $DST
'@

# --- boot time: wait for the wifi APEX, mount before zygote, repeat after zygote -------
$script:WifiFixSh = @'
#!/system/bin/sh
# wifi-fix.sh - make sure the patched service-wifi.jar is in place BEFORE
# system_server loads it. The wifi APEX appears ~19 s after boot (apexd) and
# zygote starts at ~24.6 s, so we poll for it and re-mount once the framework
# is up, because zygote/system_server may unshare their own mount namespace.
LOG=/data/local/tmp/flyme-fix.log
JAR=/data/local/tmp/service-wifi.jar
DST=/apex/com.android.wifi/javalib/service-wifi.jar
WANT=846965f3fe8e16fdf17719783bb7812974e218e2

echo "==== $(date) wifi-fix ====" >> $LOG
if [ ! -f "$JAR" ]; then
    echo "wifi-fix: patched jar missing at $JAR" >> $LOG
    exit 1
fi

mount_all() {
    for p in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        cmd=$(cat /proc/$p/cmdline 2>/dev/null | tr '\0' ' ')
        n=$(cat /proc/$p/comm 2>/dev/null)
        hit=0
        case "$n" in init|system_server|webview_zygote) hit=1 ;; esac
        case "$cmd" in *app_process*) hit=1 ;; esac
        [ "$hit" = "1" ] || continue
        nsenter -t $p -m -- mount --bind $JAR $DST 2>/dev/null
    done
}

# 1) wait for the wifi APEX (apexd mounts it ~19 s after init starts)
i=0
while [ ! -f "$DST" ] && [ $i -lt 120 ]; do
    sleep 1
    i=$(( i + 1 ))
done
if [ ! -f "$DST" ]; then
    echo "wifi-fix: wifi APEX never appeared" >> $LOG
    exit 1
fi

# 2) mount right away - this has to happen before zygote starts
mount_all
echo "wifi-fix: after apex, init ns sha1=$(nsenter -t 1 -m -- sha1sum $DST 2>/dev/null | cut -c1-40)" >> $LOG

# 3) zygote/system_server start later and may get their own mount ns,
#    so mount once more when the framework reports it is up
i=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 75 ]; do
    sleep 1
    i=$(( i + 1 ))
done
mount_all

# 4) this port sometimes never finishes booting on its own: system_server dies
#    and init does not restart zygote, so the phone sits on the FlymeOS splash
#    until somebody pushes it by hand (that is what -Recover does).
#    Do exactly that here, but only when system_server is really gone and only
#    twice - a healthy or just-slow boot is never touched.
kick=0
while [ "$(getprop sys.boot_completed)" != "1" ] && [ $kick -lt 2 ]; do
    kick=$(( kick + 1 ))
    if [ -n "$(pidof system_server)" ]; then
        echo "boot: system_server alive after ${i}s, still waiting" >> $LOG
    else
        echo "boot: system_server missing after ${i}s, kick #$kick" >> $LOG
        if [ "$(getprop init.svc.zygote)" = "running" ]; then
            setprop ctl.stop zygote
            sleep 3
        fi
        setprop ctl.start zygote
        if [ "$(getprop init.svc.zygote_secondary)" != "running" ]; then
            setprop ctl.start zygote_secondary
        fi
        echo "boot: zygote pushed" >> $LOG
    fi
    i=0
    while [ "$(getprop sys.boot_completed)" != "1" ] && [ $i -lt 60 ]; do
        sleep 1
        i=$(( i + 1 ))
    done
    mount_all
done

# 5) boot animation: if the framework is up, get the splash out of the way
if [ "$(getprop sys.boot_completed)" = "1" ]; then
    echo "boot: completed after ${i}s" >> $LOG
    if [ "$(getprop init.svc.bootanim)" = "running" ]; then
        setprop ctl.stop bootanim
        setprop service.bootanim.exit 1
        echo "boot: bootanim stopped" >> $LOG
    fi
else
    echo "boot: NOT completed - boot the phone from recovery, then run -Recover" >> $LOG
fi

s=$(nsenter -t 1 -m -- sha1sum $DST 2>/dev/null | cut -c1-40)
if [ "$s" = "$WANT" ]; then
    echo "wifi-fix: OK sha1=$s" >> $LOG
else
    echo "wifi-fix: NOT MOUNTED sha1=$s" >> $LOG
fi
echo "==== wifi-fix done ====" >> $LOG
exit 0
'@

function Install-ServicesJarFix {
    # LockSettingsService.ensureProfileKeystoreUnlocked -> nop x35 + return-void.
    # That NPE/assert used to take system_server down over and over.
    Write-Step 'Reboot fix: patched services.jar'
    if (-not (Ensure-Root)) { Write-Warn 'Root required - skipping.'; return $false }

    $known = Get-KnownSha1
    $now = Get-PhoneSha1 '/system/framework/services.jar'

    if ($now -eq $known.ServicesPatched) {
        Write-Ok 'services.jar is already patched (sha1 matches)'
        Add-State ('svcjar|' + $now)
        return $true
    }
    if (-not $now) {
        Write-Warn 'cannot read /system/framework/services.jar - skipping.'
        return $false
    }
    if ($now -ne $known.ServicesOriginal) {
        Write-Warn ('unexpected services.jar sha1: ' + $now)
        Write-Info 'Not a build this script knows - re-patch it by hand with scripts\dex-patch.ps1.'
        return $false
    }

    $local = Join-Path (Get-ReportsDir) 'services.jar.bak.patched'
    if (-not (Test-Path -LiteralPath $local)) {
        $orig = Join-Path (Get-ReportsDir) 'services.jar.bak'
        $dexPatch = Join-Path (Get-ProjectRoot) 'scripts\dex-patch.ps1'
        if ((Test-Path -LiteralPath $orig) -and (Test-Path -LiteralPath $dexPatch)) {
            Write-Info 'patched jar missing locally - running scripts\dex-patch.ps1'
            try { & $dexPatch -JarPath $orig -OutPath $local -MethodNames @('ensureProfileKeystoreUnlocked') -Apply | Out-Null }
            catch { Write-Warn ('dex-patch.ps1 failed: ' + $_.Exception.Message) }
        }
    }
    if (-not (Test-Path -LiteralPath $local)) {
        Write-Bad ('missing ' + $local)
        Write-Info 'Rebuild it: powershell -File scripts\dex-patch.ps1 -JarPath reports\services.jar.bak -Apply'
        return $false
    }

    $lsha = Get-LocalSha1 $local
    if ($lsha -ne $known.ServicesPatched) {
        Write-Warn ('local patched jar sha1 ' + $lsha + ' does not match the expected ' + $known.ServicesPatched)
    }

    $null = Invoke-PhoneSU 'mount -o rw,remount /'
    $null = Push-File $local '/data/local/tmp/services.jar'
    $out = Invoke-PhoneSU 'cp /data/local/tmp/services.jar /system/framework/services.jar && chmod 0644 /system/framework/services.jar && restorecon /system/framework/services.jar && echo JAR_OK'
    if ($out -notmatch 'JAR_OK') {
        Write-Bad 'could not write /system/framework/services.jar (is /system mounted rw?)'
        return $false
    }

    # stale odex/vdex would be preferred over the jar we just wrote - park them as .bak
    $null = Invoke-PhoneSU 'cd /system/framework/oat/arm64; for f in services.odex services.vdex services.art; do [ -e $f ] || continue; [ -e $f.bak ] || mv $f $f.bak; done; echo ODEX_OK'

    $after = Get-PhoneSha1 '/system/framework/services.jar'
    if ($after -eq $known.ServicesPatched) {
        Write-Ok 'services.jar patched and odex/vdex parked as .bak'
        Add-State ('svcjar|' + $after)
        return $true
    }
    Write-Bad ('services.jar sha1 after the patch: ' + $after)
    return $false
}

function Install-WifiFix {
    # Bind-mount the patched service-wifi.jar now + make init do it again on every boot.
    Write-Step 'Wi-Fi fix: patched service-wifi.jar (kills the system_server NPE)'
    if (-not (Ensure-Root)) { Write-Warn 'Root required - skipping.'; return $false }

    $known = Get-KnownSha1
    $local = Join-Path (Get-ReportsDir) 'service-wifi.jar.patched'
    if (-not (Test-Path -LiteralPath $local)) {
        Write-Bad ('missing ' + $local)
        Write-Info 'Rebuild it: powershell -File scripts\dex-patch.ps1 -JarPath reports\service-wifi.jar.bak -ClassDescriptor "Lcom/android/server/wifi/MacAddressUtil;" -MethodNames obtainMacRandHashFunction,obtainMacRandHashFunctionForSap -Apply'
        return $false
    }
    $lsha = Get-LocalSha1 $local
    if ($lsha -ne $known.WifiPatched) {
        Write-Warn ('local jar sha1 ' + $lsha + ' does not match the expected ' + $known.WifiPatched)
    }

    # 1) deliver the patched jar
    $null = Push-File $local '/data/local/tmp/service-wifi.jar'
    $null = Invoke-PhoneSU 'chmod 0666 /data/local/tmp/service-wifi.jar'
    $dsha = Get-PhoneSha1 '/data/local/tmp/service-wifi.jar'
    if ($dsha -ne $known.WifiPatched) {
        Write-Bad ('pushed jar sha1 on the phone: ' + $dsha)
        return $false
    }
    Write-Ok 'patched service-wifi.jar pushed'

    # 2) deliver both mount scripts
    $mountLocal = Write-TempSh 'mount-service-wifi.sh' $script:MountWifiSh
    $bootLocal = Write-TempSh 'wifi-fix.sh' $script:WifiFixSh
    $null = Push-File $mountLocal '/data/local/tmp/mount-service-wifi.sh'
    $null = Push-File $bootLocal '/data/local/tmp/wifi-fix.sh'
    $null = Invoke-PhoneSU 'chmod 0755 /data/local/tmp/mount-service-wifi.sh /data/local/tmp/wifi-fix.sh'

    # 3) mount right now
    $out = Invoke-PhoneSU 'sh /data/local/tmp/mount-service-wifi.sh'
    foreach ($l in (Split-Out $out)) { Write-Info $l.Trim() }
    $now = Get-PhoneSha1 '/apex/com.android.wifi/javalib/service-wifi.jar' -InitNs
    if ($now -ne $known.WifiPatched) {
        Write-Bad ('not mounted in init ns (sha1 ' + $now + ')')
        return $false
    }
    Write-Ok 'patched jar is live in the init mount namespace'
    Add-State ('wififix|' + $now)

    # 4) persistence: /data/adb/flyme/wifi-fix.sh + an init-rc that starts it early
    $null = Invoke-PhoneSU 'mkdir -p /data/adb/flyme && cp /data/local/tmp/wifi-fix.sh /data/adb/flyme/wifi-fix.sh && chmod 0755 /data/adb/flyme/wifi-fix.sh && echo SH_OK'
    $rc = (@(
        'service flyme-wifi-fix /system/bin/sh /data/adb/flyme/wifi-fix.sh'
        '    class core'
        '    user root'
        '    group root'
        '    disabled'
        '    oneshot'
        ''
        'on post-fs-data'
        '    start flyme-wifi-fix'
        ''
        'on property:sys.boot_completed=1'
        '    start flyme-wifi-fix'
        ''
    ) -join "`n")
    $rcLocal = Write-TempSh 'flyme-wifi-fix.rc' $rc
    $null = Push-File $rcLocal '/data/local/tmp/flyme-wifi-fix.rc'
    $null = Invoke-PhoneSU 'mount -o rw,remount /'
    $rcOut = Invoke-PhoneSU 'cp /data/local/tmp/flyme-wifi-fix.rc /system/etc/init/flyme-wifi-fix.rc && chmod 0644 /system/etc/init/flyme-wifi-fix.rc && restorecon /system/etc/init/flyme-wifi-fix.rc && echo RC_OK'
    if ($rcOut -match 'RC_OK') {
        Write-Ok 'init-rc installed: /system/etc/init/flyme-wifi-fix.rc'
        Write-Info 'Init mounts the jar on every boot, before zygote starts (~19 s vs ~24.6 s).'
        return $true
    }
    Write-Warn '/system is not writable - the fix works until the next reboot only.'
    Write-Info 'After a reboot run -WifiFix (or -Recover) again.'
    return $false
}

# ----------------------------------------------------------------- boot hang recovery

function Recover-BootHang {
    Write-Step 'Recovering from a boot hang (stuck on the FlymeOS splash)'
    $null = Ensure-Root

    $bc = Get-PhoneProp 'sys.boot_completed'
    $zg = Get-PhoneProp 'init.svc.zygote'
    $zg2 = Get-PhoneProp 'init.svc.zygote_secondary'
    $ba = Get-PhoneProp 'init.svc.bootanim'
    $ss = (Invoke-PhoneShell 'pidof system_server').Trim()
    Write-Info ('sys.boot_completed  = ' + $(if ($bc) { $bc } else { '(empty)' }))
    Write-Info ('init.svc.zygote     = ' + $zg)
    Write-Info ('init.svc.zygote2    = ' + $zg2)
    Write-Info ('init.svc.bootanim   = ' + $ba)
    Write-Info ('system_server pid   = ' + $(if ($ss) { $ss } else { '(none)' }))

    # 1) make sure the Wi-Fi patch is in place before anything restarts
    $null = Install-WifiFix

    # 2) bring the framework back
    if (-not $ss) {
        Write-Step 'Starting the framework'
        if ($zg -ne 'running') {
            Write-Info 'setprop ctl.start zygote'
            $null = Invoke-PhoneSU 'setprop ctl.start zygote'
        }
        else {
            Write-Info 'zygote says "running" but has no system_server - restarting it'
            $null = Invoke-PhoneSU 'setprop ctl.stop zygote'
            Start-Sleep -Seconds 3
            $null = Invoke-PhoneSU 'setprop ctl.start zygote'
        }
        for ($i = 1; $i -le 30; $i++) {
            Start-Sleep -Seconds 2
            $ss = (Invoke-PhoneShell 'pidof system_server').Trim()
            if ($ss) { break }
        }
        if ($ss) { Write-Ok ('system_server is up (pid ' + $ss + ')') }
        else { Write-Bad 'system_server is still missing after 60 s.' }
    }

    if ($ss -and (Get-PhoneProp 'init.svc.zygote_secondary') -ne 'running') {
        $null = Invoke-PhoneSU 'setprop ctl.start zygote_secondary'
        Write-Info 'started zygote_secondary (32-bit)'
    }

    # 3) wait for the boot to actually finish
    $done = $false
    if ((Get-PhoneProp 'sys.boot_completed') -eq '1') { $done = $true }
    else {
        Write-Step 'Waiting for sys.boot_completed=1 (up to 90 s)'
        for ($i = 1; $i -le 45; $i++) {
            Start-Sleep -Seconds 2
            if ((Get-PhoneProp 'sys.boot_completed') -eq '1') { $done = $true; break }
        }
    }

    # 4) close the stuck boot animation
    if ((Get-PhoneProp 'init.svc.bootanim') -eq 'running') {
        if ($done) {
            Write-Step 'Closing the stuck boot animation'
        }
        else {
            Write-Warn 'The framework did not report boot complete - closing the animation anyway.'
        }
        $null = Invoke-PhoneSU 'setprop ctl.stop bootanim'
        $null = Invoke-PhoneSU 'setprop service.bootanim.exit 1'
        Start-Sleep -Seconds 2
    }

    # 5) result
    Write-Step 'Result'
    $ss = (Invoke-PhoneShell 'pidof system_server').Trim()
    $bc = Get-PhoneProp 'sys.boot_completed'
    $ba = Get-PhoneProp 'init.svc.bootanim'
    $wifiSha = Get-PhoneSha1 '/apex/com.android.wifi/javalib/service-wifi.jar' -InitNs
    $ok = $true
    if ($ss) { Write-Ok ('system_server running (pid ' + $ss + ')') } else { Write-Bad 'system_server still missing'; $ok = $false }
    if ($bc -eq '1') { Write-Ok 'sys.boot_completed = 1' } else { Write-Bad ('sys.boot_completed = ' + $(if ($bc) { $bc } else { '(empty)' })); $ok = $false }
    if ($ba -eq 'running') { Write-Warn 'bootanim is still running' } else { Write-Ok 'bootanim stopped' }
    $known = Get-KnownSha1
    if ($wifiSha -eq $known.WifiPatched) { Write-Ok 'patched service-wifi.jar is mounted' }
    else { Write-Warn ('service-wifi.jar sha1: ' + $wifiSha) }

    # 6) screenshot so you can see what the screen looks like now
    try {
        $null = Invoke-PhoneShell 'screencap -p /sdcard/flyme-recover.png'
        $shot = Join-Path (Get-ReportsDir) ('flyme-recover-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.png')
        $null = Invoke-Adb @('pull', '/sdcard/flyme-recover.png', $shot)
        if (Test-Path -LiteralPath $shot) { Write-Ok ('screenshot: ' + $shot) }
    }
    catch { Write-Info 'no screenshot (needs a working surfaceflinger)' }

    if ($ok) {
        Write-Ok 'Recovery finished - the phone should be on the home screen.'
        Write-Info 'The Wi-Fi fix is installed permanently, so the hang should not come back.'
    }
    else {
        Write-Warn 'Partial recovery. Re-run -Recover; if it still fails, flash the ROM again.'
    }
    return $ok
}

# ----------------------------------------------------------------- start pack

function Get-FdroidApkUrl {
    param([string]$Pkg)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $r = Invoke-WebRequest -Uri ('https://f-droid.org/api/v1/packages/' + $Pkg) -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
        $obj = $r.Content | ConvertFrom-Json
        if ($obj.suggestedVersionCode) {
            return ('https://f-droid.org/repo/' + $Pkg + '_' + $obj.suggestedVersionCode + '.apk')
        }
    }
    catch { Write-Info ('F-Droid API failed for ' + $Pkg + ': ' + $_.Exception.Message) }
    return $null
}

function Get-WebFile {
    param([string]$Url, [string]$Out)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Url -OutFile $Out -UseBasicParsing -TimeoutSec 900 -ErrorAction Stop | Out-Null
        return (Test-Path -LiteralPath $Out)
    }
    catch { return $false }
}

function Install-StartPack {
    Write-Step 'Start pack: F-Droid, Fennec, Open Camera, Fossify Gallery'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) 'flyme-startpack'
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null

    $installed = @(Split-Out (Invoke-PhoneShell 'pm list packages'))

    $apps = @(
        @{ Name = 'F-Droid';        Pkg = 'org.fdroid.fdroid';          Url = 'https://f-droid.org/F-Droid.apk' },
        @{ Name = 'Fennec F-Droid'; Pkg = 'org.mozilla.fennec_fdroid';  Fdroid = $true },
        @{ Name = 'Open Camera';    Pkg = 'net.sourceforge.opencamera'; Fdroid = $true; Local = 'tools\opencamera.apk' },
        @{ Name = 'Fossify Gallery';Pkg = 'org.fossify.gallery';        Fdroid = $true }
    )

    foreach ($a in $apps) {
        Write-Host ''
        Write-Host ('  -- ' + $a.Name + ' (' + $a.Pkg + ')') -ForegroundColor White

        if ($installed -contains ('package:' + $a.Pkg)) {
            Write-Ok 'already installed - skipping'
            continue
        }

        $url = $a.Url
        if (-not $url -and $a.Fdroid) { $url = Get-FdroidApkUrl -Pkg $a.Pkg }
        if (-not $url) { Write-Warn 'no download URL - skipped'; continue }

        $apk = Join-Path $tmp ($a.Pkg + '.apk')
        if ($a.Local) {
            $localApk = Join-Path (Get-ProjectRoot) $a.Local
            if (Test-Path -LiteralPath $localApk) { $apk = $localApk; Write-Info ('using the local file: ' + $localApk) }
        }

        if (-not (Test-Path -LiteralPath $apk)) {
            Write-Info ('downloading ' + $url)
            if (-not (Get-WebFile -Url $url -Out $apk)) { Write-Warn 'download failed - skipped'; continue }
        }
        Write-Info ('size: {0:N0} bytes' -f (Get-Item -LiteralPath $apk).Length)

        $out = Install-Apk $apk
        if ($out -match '(?i)success') { Write-Ok ('installed: ' + $a.Name) }
        else { Write-Warn ('install failed: ' + ($out -replace "`r?`n", ' | ')) }
    }

    Write-Host ''
    $after = @(Split-Out (Invoke-PhoneShell 'pm list packages'))
    foreach ($a in $apps) {
        if ($after -contains ('package:' + $a.Pkg)) { Write-Ok ($a.Name + ' present') }
        else { Write-Warn ($a.Name + ' NOT present') }
    }
}

# ----------------------------------------------------------------- lock code (PIN)

function Show-PinVerdict {
    Write-Step 'Lock code (PIN/pattern): why it cannot be set'

    $evidence = New-Object 'System.Collections.Generic.List[string]'

    # 1) is the GateKeeper service registered at all?
    $svc = Split-Out (Invoke-PhoneShell 'service list')
    $gk = @($svc | Where-Object { $_ -match '(?i)gatekeeper' })
    $ks = @($svc | Where-Object { $_ -match '(?i)keystore' })
    $evidence.Add(('service list: gatekeeper entries = {0}, keystore entries = {1}' -f $gk.Count, $ks.Count))
    foreach ($g in $gk) { $evidence.Add(('   ' + $g.Trim())) }

    # 2) is the vendor GateKeeper HAL running?
    $gkSvc = Get-PhoneProp 'init.svc.vendor.gatekeeper-1-0'
    if (-not $gkSvc) {
        $raw = Invoke-PhoneShell 'getprop'
        foreach ($l in Split-Out $raw) { if ($l -match '(?i)gatekeeper') { $evidence.Add(('   ' + $l.Trim())) } }
    }
    else { $evidence.Add(('init.svc.vendor.gatekeeper-1-0 = ' + $gkSvc)) }

    # 3) is there a gatekeeper binary / TEE device node?
    $bin = Invoke-PhoneSU 'ls /vendor/bin/hw 2>/dev/null | grep -i gatekeeper'
    $evidence.Add(('vendor gatekeeper binaries: ' + $(if ($bin) { ($bin -replace "`r?`n", ', ') } else { '(none)' })))
    $tee = Invoke-PhoneSU 'ls -d /dev/tee* /dev/tzdev* 2>/dev/null'
    $evidence.Add(('TEE device nodes: ' + $(if ($tee) { ($tee -replace "`r?`n", ', ') } else { '(none)' })))

    # 4) what does the crash log say?
    $crash = Split-Out (Invoke-PhoneShell 'logcat -b crash -d -v time -t 300')
    $gkCrash = @($crash | Where-Object { $_ -match '(?i)gatekeeper|keystore|KeyStore2|TEE|keymaster' })
    $evidence.Add(('crash-log lines about gatekeeper/keystore: {0}' -f $gkCrash.Count))
    foreach ($l in ($gkCrash | Select-Object -First 12)) { $evidence.Add(('   ' + $l.Trim())) }

    $lsCrash = @($crash | Where-Object { $_ -match '(?i)LockSettingsService|setLockCredential|chooseLockPassword|GateKeeperResponse' })
    $evidence.Add(('crash-log lines about the lock settings: {0}' -f $lsCrash.Count))
    foreach ($l in ($lsCrash | Select-Object -First 8)) { $evidence.Add(('   ' + $l.Trim())) }

    Write-Host ''
    Write-Info 'Evidence collected:'
    foreach ($e in $evidence) { Write-Info ('  ' + $e) }

    Write-Host ''
    Write-Step 'Verdict'
    $broken = ($gk.Count -eq 0) -or ($gkSvc -and $gkSvc -ne 'running') -or ($gkCrash.Count -gt 0)
    if ($broken) {
        Write-Bad 'The TEE/GateKeeper stack is broken at VENDOR/FIRMWARE level.'
        Write-Info ''
        Write-Info 'What this means:'
        Write-Info '  Android stores a lock code through the GateKeeper HAL, which lives in the'
        Write-Info '  TEE. On this port that HAL does not come up, so Settings refuses with'
        Write-Info '  "Can not set code" / "Try again".'
        Write-Info ''
        Write-Info 'Why this script does NOT patch it away:'
        Write-Info '  Faking a null IGateKeeperService would let you TYPE a code, but the same'
        Write-Info '  code would fail verification at unlock time - you would lock yourself out.'
        Write-Info '  That is a real risk of a permanent lockout, so it is not done here.'
        Write-Info ''
        Write-Info 'What you can actually do:'
        Write-Info '  * Use swipe / no lock, or a lock method that does not need GateKeeper.'
        Write-Info '  * Report to the port author: vendor blobs must provide GateKeeper for'
        Write-Info '    this vendor build - that is the only real fix.'
        Write-Info '  * Evidence above goes straight into the bug report.'
    }
    else {
        Write-Ok 'GateKeeper looks alive on this boot.'
        Write-Info 'If Settings still refuses the code, capture it right when it happens:'
        Write-Info '  powershell -ExecutionPolicy Bypass -File scripts\06-flyme-reboot.ps1 -Watch'
        Write-Info 'and send the resulting report together with the logcat lines above.'
    }
    return (-not $broken)
}

# ----------------------------------------------------------------- revert

function Revert-Fixes {
    Write-Step 'Reverting the changes'
    $null = Ensure-Root
    $stateOk = ($script:StateFile -and (Test-Path -LiteralPath $script:StateFile))
    if (-not $stateOk) {
        Write-Warn 'State (reports\flyme-fix-state.txt) not found - nothing recorded to revert.'
    }
    else {
        $cpu = @(); $ppmst = @(); $pkg = @(); $set = @(); $svcjar = ''; $wififix = ''
        foreach ($line in Get-Content -LiteralPath $script:StateFile) {
            $f = $line -split '\|'
            switch ($f[0]) {
                'cpu'     { $cpu += ,@($f[1], $f[2]) }
                'ppm'     { $ppmst += ,@($f[1], $f[2]) }
                'pkg'     { $pkg += $f[1] }
                'set'     { $set += ,@($f[1], $f[2], $f[3]) }
                'svcjar'  { $svcjar = $f[1] }
                'wififix' { $wififix = $f[1] }
            }
        }

        if ($ppmst.Count -gt 0 -and $global:PHONE_ROOT) {
            Write-Info 'Removing the MTK PPM hard limit'
            foreach ($c in $ppmst) {
                $null = Invoke-PhoneSU ('echo "{0} {1}" > /proc/ppm/policy/hard_userlimit_max_cpu_freq' -f $c[0], $c[1])
                Write-Host ('  cluster {0}: back to {1} kHz' -f $c[0], $c[1])
            }
        }

        if ($cpu.Count -gt 0) {
            Write-Info 'CPU frequencies back to max'
            if ($global:PHONE_ROOT) {
                foreach ($c in $cpu) {
                    $null = Invoke-PhoneSU ('echo {0} > {1}/scaling_max_freq' -f $c[1], $c[0])
                    $now = (Invoke-PhoneSU ('cat {0}/scaling_max_freq 2>/dev/null' -f $c[0])).Trim()
                    Write-Host ('  {0}: {1} kHz' -f ($c[0].Split('/')[-1]), $now)
                }
            }
            else { Write-Warn 'root needed to restore the frequencies' }
        }

        if ($pkg.Count -gt 0) {
            Write-Info 'Re-enabling the disabled packages'
            foreach ($p in $pkg) {
                $out = Invoke-PhoneShell ('pm enable ' + $p)
                if ($out -match 'enabled') { Write-Ok ('enabled: ' + $p) }
                else { Write-Warn ('could not enable: ' + $p + ' -> ' + ($out -replace "`r?`n", ' | ')) }
            }
        }

        if ($set.Count -gt 0) {
            Write-Info 'Restoring the settings'
            foreach ($s in $set) {
                $null = Invoke-PhoneShell ('settings put {0} {1} {2}' -f $s[0], $s[1], $s[2])
                Write-Host ('  {0} {1} -> {2}' -f $s[0], $s[1], $s[2])
            }
        }

        if ($wififix -and $global:PHONE_ROOT) {
            Write-Warn 'Removing the Wi-Fi fix - the boot hang WILL come back after a reboot.'
            $null = Invoke-PhoneSU 'rm -f /system/etc/init/flyme-wifi-fix.rc'
            $null = Invoke-PhoneSU 'rm -f /data/adb/flyme/wifi-fix.sh'
            $null = Invoke-PhoneSU 'nsenter -t 1 -m -- umount /apex/com.android.wifi/javalib/service-wifi.jar'
            Write-Info 'autostart removed; the bind-mount itself disappears on the next reboot'
        }

        if ($svcjar -and $global:PHONE_ROOT) {
            Write-Warn 'Restoring the original services.jar - the reboot loop may return.'
            $orig = Join-Path (Get-ReportsDir) 'services.jar.bak'
            if (Test-Path -LiteralPath $orig) {
                $null = Invoke-PhoneSU 'mount -o rw,remount /'
                $null = Push-File $orig '/data/local/tmp/services.jar'
                $null = Invoke-PhoneSU 'cp /data/local/tmp/services.jar /system/framework/services.jar && chmod 0644 /system/framework/services.jar && restorecon /system/framework/services.jar'
                $null = Invoke-PhoneSU 'cd /system/framework/oat/arm64; for f in services.odex services.vdex services.art; do [ -e $f.bak ] || continue; [ -e $f ] || mv $f.bak $f; done; echo ODEX_RESTORED'
                Write-Ok 'original services.jar restored (odex/vdex put back)'
            }
            else {
                Write-Warn ('missing ' + $orig + ' - services.jar left patched')
            }
        }

        if ($global:PHONE_ROOT) {
            $null = Invoke-PhoneSU 'rm -f /data/adb/service.d/flyme-reboot-fix.sh'
            $null = Invoke-PhoneSU 'rm -f /system/etc/init/flyme-reboot-fix.rc'
            $null = Invoke-PhoneSU 'rm -f /data/local/tmp/flyme-reboot-fix.sh /data/local/tmp/flyme-fix.log'
            $null = Invoke-PhoneSU 'rm -f /data/local/tmp/service-wifi.jar /data/local/tmp/mount-service-wifi.sh /data/local/tmp/wifi-fix.sh'
            Write-Info 'autostart (service.d + init-rc) removed'
        }
        else { Write-Warn 'No root - service.d cannot be removed.' }

        $archive = Join-Path (Get-ReportsDir) ('flyme-fix-state.restored-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
        Move-Item -LiteralPath $script:StateFile -Destination $archive -Force
        Write-Info ('state moved to: ' + $archive)
    }

    # even without state, remove what might have been left behind
    if ($global:PHONE_ROOT) {
        $null = Invoke-PhoneSU 'rm -f /data/adb/service.d/flyme-reboot-fix.sh /system/etc/init/flyme-reboot-fix.rc /system/etc/init/flyme-wifi-fix.rc /data/local/tmp/flyme-reboot-fix.sh /data/adb/flyme/wifi-fix.sh'
    }
}

# ----------------------------------------------------------------- monitoring

function Watch-PhoneLog {
    param([int]$Seconds)

    Write-Step ("Monitoring logcat for {0} seconds" -f $Seconds)
    Write-Info 'Catching process crashes and reboot signs in real time...'
    Write-Info 'You can now repeat by hand whatever makes the phone reboot.'

    $job = Start-Job -ScriptBlock {
        param($a, $s)
        & $a -s $s logcat -v time 2>&1
    } -ArgumentList $global:PHONE_ADB, $global:PHONE_SERIAL

    $null = Wait-Job -Job $job -Timeout $Seconds
    $all = @(Receive-Job -Job $job)
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    $pat = '(?i)fatal exception|beginning of crash|androidruntime|panic|watchdog|anr in|lowmemorykiller|force finishing|tombstoned|system_server.*(died|crash)|reboot|thermal'
    $hits = @($all | Where-Object { "$_" -match $pat })

    if ($hits.Count -eq 0) {
        Write-Ok ('Nothing suspicious in {0} seconds. If the reboot was not right now - run -Diagnose right after it.' -f $Seconds)
        return
    }

    Write-Warn ('Caught {0} lines (last 40):' -f $hits.Count)
    $dir = Get-ReportsDir
    $path = Join-Path $dir ('flyme-watch-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.txt')
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllLines($path, @($hits | ForEach-Object { "$_" }), $enc)
    foreach ($h in ($hits | Select-Object -Last 40)) { Write-Host ('  ' + "$h") -ForegroundColor Yellow }
    Write-Info ('full log: ' + $path)
}

# ----------------------------------------------------------------- auto mode (ADB)

function Start-AutoLoop {
    param([string]$PhoneAddress, [int]$IntervalSeconds)

    Write-Step 'Auto ADB mode: keeping the link and re-applying the fixes after every reboot'
    Write-Info 'Stop: Ctrl+C'
    $saved = Get-SavedPhoneAddress
    if ($saved) { Write-Info ('saved Wi-Fi address: ' + $saved) }
    Write-Info ('connection check: every {0} s' -f $IntervalSeconds)

    $lastBootId = ''
    $lastUptime = -1
    $started = $false

    while ($true) {
        $serial = Sync-PhoneConnection -PhoneAddress $PhoneAddress
        if (-not $serial) {
            Write-Info ('{0}  phone not connected - waiting (USB or Wi-Fi)' -f (Get-Date -Format 'HH:mm:ss'))
            Start-Sleep -Seconds $IntervalSeconds
            continue
        }

        $bootId = (Invoke-PhoneShell 'cat /proc/sys/kernel/random/boot_id').Trim()
        $upRaw = Invoke-PhoneShell 'cat /proc/uptime'
        $upSec = 0
        if ($upRaw -match '(\d+)') { $upSec = [int]$Matches[1] }

        $rebooted = $false
        if ($started) {
            if ($bootId -and $lastBootId) {
                if ($bootId -ne $lastBootId) { $rebooted = $true }
            }
            elseif ($upSec -gt 0 -and $lastUptime -gt 0 -and $upSec -lt $lastUptime) {
                $rebooted = $true   # fallback marker if boot_id is unreadable
            }
        }

        if (-not $started) {
            Write-Ok ('phone connected: ' + $serial)
            $dev = Assert-Device
            $global:PHONE_MODEL = $dev.Model
            $global:PHONE_ROOT = Find-Root
            Load-FixState
            Apply-Fixes
            $null = Install-ServicesJarFix
            $null = Install-WifiFix
            Push-FixScript
            Save-FixState
            $started = $true
        }
        elseif ($rebooted) {
            Write-Warn ('{0}  reboot detected (uptime {1} s) - collecting fresh logs and re-applying the fixes' -f (Get-Date -Format 'HH:mm:ss'), $upSec)
            # pstore still holds the previous boot - this is the moment to grab it
            Set-CpuCap
            try {
                $report = Get-RebootReport
                $rpath = Save-RebootReport -Report $report
                foreach ($vv in $report.Verdicts) { Write-Host ('   * ' + $vv) -ForegroundColor Yellow }
                Write-Info ('report: ' + $rpath)
            }
            catch {
                Write-Warn ('diagnosis failed: ' + $_.Exception.Message)
            }
            $global:PHONE_ROOT = Find-Root
            Load-FixState
            Apply-Fixes
            $null = Install-ServicesJarFix
            $null = Install-WifiFix
            Push-FixScript
            Save-FixState
        }
        # otherwise - just holding the link, nothing to do

        $lastBootId = $bootId
        $lastUptime = $upSec
        Start-Sleep -Seconds $IntervalSeconds
    }
}

# ----------------------------------------------------------------- hints

function Show-Hints {
    Write-Step 'What else to do by hand'
    Write-Info '1. If the report says SYSTEM/VENDOR CONFLICT - only a reflash cures it:'
    Write-Info '   vendor/oem blobs must come from the same base as the system (or take a newer port release).'
    Write-Info '   Send the "System/vendor conflict" section from reports to the port author - it is ready-made proof.'
    Write-Info '2. Settings -> Battery -> Memory (RAM Plus) -> turn it off, if it exists.'
    Write-Info '3. Do not game or record video while charging: overheating = thermal protection = "reboot".'
    Write-Info '4. Right after the next emergency reboot run:  MTKFly.cmd -Diagnose'
    Write-Info '   (pstore lives until the next reboot - grab it in time).'
    Write-Info '5. Kernel panic / Watchdog / Call trace in the report = a kernel problem in the port:'
    Write-Info '   send the file from reports to the FlymeOS port author, prevention will not help here.'
    Write-Info '6. Once a month - wipe cache/dalvik in recovery.'
    Write-Info '7. Permanent control over ADB: MTKFly.cmd -Auto'
    Write-Info '   - waits for the phone itself (USB or the saved Wi-Fi address .phone-address),'
    Write-Info '     grabs fresh logs after every reboot and re-applies the fixes.'
    Write-Info '8. Phone stuck on the splash again?  MTKFly.cmd -Recover'
    Write-Info '9. Wi-Fi fix only?                   MTKFly.cmd -WifiFix'
}

# ----------------------------------------------------------------- menu

function Show-ModeMenu {
    while ($true) {
        Write-Host ''
        Write-Host '  ================================================' -ForegroundColor Cyan
        Write-Host '        FlymeOS reboot fix  -  SM-A226B (MTK)' -ForegroundColor White
        Write-Host '  ================================================' -ForegroundColor Cyan
        $addr = Get-SavedPhoneAddress
        if (-not $addr) { $addr = 'not saved (waiting for USB or the first Wi-Fi)' }
        Write-Host ('  ADB address: ' + $addr) -ForegroundColor DarkGray
        Write-Host ''
        Write-Host '  1  Quick fix: diagnose + prevention + all embedded fixes' -ForegroundColor White
        Write-Host '  2  Diagnose: why the phone reboots'
        Write-Host '  3  Watch logcat (90 s)'
        Write-Host '  4  Auto ADB mode: fixes after every reboot'
        Write-Host '  5  Wi-Fi fix: patched service-wifi.jar + autostart'
        Write-Host '  6  Recover from a boot hang (stuck on the splash)'
        Write-Host '  7  Start pack: F-Droid, Fennec, Open Camera, Fossify Gallery'
        Write-Host '  8  Lock code (PIN): why it cannot be set'
        Write-Host '  9  Revert all changes'
        Write-Host ''
        Write-Host '  0  Exit' -ForegroundColor DarkGray
        Write-Host ''
        $c = Read-Host '  Press a number (Enter = 1)'
        if ($c) { $c = $c.Trim() } else { $c = '' }
        switch ($c) {
            '1'     { return '1' }
            ''      { return '1' }
            '2'     { return '2' }
            '3'     { return '3' }
            '4'     { return '4' }
            '5'     { return '5' }
            '6'     { return '6' }
            '7'     { return '7' }
            '8'     { return '8' }
            '9'     { return '9' }
            '0'     { return '0' }
            default { Write-Warn ('No item "' + $c + '" - try again.') }
        }
    }
}

# ----------------------------------------------------------------- main

# Without arguments - show the menu (press 1 to run the quick fix).
if (-not ($Quick -or $Diagnose -or $Watch -or $Revert -or $Auto -or $Recover -or $WifiFix -or $StartPack -or $PinFix)) {
    $mode = Show-ModeMenu
    if ($mode -eq '0') { exit 0 }
    switch ($mode) {
        '2' { $Diagnose = $true }
        '3' { $Watch = $true }
        '4' { $Auto = $true }
        '5' { $WifiFix = $true }
        '6' { $Recover = $true }
        '7' { $StartPack = $true }
        '8' { $PinFix = $true }
        '9' { $Revert = $true }
        default { }   # '1' - quick fix, the normal flow below
    }
}

try {
    if ($Auto) {
        # the initial connection is optional - auto mode waits for the phone itself
        $null = Connect-Phone -PhoneAddress $Address -NoPrompt
        Start-AutoLoop -PhoneAddress $Address -IntervalSeconds $Interval
        exit 0
    }

    Connect-Phone -PhoneAddress $Address | Out-Null
    $global:PHONE_ADDRESS = $Address
    $dev = Assert-Device
    $global:PHONE_MODEL = $dev.Model
    $global:PHONE_ROOT = Find-Root
    $rootKind = Find-RootKind
    if ($rootKind) {
        $kindEn = if ($rootKind -eq 'adb') { 'adbd (adb root)' }
                  else { (($rootKind.ToCharArray() | ForEach-Object { switch ("$_") { 'M' {'Magisk'} 'K' {'KernelSU'} 'A' {'APatch'} 'S' {'service.d present'} default {"$_"} } }) -join ', ') }
        Write-Info ('root: ' + $kindEn)
    }
    Load-FixState

    if ($Watch) {
        Watch-PhoneLog -Seconds $WatchSeconds
        exit 0
    }

    if ($Revert) {
        Revert-Fixes
        exit 0
    }

    if ($Recover) {
        $ok = Recover-BootHang
        if ($ok) { exit 0 } else { exit 1 }
    }

    if ($WifiFix) {
        $ok = Install-WifiFix
        Save-FixState
        if ($ok) { exit 0 } else { exit 1 }
    }

    if ($StartPack) {
        Install-StartPack
        exit 0
    }

    if ($PinFix) {
        $null = Show-PinVerdict
        exit 0
    }

    # Cool the phone down BEFORE the heavy log collection: at 55-60 C the report
    # itself (logcat -b all, dmesg, pstore) can push it into a watchdog reset.
    Set-CpuCap

    $report = Get-RebootReport
    $path = Save-RebootReport -Report $report

    if ($Diagnose) {
        Write-Host ''
        Write-Host $report.Text
        Write-Host ''
        Write-Ok ('report saved: ' + $path)
        Show-Hints
        exit 0
    }

    # normal mode: diagnosis first, then every fix
    Write-Step 'Verdict for the last reboot'
    $i = 1
    foreach ($v in $report.Verdicts) { Write-Host ('  {0}. {1}' -f $i, $v) -ForegroundColor Yellow; $i++ }

    Apply-Fixes
    $null = Install-ServicesJarFix
    $null = Install-WifiFix
    Push-FixScript
    Save-FixState

    Write-Host ''
    Write-Ok 'Done. What was done:'
    Write-Info ('  * last reboot reason written: ' + $path)
    Write-Info ('  * state file (for -Revert): ' + $script:StateFile)
    if ($global:PHONE_ROOT) { Write-Info '  * CPU cap applied and re-applied after every boot' }
    Show-Hints
}
catch {
    Write-Host ''
    Write-Bad $_.Exception.Message
    exit 1
}
