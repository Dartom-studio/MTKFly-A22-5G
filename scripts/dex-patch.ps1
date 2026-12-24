#Requires -Version 5.1
<#
  dex-patch.ps1 — точечный патч метода внутри classes.dex, лежащего в jar.

  zip не пересобирается: classes.dex лежит там без сжатия (STORED), поэтому
  меняются только байты метода + пересчитываются sha-1, adler32 (заголовок DEX)
  и crc32 (запись zip). Размеры и структура jar остаются прежними.

  Зачем: убрать AssertionError: 4 в
  LockSettingsService.ensureProfileKeystoreUnlocked — из-за него system_server
  падает каждые ~22 с и телефон «перезагружается».

  Запуск (сухой прогон):
      powershell -File dex-patch.ps1 -JarPath services.jar
  Применить:
      powershell -File dex-patch.ps1 -JarPath services.jar -Apply
#>
param(
    [Parameter(Mandatory=$true)][string]$JarPath,
    [string]$OutPath,
    [string]$ClassDescriptor = 'Lcom/android/server/locksettings/LockSettingsService;',
    [string[]]$MethodNames = @('ensureProfileKeystoreUnlocked'),
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
if (-not $OutPath) { $OutPath = $JarPath + '.patched' }

# --- CRC32 (нужен для записи zip) через C#, иначе в PowerShell будет очень долго ---
Add-Type -TypeDefinition @'
public static class ZipCrc {
    static uint[] T;
    static ZipCrc() {
        T = new uint[256];
        for (uint i = 0; i < 256; i++) {
            uint c = i;
            for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            T[i] = c;
        }
    }
    public static uint Compute(byte[] d, int off, int len) {
        uint c = 0xFFFFFFFFu;
        for (int i = 0; i < len; i++) c = T[(c ^ d[off + i]) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    }
}
'@

function Read-Uleb([byte[]]$b, [ref]$pos) {
    $result = 0; $shift = 0
    while ($true) {
        $byte = $b[$pos.Value]; $pos.Value++
        $result = $result -bor (($byte -band 0x7F) -shl $shift)
        if (($byte -band 0x80) -eq 0) { break }
        $shift += 7
    }
    return $result
}

function Read-Mutf8([byte[]]$b, [int]$off) {
    $p = $off
    [void](Read-Uleb $b ([ref]$p))
    $sb = New-Object System.Text.StringBuilder
    while ($b[$p] -ne 0) { [void]$sb.Append([char]$b[$p]); $p++ }
    return $sb.ToString()
}

function U4([byte[]]$b, [int]$o) { [BitConverter]::ToUInt32($b, $o) }
function U2([byte[]]$b, [int]$o) { [BitConverter]::ToUInt16($b, $o) }

# ============ 1. читаем jar ============
$jar = [System.IO.File]::ReadAllBytes($JarPath)
"jar: $JarPath  ($($jar.Length) байт)"

# --- ищем End Of Central Directory ---
$eocd = -1
for ($i = $jar.Length - 22; $i -ge 0 -and $i -ge $jar.Length - 65557; $i--) {
    if ($jar[$i] -eq 0x50 -and $jar[$i+1] -eq 0x4B -and $jar[$i+2] -eq 0x05 -and $jar[$i+3] -eq 0x06) { $eocd = $i; break }
}
if ($eocd -lt 0) { throw 'EOCD не найден — это не zip' }
$cdCount  = [BitConverter]::ToUInt16($jar, $eocd + 10)
$cdOffset = [BitConverter]::ToUInt32($jar, $eocd + 16)
"central directory: $cdCount записей @ $cdOffset"

# --- идём по central directory, ищем classes.dex ---
$pos = $cdOffset
$target = $null
for ($n = 0; $n -lt $cdCount; $n++) {
    if ([BitConverter]::ToUInt32($jar, $pos) -ne 0x02014b50) { throw "битый sig central dir @ $pos" }
    $flags  = [BitConverter]::ToUInt16($jar, $pos + 8)
    $method = [BitConverter]::ToUInt16($jar, $pos + 10)
    $crc    = [BitConverter]::ToUInt32($jar, $pos + 16)
    $csize  = [BitConverter]::ToUInt32($jar, $pos + 20)
    $usize  = [BitConverter]::ToUInt32($jar, $pos + 24)
    $nameLen  = [BitConverter]::ToUInt16($jar, $pos + 28)
    $extraLen = [BitConverter]::ToUInt16($jar, $pos + 30)
    $cmtLen   = [BitConverter]::ToUInt16($jar, $pos + 32)
    $localOff = [BitConverter]::ToUInt32($jar, $pos + 42)
    $name = [Text.Encoding]::UTF8.GetString($jar, $pos + 46, $nameLen)
    if ($name -eq 'classes.dex') {
        $target = [pscustomobject]@{
            centralPos = $pos; flags = $flags; method = $method; crc = $crc
            csize = $csize; usize = $usize; localOff = $localOff
        }
    }
    $pos += 46 + $nameLen + $extraLen + $cmtLen
}
if (-not $target) { throw 'classes.dex в jar не найден' }
"classes.dex: method=$($target.method) size=$($target.usize) crc=0x$('{0:X8}' -f $target.crc) local=$($target.localOff)"
if ($target.method -ne 0) { throw "classes.dex сжат (method=$($target.method)) — точечный патч невозможен" }

# --- локальный заголовок, считаем смещение данных ---
if ([BitConverter]::ToUInt32($jar, $target.localOff) -ne 0x04034b50) { throw 'битый local header' }
$lNameLen  = [BitConverter]::ToUInt16($jar, $target.localOff + 26)
$lExtraLen = [BitConverter]::ToUInt16($jar, $target.localOff + 28)
$dexOff    = $target.localOff + 30 + $lNameLen + $lExtraLen
"data offset = $dexOff (local name=$lNameLen extra=$lExtraLen)"

# ============ 2. вырезаем DEX и разбираем ============
$dex = New-Object byte[] $target.usize
[Array]::Copy($jar, $dexOff, $dex, 0, $target.usize)

$magic = [Text.Encoding]::ASCII.GetString($dex, 0, 4)
if ($magic.Substring(0,3) -ne 'dex') { throw "не DEX (magic=$magic)" }

$stringIdsSize = U4 $dex 56; $stringIdsOff = U4 $dex 60
$typeIdsSize   = U4 $dex 64; $typeIdsOff   = U4 $dex 68
$protoIdsSize  = U4 $dex 72; $protoIdsOff  = U4 $dex 76
$methodIdsSize = U4 $dex 88; $methodIdsOff = U4 $dex 92
$classDefsSize = U4 $dex 96; $classDefsOff = U4 $dex 100
"dex: строк=$stringIdsSize типов=$typeIdsSize прото=$protoIdsSize методов=$methodIdsSize классов=$classDefsSize"

function Get-String([int]$idx) {
    $off = U4 $dex ($stringIdsOff + 4 * $idx)
    return Read-Mutf8 $dex $off
}

$targetStrIdx = -1
for ($i = 0; $i -lt $stringIdsSize; $i++) {
    $s = Read-Mutf8 $dex (U4 $dex ($stringIdsOff + 4 * $i))
    if ($s -eq $ClassDescriptor) { $targetStrIdx = $i; break }
}
if ($targetStrIdx -lt 0) { throw "класс не найден: $ClassDescriptor" }

$typeIdx = -1
for ($i = 0; $i -lt $typeIdsSize; $i++) {
    if ((U4 $dex ($typeIdsOff + 4 * $i)) -eq $targetStrIdx) { $typeIdx = $i; break }
}
if ($typeIdx -lt 0) { throw 'type_id не найден' }

$classDataOff = -1
for ($i = 0; $i -lt $classDefsSize; $i++) {
    $base = $classDefsOff + 32 * $i
    if ((U4 $dex $base) -eq $typeIdx) { $classDataOff = U4 $dex ($base + 24); break }
}
if ($classDataOff -le 0) { throw 'class_data не найден' }

$p = $classDataOff
$staticFields   = Read-Uleb $dex ([ref]$p)
$instanceFields = Read-Uleb $dex ([ref]$p)
$directMethods  = Read-Uleb $dex ([ref]$p)
$virtualMethods = Read-Uleb $dex ([ref]$p)
for ($i = 0; $i -lt $staticFields + $instanceFields; $i++) {
    [void](Read-Uleb $dex ([ref]$p)); [void](Read-Uleb $dex ([ref]$p))
}

$found = @()
foreach ($kind in @('direct', 'virtual')) {
    $count = if ($kind -eq 'direct') { $directMethods } else { $virtualMethods }
    $prev = 0
    for ($i = 0; $i -lt $count; $i++) {
        $diff = Read-Uleb $dex ([ref]$p)
        [void](Read-Uleb $dex ([ref]$p))          # access_flags
        $codeOff = Read-Uleb $dex ([ref]$p)
        $prev += $diff
        $mBase = $methodIdsOff + 8 * $prev
        $protoIdx = [BitConverter]::ToUInt16($dex, $mBase + 2)
        $nameIdx  = [BitConverter]::ToUInt32($dex, $mBase + 4)
        $mName = Get-String $nameIdx
        if ($MethodNames -contains $mName) {
            $retTypeIdx = [BitConverter]::ToUInt32($dex, ($protoIdsOff + 12 * $protoIdx) + 4)
            $retDesc = Get-String ([BitConverter]::ToUInt32($dex, $typeIdsOff + 4 * $retTypeIdx))
            $insnsSize = U4 $dex ($codeOff + 12)
            $insnsOff  = $codeOff + 16
            $words = @()
            for ($w = 0; $w -lt [Math]::Min(12, $insnsSize); $w++) {
                $words += ('{0:X4}' -f (U2 $dex ($insnsOff + 2 * $w)))
            }
            $found += [pscustomobject]@{
                name = $mName; methodIdx = $prev; ret = $retDesc
                codeOff = $codeOff; insnsSize = $insnsSize
                regs = [BitConverter]::ToUInt16($dex, $codeOff)
                tries = [BitConverter]::ToUInt16($dex, $codeOff + 6)
                firstWord = ('0x{0:X4}' -f (U2 $dex $insnsOff))
                insns = ($words -join ' ')
            }
        }
    }
}

"`n=== найденные методы ==="
if ($found.Count -eq 0) { throw 'метод не найден' }
$found | Format-List

if (-not $Apply) {
    "`nСУХОЙ ПРОГОН — файл не изменён. Запустите с ключом -Apply."
    return
}

# ============ 3. патчим ============
foreach ($m in $found) {
    $isVoid    = ($m.ret -eq 'V')
    $isObject = ($m.ret.StartsWith('L') -or $m.ret.StartsWith('['))
    if (-not ($isVoid -or $isObject)) {
        throw "метод $($m.name) возвращает примитив '$($m.ret)' — такой патч не поддерживается"
    }
    if ($m.insnsSize -lt 1) { throw 'insns_size = 0' }
    if ($isObject -and $m.insnsSize -lt 2) { throw "insns_size=$($m.insnsSize) < 2 для return-object" }
    if ($m.regs -lt 1) { throw 'registers_size = 0' }
    if ($m.tries -gt 0) {
        "  внимание: у $($m.name) tries_size=$($m.tries) — хендлеры не трогаем (лежат после insns)"
    }
    $bodyOff = $m.codeOff + 16
    # Всё тело метода превращаем в nop'ы, чтобы верификатор ART не проверял
    # старый «мёртвый» код (иначе VerifyError: wide register index out of range).
    for ($k = 0; $k -lt $m.insnsSize * 2; $k++) { $dex[$bodyOff + $k] = 0x00 }
    if ($isVoid) {
        $last = $bodyOff + ($m.insnsSize - 1) * 2
        $dex[$last]     = 0x0E        # return-void
        $dex[$last + 1] = 0x00
        "патч: $($m.name) @ code_off=0x$('{0:X}' -f $m.codeOff)  (nop x$($m.insnsSize - 1) + return-void)"
    } else {
        # const/4 v0, #+0  -> слово 0x0012 ; return-object v0 -> слово 0x0011
        # (стандартный d8-код для `return null`)
        $dex[$bodyOff]     = 0x12
        $dex[$bodyOff + 1] = 0x00
        $dex[$bodyOff + 2] = 0x11
        $dex[$bodyOff + 3] = 0x00
        "патч: $($m.name) @ code_off=0x$('{0:X}' -f $m.codeOff)  (return null, insns_size=$($m.insnsSize))"
    }
}

# подпись и контрольная сумма DEX
$sha1 = [System.Security.Cryptography.SHA1]::Create()
$sig = $sha1.ComputeHash($dex, 32, $dex.Length - 32)
[Array]::Copy($sig, 0, $dex, 12, 20)

$MOD = 65521L; $a = 1L; $bb = 0L
for ($i = 12; $i -lt $dex.Length; $i++) { $a = ($a + $dex[$i]) % $MOD; $bb = ($bb + $a) % $MOD }
$adler = [uint32](($bb -shl 16) -bor $a)
[System.BitConverter]::GetBytes($adler).CopyTo($dex, 8)
"dex sha1/adler32 пересчитаны (adler=0x$('{0:X8}' -f $adler))"

# ============ 4. возвращаем в jar и правим crc32 ============
[Array]::Copy($dex, 0, $jar, $dexOff, $dex.Length)
$newCrc = [ZipCrc]::Compute($jar, $dexOff, $dex.Length)
[System.BitConverter]::GetBytes($newCrc).CopyTo($jar, $target.centralPos + 16)  # central dir
[System.BitConverter]::GetBytes($newCrc).CopyTo($jar, $target.localOff + 14)     # local header
"crc32 jar-записи: 0x$('{0:X8}' -f $target.crc) -> 0x$('{0:X8}' -f $newCrc)"

if (Test-Path $OutPath) { Remove-Item $OutPath -Force }
[System.IO.File]::WriteAllBytes($OutPath, $jar)
"готов: $OutPath ($($jar.Length) байт)"
