#requires -Version 5.1
# MTKFly.ps1 - pretty wrapper around 06-flyme-reboot.ps1 (FlymeOS / SM-A226B, MTK)
#
#   - draws the MTKFly logo (the blue "O" android + block MTKFly word)
#   - shows a coloured menu; passes the chosen action to the engine
#   - streams the engine output live, coloured by level ([ok] / [!] / [x] / ==)
#   - mirrors the same log onto the PHONE SCREEN:
#        /sdcard/MTKFly/mtkfly.html  auto-refreshing page, opened on the phone
#        /sdcard/MTKFly/mtkfly.log   plain text copy
#        + BigText notification with the last lines when the phone has no
#          HTML viewer / browser to open the page
#   - stores the run log on the PC: reports\mtkfly-last-run.log
#
# Usage:
#   MTKFly.cmd                 logo + menu (double-click)
#   MTKFly.cmd -Diagnose       straight to the action, no menu
#   MTKFly.cmd -Quick          quick fix without the menu
#   MTKFly.cmd -NoPhoneLog     do not mirror the log to the phone
#   MTKFly.cmd -NoPause        never wait for Enter at the end
#   any engine flag works: -Watch -Auto -Recover -WifiFix -StartPack -PinFix
#                          -Revert -Force -NoRoot -Address -MaxCpuPercent
#                          -WatchSeconds -Interval

param(
    [switch]$Quick,
    [switch]$Diagnose,
    [switch]$Watch,
    [switch]$Revert,
    [switch]$Recover,
    [switch]$WifiFix,
    [switch]$StartPack,
    [switch]$PinFix,
    [switch]$Auto,
    [switch]$Force,
    [switch]$NoRoot,
    [string]$Address = '',
    [ValidateRange(50, 100)]
    [int]$MaxCpuPercent = 80,
    [ValidateRange(10, 600)]
    [int]$WatchSeconds = 90,
    [ValidateRange(5, 300)]
    [int]$Interval = 20,
    [switch]$NoPhoneLog,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'

$script:ProjectRoot = Split-Path -Parent $PSScriptRoot
$script:Engine      = Join-Path $PSScriptRoot '06-flyme-reboot.ps1'
$script:ReportsDir  = Join-Path $script:ProjectRoot 'reports'
$script:LocalLog    = Join-Path $script:ReportsDir 'mtkfly-last-run.log'

# the live log that is mirrored to the phone
$script:LogLines = New-Object 'System.Collections.Generic.List[string]'

$script:Mirror = @{
    Enabled  = (-not $NoPhoneLog)
    Adb      = $null
    Serial   = ''
    Init     = $false
    Mode     = ''            # '' | 'html' | 'notif'
    LastPush = [datetime]::MinValue
    LastHtml = ''
    LastNotif = ''
    Fails    = 0
}

# ----------------------------------------------------------------- console helpers

function Get-LineKind {
    param([string]$Line)
    if ($Line -match '^\s*==')       { return 'hdr' }
    if ($Line -match '\[ok\]')       { return 'ok' }
    if ($Line -match '\[!\]')        { return 'warn' }
    if ($Line -match '\[x\]')        { return 'bad' }
    if ($Line -match '^\s+\d+\.\s')  { return 'warn' }
    if ($Line -match '^\s{5,}\S')    { return 'info' }
    return 'plain'
}

function Get-KindColor {
    param([string]$Kind)
    switch ($Kind) {
        'hdr'   { return [ConsoleColor]::Cyan }
        'ok'    { return [ConsoleColor]::Green }
        'warn'  { return [ConsoleColor]::Yellow }
        'bad'   { return [ConsoleColor]::Red }
        'info'  { return [ConsoleColor]::DarkGray }
        default { return [ConsoleColor]::Gray }
    }
}

function Write-StreamLine {
    param([string]$Line)
    $script:LogLines.Add($Line)
    $kind = Get-LineKind $Line
    Write-Host $Line -ForegroundColor (Get-KindColor $kind)
}

function Write-PhoneNote {
    param([string]$Text)
    Write-Host ('  [phone] ' + $Text) -ForegroundColor Magenta
}

# ----------------------------------------------------------------- logo

function Show-MtkLogo {
    # the blue "O" blob with two white slanted eyes
    $W = 45; $H = 20
    $cx = ($W - 1) / 2.0
    $cy = ($H - 1) / 2.0
    $rx = 21.5; $ry = 9.6
    $eyes = @{}
    foreach ($e in @(@(6,-12),@(7,-11),@(8,-10),@(9,-9),@(10,-8),@(6,12),@(7,11),@(8,10),@(9,9),@(10,8))) {
        $eyes["$($e[0]),$($e[1])"] = $true
    }
    $left = 10
    for ($r = 0; $r -lt $H; $r++) {
        $y = ($r - $cy) / $ry
        if ([math]::Abs($y) -ge 0.995) { continue }
        $hw = $rx * [math]::Sqrt(1 - $y * $y)
        $l = [int][math]::Round($cx - $hw)
        $rr = [int][math]::Round($cx + $hw)
        if ($l -lt 0) { $l = 0 }
        if ($rr -ge $W) { $rr = $W - 1 }
        Write-Host -NoNewline (' ' * $left)
        for ($c = 0; $c -lt $W; $c++) {
            if ($c -lt $l -or $c -gt $rr) { Write-Host -NoNewline ' '; continue }
            $dx = [int][math]::Round($c - $cx)
            if ($eyes.ContainsKey("$r,$dx")) { Write-Host -NoNewline 'O' -ForegroundColor White }
            else { Write-Host -NoNewline 'O' -ForegroundColor Blue }
        }
        Write-Host ''
    }
    Write-Host ''

    # big white MTKFly
    $g = @{
        'M' = @('█   █','██ ██','█ █ █','█   █','█   █','█   █')
        'T' = @('█████','  █  ','  █  ','  █  ','  █  ','  █  ')
        'K' = @('█   █','█  █ ','█ █  ','██   ','█ █  ','█  █ ')
        'F' = @('████','█   ','███ ','█   ','█   ','█   ')
        'l' = @('█','█','█','█','█','█')
        'y' = @('█   █','█   █','█   █',' ███ ','    █',' ███ ')
    }
    $word = 'MTKFly'
    $rows = @('', '', '', '', '', '')
    for ($ri = 0; $ri -lt 6; $ri++) {
        $parts = @()
        foreach ($ch in $word.ToCharArray()) { $parts += $g["$ch"][$ri] }
        $rows[$ri] = ($parts -join ' ')
    }
    $tw = $rows[0].Length
    $pad = [int][math]::Floor((64 - $tw) / 2)
    if ($pad -lt 0) { $pad = 0 }
    foreach ($row in $rows) { Write-Host ((' ' * $pad) + $row) -ForegroundColor White }
    Write-Host ''
    $tag = 'FlymeOS reboot guard  ·  SM-A226B (MTK)'
    $tpad = [int][math]::Floor((64 - $tag.Length) / 2)
    if ($tpad -lt 0) { $tpad = 0 }
    Write-Host ((' ' * $tpad) + $tag) -ForegroundColor DarkCyan

    $addrFile = Join-Path $script:ProjectRoot '.phone-address'
    $addr = ''
    if (Test-Path -LiteralPath $addrFile) { $addr = (Get-Content -LiteralPath $addrFile -TotalCount 1).Trim() }
    if ($addr) { Write-Host ('  ADB address: ' + $addr) -ForegroundColor DarkGray }
    else { Write-Host '  ADB address: not saved (waiting for USB or the first Wi-Fi)' -ForegroundColor DarkGray }
    Write-Host ''
}

# ----------------------------------------------------------------- menu

$script:ActionNames = @{
    '1' = 'Quick fix'
    '2' = 'Diagnose'
    '3' = 'Watch'
    '4' = 'Auto'
    '5' = 'Wi-Fi fix'
    '6' = 'Recover'
    '7' = 'Start pack'
    '8' = 'Lock code'
    '9' = 'Revert'
}

$script:ActionArgs = @{
    '1' = @('-Quick')
    '2' = @('-Diagnose')
    '3' = @('-Watch')
    '4' = @('-Auto')
    '5' = @('-WifiFix')
    '6' = @('-Recover')
    '7' = @('-StartPack')
    '8' = @('-PinFix')
    '9' = @('-Revert')
}

function Show-MtkMenu {
    $items = @(
        @('1', 'Quick fix',  'diagnose + prevention + all fixes'),
        @('2', 'Diagnose',   'why the phone reboots'),
        @('3', 'Watch',      'live logcat for 90 s'),
        @('4', 'Auto',       're-apply the fixes after every reboot'),
        @('5', 'Wi-Fi fix',  'patched service-wifi.jar + autostart'),
        @('6', 'Recover',    'pull the phone out of a boot hang'),
        @('7', 'Start pack', 'F-Droid, Fennec, Open Camera, Fossify'),
        @('8', 'Lock code',  'why a PIN / pattern cannot be set'),
        @('9', 'Revert',     'undo everything the script changed')
    )
    Write-Host ('  ' + ('─' * 62)) -ForegroundColor DarkBlue
    foreach ($it in $items) {
        Write-Host -NoNewline '   '
        Write-Host -NoNewline $it[0] -ForegroundColor Cyan
        Write-Host -NoNewline '   '
        Write-Host -NoNewline ($it[1].PadRight(11)) -ForegroundColor White
        Write-Host -NoNewline ' '
        Write-Host ('· ' + $it[2]) -ForegroundColor DarkGray
    }
    Write-Host -NoNewline '   0   '
    Write-Host -NoNewline 'Exit       ' -ForegroundColor DarkGray
    Write-Host -NoNewline ' '
    Write-Host '· close MTKFly' -ForegroundColor DarkGray
    Write-Host ('  ' + ('─' * 62)) -ForegroundColor DarkBlue
    Write-Host ''
    while ($true) {
        $c = Read-Host '  choose'
        if ($null -eq $c) { $c = '' }
        $c = $c.Trim()
        if ($c -eq '') { return '1' }
        if ($c -match '^[0-9]$') { return $c }
        Write-Host '  no such item - try again' -ForegroundColor Yellow
    }
}

# ----------------------------------------------------------------- phone mirror

$script:HtmlHead = @'
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="2">
<title>MTKFly log</title>
<style>
 html,body{margin:0;padding:0;background:#05070d;color:#dce9ff}
 body{font-family:Consolas,monospace;font-size:13px;line-height:1.38}
 .wrap{padding:12px 14px 56px}
 .top{display:flex;align-items:baseline;gap:10px;border-bottom:1px solid #17406e;padding-bottom:8px;margin-bottom:10px}
 .top b{font-family:Arial,sans-serif;font-size:24px;letter-spacing:1px;color:#fff}
 .top i{font-style:normal;font-family:Arial,sans-serif;font-size:12px;color:#3b82f6}
 pre{margin:0;white-space:pre-wrap;word-break:break-word;font-family:inherit}
 .hdr{color:#38bdf8;font-weight:bold}
 .ok{color:#34d399}
 .warn{color:#fbbf24}
 .bad{color:#f87171}
 .info{color:#7f9cc4}
 .plain{color:#dbeafe}
</style></head><body><div class="wrap">
<div class="top"><b>MTKFly</b><i>live log &#183; refreshes every 2 s</i></div>
<pre>
'@

$script:HtmlTail = '</pre></div><script>window.scroll(0,document.body.scrollHeight);</script></body></html>'

# helper that runs on the phone: opens the HTML page or posts the notification
$script:ShowSh = @'
#!/system/bin/sh
# mtkfly-show.sh - show the MTKFly log on the phone screen
#   html  -> open /sdcard/MTKFly/mtkfly.html in the HTML viewer / browser
#   notif -> post the last lines as a BigText notification
DIR=/sdcard/MTKFly
HTML=$DIR/mtkfly.html
LOG=$DIR/mtkfly.log
if [ "$1" = "html" ]; then
    out=$(am start -a android.intent.action.VIEW -d "file://$HTML" -t "text/html" 2>&1)
    echo "$out"
    case "$out" in
        *Error*|*"does not exist"*|*"Permission Denial"*) exit 1 ;;
    esac
    exit 0
fi
TXT=$(tail -n 25 "$LOG" 2>/dev/null)
cmd notification post -S bigtext -t "MTKFly" mtkfly "$TXT" >/dev/null 2>&1
exit 0
'@

function Get-MirrorAdb {
    if ($script:Mirror.Adb -and (Test-Path -LiteralPath $script:Mirror.Adb)) { return $script:Mirror.Adb }
    $candidates = @(
        (Join-Path $script:ProjectRoot 'tools\platform-tools\adb.exe'),
        (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'),
        (Join-Path $env:USERPROFILE 'AppData\Local\Android\Sdk\platform-tools\adb.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $script:Mirror.Adb = $c; return $c }
    }
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { $script:Mirror.Adb = $cmd.Source; return $cmd.Source }
    return $null
}

function Invoke-MirrorAdb {
    param([string[]]$AdbArgs)
    $adb = Get-MirrorAdb
    if (-not $adb) { return '' }
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $adb @AdbArgs 2>&1 | Out-String
    }
    catch { $out = '' }
    finally { $ErrorActionPreference = $old }
    return $out
}

function Invoke-MirrorShell {
    param([string]$Command)
    return (Invoke-MirrorAdb @('-s', $script:Mirror.Serial, 'shell', $Command))
}

function Resolve-MirrorPhone {
    if (-not $script:Mirror.Enabled) { return $false }
    if (-not (Get-MirrorAdb)) { return $false }

    $d = Invoke-MirrorAdb @('devices')
    $serials = @()
    foreach ($l in ($d -split "`r?`n")) {
        if ($l -match '^(\S+)\s+device\b') { $serials += $Matches[1] }
    }

    if ($script:Mirror.Serial) {
        if ($serials -contains $script:Mirror.Serial) { return $true }
        # the phone dropped off (reboot / adbd restart) - forget and re-discover
        $script:Mirror.Serial = ''
        $script:Mirror.Init = $false
        $script:Mirror.Mode = ''
    }
    if ($serials.Count -eq 0) { return $false }

    $saved = ''
    $p = Join-Path $script:ProjectRoot '.phone-address'
    if (Test-Path -LiteralPath $p) { $saved = (Get-Content -LiteralPath $p -TotalCount 1).Trim() }
    if ($saved -and ($serials -contains $saved)) { $script:Mirror.Serial = $saved }
    else { $script:Mirror.Serial = $serials[0] }
    $script:Mirror.Init = $false
    return $true
}

function Initialize-Mirror {
    if ($script:Mirror.Init) { return $true }
    $null = Invoke-MirrorShell 'mkdir -p /sdcard/MTKFly 2>/dev/null; chmod 0777 /sdcard/MTKFly 2>/dev/null; echo ok'
    $showLocal = Join-Path ([IO.Path]::GetTempPath()) 'mtkfly-show.sh'
    [System.IO.File]::WriteAllText($showLocal, ($script:ShowSh -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $null = Invoke-MirrorAdb @('-s', $script:Mirror.Serial, 'push', $showLocal, '/data/local/tmp/mtkfly-show.sh')
    $null = Invoke-MirrorShell 'chmod 0644 /data/local/tmp/mtkfly-show.sh 2>/dev/null; echo ok'
    $script:Mirror.Init = $true
    return $true
}

function ConvertTo-HtmlText {
    param([string]$Text)
    if (-not $Text) { return '' }
    return ($Text -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;')
}

function Build-MirrorHtml {
    param([switch]$Final)
    $all = $script:LogLines
    $max = 700
    $start = [Math]::Max(0, $all.Count - $max)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($script:HtmlHead)
    for ($i = $start; $i -lt $all.Count; $i++) {
        $line = $all[$i]
        $kind = Get-LineKind $line
        $txt = ConvertTo-HtmlText $line
        if (-not $txt) { $txt = '&nbsp;' }
        [void]$sb.Append('<span class="').Append($kind).Append('">').Append($txt).Append('</span>').Append("`n")
    }
    [void]$sb.Append($script:HtmlTail)
    $html = $sb.ToString()
    if ($Final) { $html = $html -replace '<meta http-equiv="refresh" content="2">', '' }
    return $html
}

function Push-PhoneMirror {
    param([switch]$Force, [switch]$Final)
    if (-not $script:Mirror.Enabled) { return }
    if ($script:LogLines.Count -eq 0 -and -not $Force) { return }
    $now = Get-Date
    if (-not $Force -and (($now - $script:Mirror.LastPush).TotalMilliseconds -lt 1800)) { return }
    $script:Mirror.LastPush = $now

    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if (-not (Resolve-MirrorPhone)) { return }
        if (-not (Initialize-Mirror)) { return }

        $html = Build-MirrorHtml -Final:$Final
        if ($html -ne $script:Mirror.LastHtml -or $Final) {
            $tmp = Join-Path ([IO.Path]::GetTempPath()) 'mtkfly.html'
            [System.IO.File]::WriteAllText($tmp, $html, (New-Object System.Text.UTF8Encoding($false)))
            $enc = New-Object System.Text.UTF8Encoding($false)
            $out = Invoke-MirrorAdb @('-s', $script:Mirror.Serial, 'push', $tmp, '/sdcard/MTKFly/mtkfly.html')
            if ($out -match '(?i)error|failed|Permission denied|No such file') {
                $script:Mirror.Fails++
                return
            }
            $script:Mirror.LastHtml = $html
            $script:Mirror.Fails = 0

            $tmpLog = Join-Path ([IO.Path]::GetTempPath()) 'mtkfly.log'
            [System.IO.File]::WriteAllText($tmpLog, ($script:LogLines -join "`n"), $enc)
            $null = Invoke-MirrorAdb @('-s', $script:Mirror.Serial, 'push', $tmpLog, '/sdcard/MTKFly/mtkfly.log')

            if (-not $script:Mirror.Mode) {
                $res = Invoke-MirrorShell 'sh /data/local/tmp/mtkfly-show.sh html'
                if ($res -match '(?m)^Starting: Intent') {
                    $script:Mirror.Mode = 'html'
                    Write-PhoneNote 'log page opened on the phone'
                }
                else {
                    $script:Mirror.Mode = 'notif'
                    Write-PhoneNote 'no HTML viewer on the phone - using a notification'
                }
            }
        }

        if ($script:Mirror.Mode -eq 'notif') {
            $tail = (@($script:LogLines) | Select-Object -Last 25) -join "`n"
            if ($tail -ne $script:Mirror.LastNotif) {
                $script:Mirror.LastNotif = $tail
                $null = Invoke-MirrorShell 'sh /data/local/tmp/mtkfly-show.sh notif'
            }
        }
    }
    catch { }
    finally { $ErrorActionPreference = $old }
}

# ----------------------------------------------------------------- engine runner

function Get-EngineArgs {
    param([string[]]$Action)
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($a in $Action) { $list.Add($a) }
    if ($Force)   { $list.Add('-Force') }
    if ($NoRoot)  { $list.Add('-NoRoot') }
    if ($Address) { $list.Add('-Address'); $list.Add($Address) }
    $list.Add('-MaxCpuPercent'); $list.Add([string]$MaxCpuPercent)
    $list.Add('-WatchSeconds');  $list.Add([string]$WatchSeconds)
    $list.Add('-Interval');      $list.Add([string]$Interval)
    return $list
}

function Start-Engine {
    param([string[]]$EngineArgs)
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $exe)) { $exe = 'powershell.exe' }
    $line = '-NoProfile -ExecutionPolicy Bypass -File "' + $script:Engine + '"'
    foreach ($a in $EngineArgs) {
        if ($a -match '\s') { $line += ' "' + $a + '"' } else { $line += ' ' + $a }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $line
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardInput = $false
    return [System.Diagnostics.Process]::Start($psi)
}

# ----------------------------------------------------------------- main

$isInteractive = -not ($Quick -or $Diagnose -or $Watch -or $Revert -or $Recover -or $WifiFix -or $StartPack -or $PinFix -or $Auto)

try {
    Clear-Host
} catch { }
Show-MtkLogo

$engineArgs = $null
$actionLabel = ''

if ($isInteractive) {
    $mode = Show-MtkMenu
    if ($mode -eq '0') { exit 0 }
    $actionLabel = $script:ActionNames[$mode]
    $engineArgs = Get-EngineArgs -Action $script:ActionArgs[$mode]
}
else {
    $lbl = @()
    if ($Quick)     { $lbl += 'Quick fix' }
    if ($Diagnose)  { $lbl += 'Diagnose' }
    if ($Watch)     { $lbl += 'Watch' }
    if ($Revert)    { $lbl += 'Revert' }
    if ($Recover)   { $lbl += 'Recover' }
    if ($WifiFix)   { $lbl += 'Wi-Fi fix' }
    if ($StartPack) { $lbl += 'Start pack' }
    if ($PinFix)    { $lbl += 'Lock code' }
    if ($Auto)      { $lbl += 'Auto' }
    $actionLabel = ($lbl -join ' + ')
    if (-not $actionLabel) { $actionLabel = 'Quick fix' }
    $action = @()
    if ($Quick) { $action += '-Quick' }
    $engineArgs = Get-EngineArgs -Action $action
}

Write-StreamLine ''
Write-StreamLine ('== MTKFly · ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' · ' + $actionLabel)
Push-PhoneMirror -Force

$exitCode = 1
$proc = $null
try {
    $proc = Start-Engine -EngineArgs $engineArgs
    $reader = $proc.StandardOutput
    while ($true) {
        $line = $reader.ReadLine()
        if ($null -eq $line) { break }
        Write-StreamLine $line
        Push-PhoneMirror
    }
    $proc.WaitForExit()
    $exitCode = $proc.ExitCode
}
catch {
    Write-StreamLine ('  [x]  MTKFly wrapper: ' + $_.Exception.Message)
    $exitCode = 1
}
finally {
    if ($proc) { try { $proc.Dispose() } catch { } }
}

try {
    Push-PhoneMirror -Force -Final
    if (-not (Test-Path -LiteralPath $script:ReportsDir)) { New-Item -ItemType Directory -Force -Path $script:ReportsDir | Out-Null }
    [System.IO.File]::WriteAllText($script:LocalLog, ($script:LogLines -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
}
catch { }

Write-Host ''
if ($exitCode -eq 0) {
    Write-Host ('  ' + ('─' * 62)) -ForegroundColor DarkBlue
    Write-Host '   MTKFly finished' -ForegroundColor Green -NoNewline
    Write-Host ('  ·  exit code 0') -ForegroundColor DarkGray
}
else {
    Write-Host ('  ' + ('─' * 62)) -ForegroundColor DarkBlue
    Write-Host '   MTKFly finished with an error' -ForegroundColor Red -NoNewline
    Write-Host ('  ·  exit code ' + $exitCode) -ForegroundColor DarkGray
}
Write-Host ('   PC log      : ' + $script:LocalLog) -ForegroundColor DarkGray
if ($script:Mirror.Mode -eq 'html')  { Write-Host '   phone screen: /sdcard/MTKFly/mtkfly.html (opened)' -ForegroundColor DarkGray }
if ($script:Mirror.Mode -eq 'notif') { Write-Host '   phone       : MTKFly notification (open the shade)' -ForegroundColor DarkGray }
Write-Host ('  ' + ('─' * 62)) -ForegroundColor DarkBlue
Write-Host ''

if (-not $NoPause -and (($isInteractive) -or $exitCode -ne 0)) {
    try { Read-Host '  Press Enter to close' | Out-Null } catch { }
}

exit $exitCode
