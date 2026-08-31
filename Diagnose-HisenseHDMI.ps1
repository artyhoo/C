<#
.SYNOPSIS
  Диагностика связки "ПК -> Hisense 55U8KQ по HDMI": почему недоступны 120/144 Гц.

.DESCRIPTION
  Скрипт НИЧЕГО не меняет в настройках — только читает и анализирует:
    1. ОС, видеокарта, версия и возраст драйвера (для NVIDIA/AMD — критично ли устарел).
    2. Активные дисплеи: имя, тип подключения (HDMI / DisplayPort / прочее),
       текущее разрешение и частота. Признаки подключения через переходник/док.
    3. EDID телевизора (через WMI root\wmi, запасной путь — реестр
       HKLM\SYSTEM\CurrentControlSet\Enum\DISPLAY) с разбором:
       - рекламируемые видеорежимы (DTD + CTA SVD/VIC, в т.ч. 4K@100/120),
       - Max TMDS clock, HF-VSDB (HDMI Forum, признак HDMI 2.1), Max FRL Rate,
       - VRR (диапазон), ALLM, AMD FreeSync.
    4. Все режимы, которые система реально позволяет выбрать (EnumDisplaySettingsEx).
    5. Вердикт: что именно ограничивает — ТВ/порт/кабель, драйвер/видеокарта
       или всё уже работает, а серые пункты меню ТВ — штатное поведение.

.NOTES
  Запуск (обычных прав достаточно, админ не нужен):
    powershell -ExecutionPolicy Bypass -File .\Diagnose-HisenseHDMI.ps1
  Скрипт только читает. Команда переключения частоты в конце — лишь ПОДСКАЗКА,
  она печатается на экран и не выполняется.
#>
[CmdletBinding()]
param(
    # Разобрать все мониторы, а не только Hisense
    [switch]$AllDisplays
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

function Section($t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Ok($t)   { Write-Host "  [OK]       $t" -ForegroundColor Green }
function Warn($t) { Write-Host "  [ПРОБЛЕМА] $t" -ForegroundColor Yellow }
function Info($t) { Write-Host "  $t" }

# ---------------------------------------------------------------- справочники

$VicNames = @{
    2='720x480@60';3='720x480@60';4='1280x720@60';5='1920x1080i@60';16='1920x1080@60'
    19='1280x720@50';20='1920x1080i@50';31='1920x1080@50';32='1920x1080@24'
    33='1920x1080@25';34='1920x1080@30';60='1280x720@24';61='1280x720@25';62='1280x720@30'
    63='1920x1080@120';64='1920x1080@100'
    93='3840x2160@24';94='3840x2160@25';95='3840x2160@30';96='3840x2160@50';97='3840x2160@60'
    98='4096x2160@24';99='4096x2160@25';100='4096x2160@30';101='4096x2160@50';102='4096x2160@60'
    114='3840x2160@48';115='4096x2160@48'
    117='3840x2160@100';118='3840x2160@120'
    119='7680x4320@24';120='7680x4320@25';121='7680x4320@30'
    193='5120x2160@120'
}
function VicName([int]$v) { if ($VicNames.ContainsKey($v)) { $VicNames[$v] } else { "VIC $v" } }

$FrlNames = @{
    0='FRL нет (только TMDS, максимум ~18 Гбит/с)'
    1='3 Гбит/с x3 (9 Гбит/с)';  2='6 Гбит/с x3 (18 Гбит/с)'
    3='6 Гбит/с x4 (24 Гбит/с)'; 4='8 Гбит/с x4 (32 Гбит/с)'
    5='10 Гбит/с x4 (40 Гбит/с)';6='12 Гбит/с x4 (48 Гбит/с)'
}

$VotNames = @{
    0='VGA (HD15)';1='S-Video';2='Composite';3='Component';4='DVI';5='HDMI';6='LVDS'
    8='D-Jpn';9='SDI';10='DisplayPort (внешний)';11='DisplayPort (встроенный)'
    12='UDI внешний';13='UDI встроенный';14='SDTV dongle';15='Miracast'
    2147483648='Внутренний дисплей'
}

# ---------------------------------------------------------------- парсер EDID

function Parse-Dtd([byte[]]$b, [int]$o) {
    $pclk = ($b[$o] + $b[$o+1] * 256) * 10          # кГц
    if ($pclk -eq 0) { return $null }
    $ha = $b[$o+2] + (($b[$o+4] -band 0xF0) * 16)
    $hb = $b[$o+3] + (($b[$o+4] -band 0x0F) * 256)
    $va = $b[$o+5] + (($b[$o+7] -band 0xF0) * 16)
    $vb = $b[$o+6] + (($b[$o+7] -band 0x0F) * 256)
    if ($ha -eq 0 -or $va -eq 0 -or ($ha+$hb) -eq 0 -or ($va+$vb) -eq 0) { return $null }
    $hz = [math]::Round($pclk * 1000.0 / (($ha+$hb) * ($va+$vb)), 1)
    [pscustomobject]@{ W=$ha; H=$va; Hz=$hz; PclkMHz=[math]::Round($pclk/1000.0,1) }
}

function Parse-Edid([byte[]]$edid) {
    $r = [pscustomobject]@{
        PnpId=''; Name=''; Serial=''
        Dtds=@(); Vics=@(); Vics420=@()
        MaxTmdsMHz=0        # из HDMI VSDB (х5 МГц)
        HfVsdb=$false; HfMaxTmdsMHz=0; FrlRate=-1
        VrrMin=0; VrrMax=0; Allm=$false; ScdcPresent=$false
        FreeSync=$false; FsMin=0; FsMax=0
        Y420MapPresent=$false; DisplayIdPresent=$false
        RangeLimit=''
    }
    if ($edid.Length -lt 128) { return $r }

    # PNP ID производителя
    $m = ($edid[8] * 256) + $edid[9]
    $r.PnpId = -join ( @((($m -shr 10) -band 0x1F), (($m -shr 5) -band 0x1F), ($m -band 0x1F)) |
                       ForEach-Object { [char](64 + $_) } )

    # 4 дескриптора базового блока
    for ($o = 54; $o -le 108; $o += 18) {
        if ($edid[$o] -eq 0 -and $edid[$o+1] -eq 0) {
            $type = $edid[$o+3]
            $txt = -join ($edid[($o+5)..($o+17)] | ForEach-Object { [char]$_ })
            $txt = ($txt -replace "`n|`r|\x00", '').Trim()
            switch ($type) {
                0xFC { $r.Name = $txt }
                0xFF { $r.Serial = $txt }
                0xFD { $r.RangeLimit = ("V {0}-{1} Гц, H {2}-{3} кГц, pclk до {4} МГц" -f `
                        $edid[$o+5], $edid[$o+6], $edid[$o+7], $edid[$o+8], ($edid[$o+9]*10)) }
            }
        } else {
            $d = Parse-Dtd $edid $o
            if ($d) { $r.Dtds += $d }
        }
    }

    # блоки-расширения
    $next = 128
    while ($next + 128 -le $edid.Length) {
        $blk = $edid[$next..($next+127)]
        $next += 128
        if ($blk[0] -eq 0x70) { $r.DisplayIdPresent = $true; continue }
        if ($blk[0] -ne 0x02) { continue }                       # интересует CTA-861
        $d = $blk[2]
        if ($d -eq 0) { $d = 127 }

        $i = 4
        while ($i -lt $d -and $i -lt 127) {
            $tag = $blk[$i] -shr 5
            $len = $blk[$i] -band 0x1F
            if ($i + $len -ge 128) { break }
            $p = if ($len -gt 0) { $blk[($i+1)..($i+$len)] } else { @() }
            switch ($tag) {
                2 { foreach ($sv in $p) { $r.Vics += ($sv -band 0x7F) } }
                3 {
                    if ($len -ge 3) {
                        $oui = $p[0] + ($p[1] * 256) + ($p[2] * 65536)
                        if ($oui -eq 0x000C03) {                 # HDMI VSDB (HDMI 1.4)
                            if ($len -ge 7) { $r.MaxTmdsMHz = $p[6] * 5 }
                        }
                        elseif ($oui -eq 0xC45DD8) {             # HF-VSDB (HDMI Forum, 2.0/2.1)
                            $r.HfVsdb = $true
                            if ($len -ge 5) { $r.HfMaxTmdsMHz = $p[4] * 5 }
                            if ($len -ge 6) { $r.ScdcPresent = (($p[5] -band 0x80) -ne 0) }
                            if ($len -ge 7) { $r.FrlRate = ($p[6] -shr 4) -band 0x0F }
                            if ($len -ge 8) { $r.Allm = (($p[7] -band 0x02) -ne 0) }
                            if ($len -ge 10) {
                                $r.VrrMin = $p[8] -band 0x3F
                                $r.VrrMax = ((($p[8] -shr 6) -band 0x03) * 256) + $p[9]
                            }
                        }
                        elseif ($oui -eq 0x00001A) {             # AMD FreeSync
                            $r.FreeSync = $true
                            if ($len -ge 6) { $r.FsMin = $p[4]; $r.FsMax = $p[5] }
                        }
                    }
                }
                7 {
                    if ($len -ge 1) {
                        switch ($p[0]) {
                            14 { for ($k=1; $k -lt $p.Count; $k++) { $r.Vics420 += ($p[$k] -band 0x7F) } }
                            15 { $r.Y420MapPresent = $true }
                        }
                    }
                }
            }
            $i += 1 + $len
        }
        # DTD в блоке-расширении
        $o = $d
        while ($o + 18 -le 127) {
            $dtd = Parse-Dtd $blk $o
            if (-not $dtd) { break }
            $r.Dtds += $dtd
            $o += 18
        }
    }
    return $r
}

# ---------------------------------------------------- 1. ОС / GPU / драйвер

Section '1. Система и видеокарта'
$os = Get-CimInstance Win32_OperatingSystem
Info ("ОС: {0}, сборка {1}, {2}" -f $os.Caption.Trim(), $os.BuildNumber, $os.OSArchitecture)

$gpus = @(Get-CimInstance Win32_VideoController | Where-Object { $_.PNPDeviceID -like 'PCI\*' -or $_.AdapterRAM })
$gpuNotes = @()
foreach ($g in $gpus) {
    $age = if ($g.DriverDate) { (New-TimeSpan -Start $g.DriverDate -End (Get-Date)).Days } else { $null }
    Info ("GPU: {0}" -f $g.Name)
    Info ("     драйвер {0} от {1:yyyy-MM-dd} (возраст ~{2} дн.)" -f $g.DriverVersion, $g.DriverDate, $age)
    if ($g.Name -match 'NVIDIA') {
        $digits = ($g.DriverVersion -replace '\.', '')
        if ($digits.Length -ge 5) {
            $nv = [double]("{0}.{1}" -f $digits.Substring($digits.Length-5,3), $digits.Substring($digits.Length-2))
            Info ("     версия драйвера NVIDIA: {0}" -f $nv)
            if ($nv -lt 460) { $gpuNotes += "Драйвер NVIDIA $nv КРИТИЧНО устарел: полноценный HDMI 2.1 (4K@120) появился в ветке R460+. Обновите с nvidia.com."; Warn $gpuNotes[-1] }
        }
        if ($g.Name -match 'GTX (9|10|16)\d\d|RTX 20\d\d') {
            $gpuNotes += "На {0} выход HDMI версии 2.0b: 4K@120 по HDMI возможен только в YCbCr 4:2:0 8 бит; полноценные 4K120/144 — лишь через DP->HDMI2.1-адаптер." -f $g.Name
            Warn $gpuNotes[-1]
        }
    }
    elseif ($g.Name -match 'AMD|Radeon') {
        if ($g.DriverDate -and $g.DriverDate.Year -lt 2021) { $gpuNotes += "Драйвер AMD старше 2021 г. — до поддержки HDMI 2.1; обновите с amd.com."; Warn $gpuNotes[-1] }
        if ($g.Name -match 'RX 5\d0\b|RX 5[5-9]00|Vega|R9|R7') {
            $gpuNotes += "{0} не имеет HDMI 2.1 (только 2.0b): аппаратный потолок 4K@60 (4K@120 лишь 4:2:0)." -f $g.Name
            Warn $gpuNotes[-1]
        }
    }
    if ($age -and $age -gt 540) { $gpuNotes += "Драйвер старше 18 месяцев — обновление желательно."; Warn $gpuNotes[-1] }
}
if (-not $gpuNotes) { Ok 'Критично устаревших драйверов не обнаружено.' }

# DisplayLink / USB-доки, растящие "виртуальные" выходы
$usbDisp = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'DisplayLink|USB.*(Display|Graphic)' })
if ($usbDisp) { Warn ("Найден USB-видеоадаптер/док: {0}. Такие устройства не дают 4K@120 — ТВ должен идти напрямую из видеокарты." -f ($usbDisp.Name -join ', ')) }

# --------------------------------------------- 2. активные мониторы и связь

Section '2. Подключённые дисплеи'
$wmiIds  = @(Get-CimInstance -Namespace root\wmi -Class WmiMonitorID -ErrorAction SilentlyContinue | Where-Object Active)
$wmiConn = @(Get-CimInstance -Namespace root\wmi -Class WmiMonitorConnectionParams -ErrorAction SilentlyContinue)

function DecodeU16($arr) { if ($arr) { -join ($arr | Where-Object { $_ } | ForEach-Object { [char]$_ }) } else { '' } }

$monitors = @()
foreach ($id in $wmiIds) {
    $name = DecodeU16 $id.UserFriendlyName
    $man  = DecodeU16 $id.ManufacturerName
    $conn = $wmiConn | Where-Object { $_.InstanceName -eq $id.InstanceName } | Select-Object -First 1
    $vot  = if ($conn) { [int64]$conn.VideoOutputTechnology } else { -1 }
    $votName = if ($VotNames.ContainsKey($vot)) { $VotNames[$vot] } else { "код $vot" }
    $monitors += [pscustomobject]@{
        Instance=$id.InstanceName; Name=$name; Man=$man; Vot=$vot; VotName=$votName
        IsHisense = ($name -match 'Hisense|55U8|U8KQ' -or $man -match 'HEC|HSN|HIS')
    }
    Info ("Дисплей: '{0}' (произв. {1}) — подключение: {2}" -f $name, $man, $votName)
}
if (-not $monitors) { Warn 'WMI не вернул активных мониторов (сессия RDP? нет дисплеев?).' }

$targets = if ($AllDisplays) { $monitors } else { @($monitors | Where-Object IsHisense) }
if (-not $targets -and $monitors) {
    Warn 'Дисплей с именем Hisense не найден — анализирую все найденные (это тоже подсказка: возможно, ТВ определился без имени или не подключён).'
    $targets = $monitors
}

foreach ($t in $targets) {
    if ($t.Vot -eq 5)       { Ok  ("'{0}': соединение HDMI (напрямую, как и нужно)." -f $t.Name) }
    elseif ($t.Vot -in 10,11,12) { Warn ("'{0}': система видит подключение как {1} — ТВ подключён НЕ напрямую HDMI-кабелем, а через переходник/док DP->HDMI. Для 4K120 нужен активный адаптер DP1.4->HDMI2.1 либо прямой HDMI из карты." -f $t.Name, $t.VotName) }
    elseif ($t.Vot -ge 0)   { Warn ("'{0}': тип подключения '{1}' — не прямой HDMI." -f $t.Name, $t.VotName) }
}

# --------------------------------------------------------- 3. EDID + разбор

Section '3. EDID телевизора'
function Get-EdidWmi($instance) {
    $mm = Get-CimInstance -Namespace root\wmi -Class WmiMonitorDescriptorMethods -ErrorAction SilentlyContinue |
          Where-Object { $_.InstanceName -eq $instance } | Select-Object -First 1
    if (-not $mm) { return $null }
    $bytes = New-Object System.Collections.Generic.List[byte]
    for ($b = 0; $b -lt 4; $b++) {
        try {
            $res = Invoke-CimMethod -InputObject $mm -MethodName WmiGetMonitorRawEEdidV1Block -Arguments @{ BlockId = [byte]$b } -ErrorAction Stop
            if ($res.BlockContent) { $bytes.AddRange([byte[]]$res.BlockContent) } else { break }
        } catch { break }
    }
    if ($bytes.Count -ge 128) { ,$bytes.ToArray() } else { $null }
}
function Get-EdidRegistry($instance) {
    # InstanceName: DISPLAY\HSNxxxx\5&...  ->  ключ реестра Enum\DISPLAY\HSNxxxx\5&...
    $parts = $instance -split '\\'
    if ($parts.Count -lt 3) { return $null }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\DISPLAY\$($parts[1])\$(($parts[2] -replace '_0$',''))\Device Parameters"
    try { ,([byte[]](Get-ItemProperty -Path $key -Name EDID -ErrorAction Stop).EDID) } catch { $null }
}

$edidResults = @{}
foreach ($t in $targets) {
    $edid = Get-EdidWmi $t.Instance
    $src = 'WMI'
    if (-not $edid) { $edid = Get-EdidRegistry $t.Instance; $src = 'реестр' }
    if (-not $edid) { Warn ("EDID для '{0}' достать не удалось ни из WMI, ни из реестра." -f $t.Name); continue }

    $e = Parse-Edid $edid
    $edidResults[$t.Instance] = $e
    Info ("--- '{0}' (EDID из {1}, {2} байт, PNP {3}) ---" -f ($(if ($e.Name) { $e.Name } else { $t.Name }), $src, $edid.Length, $e.PnpId))
    if ($e.RangeLimit) { Info ("Range Limits: {0}" -f $e.RangeLimit) }

    Info 'Детальные тайминги (DTD):'
    foreach ($d in $e.Dtds) { Info ("  {0}x{1}@{2} (pclk {3} МГц)" -f $d.W, $d.H, $d.Hz, $d.PclkMHz) }
    Info ("CTA-режимы (SVD): {0}" -f (($e.Vics | Sort-Object -Unique | ForEach-Object { VicName $_ }) -join ', '))
    if ($e.Vics420) { Info ("Режимы только 4:2:0: {0}" -f (($e.Vics420 | Sort-Object -Unique | ForEach-Object { VicName $_ }) -join ', ')) }
    if ($e.Y420MapPresent) { Info 'Есть карта 4:2:0 (часть SVD доступна и в YCbCr 4:2:0).' }
    if ($e.DisplayIdPresent) { Info 'Есть расширение DisplayID (доп. режимы, здесь не разбираются).' }

    Info ("Max TMDS clock (HDMI VSDB): {0} МГц" -f $e.MaxTmdsMHz)
    if ($e.HfVsdb) {
        Ok  ("HF-VSDB присутствует — порт объявляет себя HDMI 2.0/2.1. Max TMDS: {0} МГц, SCDC: {1}" -f $e.HfMaxTmdsMHz, $e.ScdcPresent)
        $frlTxt = if ($e.FrlRate -ge 0 -and $FrlNames.ContainsKey($e.FrlRate)) { $FrlNames[$e.FrlRate] } else { 'не указан' }
        if ($e.FrlRate -ge 3) { Ok ("Max FRL Rate: {0} — это HDMI 2.1." -f $frlTxt) }
        else { Warn ("Max FRL Rate: {0} — пропускной способности HDMI 2.1 порт сейчас НЕ объявляет." -f $frlTxt) }
        if ($e.VrrMax -gt 0) { Ok ("VRR: {0}–{1} Гц" -f $e.VrrMin, $e.VrrMax) } else { Warn 'VRR в HF-VSDB не заявлен.' }
        if ($e.Allm) { Ok 'ALLM: поддерживается.' } else { Info 'ALLM: не заявлен.' }
    } else {
        Warn 'HF-VSDB отсутствует — ТВ отдаёт этот вход как HDMI 1.4/2.0 (потолок 4K@60, а то и ниже).'
    }
    if ($e.FreeSync) { Ok ("AMD FreeSync: {0}–{1} Гц" -f $e.FsMin, $e.FsMax) }
}

# --------------------------------------- 4. режимы, доступные системе сейчас

Section '4. Режимы, доступные в системе (EnumDisplaySettingsEx)'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DispApi {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
        public ushort dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public uint dmFields;
        public int dmPositionX, dmPositionY;
        public uint dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
        public ushort dmLogPixels;
        public uint dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public uint dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)]  public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceString;
        public uint StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceKey;
    }
    [DllImport("user32.dll")] public static extern bool EnumDisplaySettingsEx(string dev, int mode, ref DEVMODE dm, int flags);
    [DllImport("user32.dll")] public static extern bool EnumDisplayDevices(string dev, uint num, ref DISPLAY_DEVICE dd, uint flags);
}
'@ -ErrorAction SilentlyContinue

$sysModes = @{}    # instancePnp -> список режимов
$currModes = @{}
for ($ai = 0u; $ai -lt 16; $ai++) {
    $ad = New-Object DispApi+DISPLAY_DEVICE; $ad.cb = [Runtime.InteropServices.Marshal]::SizeOf($ad)
    if (-not [DispApi]::EnumDisplayDevices($null, $ai, [ref]$ad, 0)) { break }
    if (($ad.StateFlags -band 1) -eq 0) { continue }             # не активен
    $md = New-Object DispApi+DISPLAY_DEVICE; $md.cb = [Runtime.InteropServices.Marshal]::SizeOf($md)
    $monPnp = ''
    if ([DispApi]::EnumDisplayDevices($ad.DeviceName, 0, [ref]$md, 0)) {
        if ($md.DeviceID -match '\\([A-Z]{3}[0-9A-F]{4})') { $monPnp = $Matches[1] }
    }

    $dm = New-Object DispApi+DEVMODE; $dm.dmSize = [Runtime.InteropServices.Marshal]::SizeOf($dm)
    if ([DispApi]::EnumDisplaySettingsEx($ad.DeviceName, -1, [ref]$dm, 0)) {
        $currModes[$monPnp] = "{0}x{1}@{2}" -f $dm.dmPelsWidth, $dm.dmPelsHeight, $dm.dmDisplayFrequency
    }
    $list = New-Object System.Collections.Generic.List[object]
    $i = 0
    while ($true) {
        $dm = New-Object DispApi+DEVMODE; $dm.dmSize = [Runtime.InteropServices.Marshal]::SizeOf($dm)
        if (-not [DispApi]::EnumDisplaySettingsEx($ad.DeviceName, $i, [ref]$dm, 0)) { break }
        $list.Add([pscustomobject]@{ W=$dm.dmPelsWidth; H=$dm.dmPelsHeight; Hz=$dm.dmDisplayFrequency })
        $i++
    }
    $sysModes[$monPnp] = @($list | Sort-Object W,H,Hz -Unique)
    Info ("{0} ('{1}', {2}): текущий режим {3}" -f $ad.DeviceName, $md.DeviceString, $monPnp, $currModes[$monPnp])
    $top = $sysModes[$monPnp] | Where-Object { $_.Hz -ge 100 -or ($_.W -ge 2560 -and $_.Hz -ge 60) }
    Info ("  режимы >=100 Гц / >=1440p: {0}" -f $(if ($top) { ($top | ForEach-Object { "{0}x{1}@{2}" -f $_.W,$_.H,$_.Hz }) -join ', ' } else { 'НЕТ' }))
}

# ------------------------------------------------------------- 5-7. вердикт

Section '5. Вердикт'
foreach ($t in $targets) {
    $pnp = ''
    if ($t.Instance -match '\\([A-Z]{3}[0-9A-F]{4})') { $pnp = $Matches[1] }
    $e = $edidResults[$t.Instance]
    if (-not $e) { Warn ("'{0}': без EDID вердикт невозможен." -f $t.Name); continue }

    $edid120 = ($e.Vics    | Where-Object { $_ -in 117,118 }).Count -gt 0 -or
               ($e.Vics420 | Where-Object { $_ -in 117,118 }).Count -gt 0 -or
               ($e.Dtds    | Where-Object { $_.W -ge 2560 -and $_.Hz -ge 100 }).Count -gt 0
    $modes = if ($pnp -and $sysModes.ContainsKey($pnp)) { $sysModes[$pnp] } else { @() }
    $sys120 = @($modes | Where-Object { ($_.W -ge 3840 -and $_.Hz -ge 100) -or ($_.W -ge 2560 -and $_.Hz -ge 100) }).Count -gt 0
    $curr = if ($pnp) { $currModes[$pnp] } else { '' }

    Write-Host ""
    Write-Host ("ИТОГ для '{0}':" -f $t.Name) -ForegroundColor Magenta
    if (-not $edid120) {
        Warn 'EDID НЕ рекламирует 120/144 Гц — ТВ отдаёт порт в режиме HDMI 2.0 (или ниже). Причина на стороне ТВ/кабеля/порта:'
        Info '  1) На ТВ не включён расширенный формат для ЭТОГО входа:'
        Info '     Настройки -> Система -> Настройки HDMI и CEC -> Формат HDMI -> «Расширенный».'
        Info '  2) Кабель не Ultra High Speed (нужен сертифицированный 48 Гбит/с).'
        Info '  3) ПК воткнут в HDMI 1/2 (у 55U8KQ полноскоростные — только HDMI 3 и HDMI 4).'
        Info '  После смены формата ТВ ПЕРЕПОДКЛЮЧИТЕ кабель или перезагрузите ПК, чтобы Windows перечитала EDID.'
    }
    elseif (-not $sys120) {
        Warn 'EDID рекламирует 120+ Гц, но система не даёт их выбрать — проблема в драйвере/видеокарте:'
        Info '  - обновите драйвер GPU начисто (DDU + свежий пакет);'
        Info '  - проверьте, что кабель идёт из дискретной карты, не из материнской платы;'
        Info '  - в панели NVIDIA/AMD создайте режим 3840x2160@120 вручную, если его нет в списке.'
    }
    else {
        Ok ("И EDID, и система поддерживают 120+ Гц. Текущий режим: {0}." -f $curr)
        if ($curr -match '@1[0-4][0-9]$|@144$|@120$') {
            Ok 'Вы уже работаете на 120+ Гц. Серые пункты меню ТВ («Режим высокой частоты», «Сверхплавное движение», «ИИ-оптимизация») — штатное поведение: в режиме «Игра»/ПК (ALLM) телевизор отключает свою обработку изображения ради задержки. Это не поломка.'
        } else {
            Warn ("Сейчас выбрано {0} — частоту можно поднять. НИЧЕГО не меняю без подтверждения." -f $curr)
            Info 'Шаги (экран мигнёт на 1-2 секунды, при чёрном экране Windows сама откатит через 15 с):'
            Info '  Параметры -> Система -> Дисплей -> Расширенные параметры дисплея -> выбрать ТВ -> Частота обновления -> 120 Гц.'
            Info 'Либо командой (выполнять только осознанно):'
            Info '  запустите этот скрипт с ключом -SetMode (не реализовано намеренно) или используйте панель NVIDIA/AMD.'
        }
    }
}

Section 'Готово'
Info 'Скрипт ничего не менял. Пришлите вывод целиком для расшифровки.'
