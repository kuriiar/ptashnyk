<#
Флешка «Пташник»: завантажує готовий образ і записує його на флешку.

УСЕ НА ВИБРАНІЙ ФЛЕШЦІ БУДЕ СТЕРТО.

Запуск однією командою у PowerShell (Git і вхід у GitHub не потрібні):

    iwr https://raw.githubusercontent.com/kuriiar/ptashnyk/main/make-usb.ps1 -OutFile $env:TEMP\make-usb.ps1 -UseBasicParsing; powershell -ExecutionPolicy Bypass -File $env:TEMP\make-usb.ps1

Що робить:
  1. питає рядок підключення Dostup (його видає ваш кабінет Dostup), номер флешки і слово ERASE;
  2. завантажує останній випуск образу (близько 1,4 ГБ) і звіряє контрольну суму SHA256;
  3. записує образ на флешку разом із рядком Dostup, читає записане назад і звіряє.

Сам образ секретів не містить. Рядок Dostup (у ньому код вашої фірми) потрапляє лише на флешку.

Папка «усе в одному» (для запису флешок на інших комп'ютерах):
  покладіть в одну папку make-usb.ps1, make-usb.cmd і файл dostup.txt із рядком Dostup.
  Тоді рядок Dostup не питається, образ завантажується в цю ж папку, а запуск - один рядок:
      C:\Proga\make-usb.cmd
  Якщо в папці вже лежать образ і ptashnyk.json, інтернет не потрібен.

Параметри (усі необов'язкові):
  -List               лише показати диски USB і вийти
  -DownloadOnly       лише завантажити й перевірити образ
  -Disk НОМЕР         номер диска-флешки (не питати)
  -Serial НОМЕР       серійний номер флешки: писати лише якщо він збігається
  -Erase              не питати слово ERASE (лише разом із -Disk; потрібен ще -DostupFile, -NoDostup або dostup.txt поруч)
  -DostupFile ШЛЯХ    файл із рядком підключення Dostup (не питати)
  -NoDostup           записати флешку без Dostup (не питати)
  -AllowBigDisk       дозволити диск USB, більший за 256 ГБ (типово такі диски не чіпаємо - це не флешки)
  -WorkDir ШЛЯХ       куди завантажити образ
  -Tag НАЗВА          узяти певний випуск, а не останній
  -Image ШЛЯХ         записати образ із цього комп'ютера (поруч має лежати ptashnyk.json)
  -OutImage ШЛЯХ      замість флешки зробити файл образу з уже вписаним рядком Dostup (для перевірки)

Приклад без запитань (для віддаленого запуску; спершу подивіться номер диска через -List):
    powershell -ExecutionPolicy Bypass -File $env:TEMP\make-usb.ps1 -Disk 1 -Erase -DostupFile C:\dostup.txt
#>
[CmdletBinding()]
param(
    [string]$Repo = 'kuriiar/ptashnyk',
    [string]$Tag = 'latest',
    [string]$WorkDir,
    [string]$Image,
    [switch]$List,
    [switch]$DownloadOnly,
    [int]$Disk = -1,
    [string]$Serial,
    [switch]$Erase,
    [string]$DostupFile,
    [switch]$NoDostup,
    [switch]$AllowBigDisk,
    [string]$OutImage,
    # сайт, на який має вести рядок Dostup (інший - лише для перевірок)
    [string]$DostupHost = 'dostup.yednamo.com',
    # службові: їх додає сам скрипт, коли перезапускає себе з правами адміністратора
    [string]$LogFile,
    [switch]$Elevated
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
# якщо вивід перехоплює інша програма (віддалений запуск) - віддаємо його в UTF-8, інакше кирилиця псується
try { if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } } catch { }

$Unattended = [bool]$Erase
$BigDiskLimit = 256GB

function Write-Log([string]$Text) {
    if ($LogFile) { try { Add-Content -LiteralPath $LogFile -Value $Text -Encoding UTF8 } catch { } }
}

function Say([string]$Text) {
    Write-Host $Text
    Write-Log $Text
}

function Wait-BeforeClose {
    if ($Elevated -and -not $Unattended) {
        Write-Host ''
        try { Read-Host 'Натисніть Enter, щоб закрити вікно' | Out-Null } catch { }
    }
}

function Stop-WithError([string]$Text) {
    Write-Host ''
    Write-Host "ПОМИЛКА: $Text" -ForegroundColor Red
    Write-Log "ПОМИЛКА: $Text"
    Write-Log 'RESULT=FAILED'
    Wait-BeforeClose
    exit 1
}

function Get-FullPath([string]$Path) {
    if (-not $Path) { return $Path }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
}

function Get-FreeBytes([string]$Path) {
    $root = [IO.Path]::GetPathRoot($Path)
    try { return (New-Object IO.DriveInfo($root)).AvailableFreeSpace } catch { return 0 }
}

function Test-IsoPresent([string]$Dir, [string]$Name, [int64]$Length) {
    if (-not $Dir) { return $false }
    $file = Join-Path $Dir $Name
    return ((Test-Path -LiteralPath $file) -and ((Get-Item -LiteralPath $file).Length -eq $Length))
}

# ---------------------------------------------------------------- Dostup
# Приймає рядок із кабінету як є:  curl -fsSL https://dostup.yednamo.com/i/КОД/linux | sudo sh
# або файл виду DOSTUP_URL=https://...  Повертає @{ Url; Mode; About } або @{ Error }.
function ConvertTo-DostupSettings([string]$Text) {
    $lines = @("$Text" -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' })
    $joined = $lines -join "`n"
    $m = [regex]::Match($joined, 'https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?/[A-Za-z0-9/_-]+')
    if (-not $m.Success) { return @{ Error = 'немає адреси виду https://.../i/КОД/linux' } }
    $url = $m.Value
    $authority = ([uri]$url).Authority
    if ($authority -ne $DostupHost) { return @{ Error = "адреса веде на сайт «$authority», а має вести на $DostupHost" } }
    if ($url -match 'XXXX') { return @{ Error = 'це зразок із XXXX, а не справжній рядок' } }
    $mode = ''
    $mm = [regex]::Match($joined, '(?m)^\s*DOSTUP_MODE\s*=\s*(full|observe)\s*$')
    if ($mm.Success) { $mode = $mm.Groups[1].Value }
    $codeLen = 0
    $cm = [regex]::Match($url, '/i/([^/]+)/')
    if ($cm.Success) { $codeLen = $cm.Groups[1].Value.Length }
    return @{ Url = $url; Mode = $mode; About = "сайт $authority, код із $codeLen знаків" }
}

function Read-Secret([string]$Prompt) {
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

function Get-DostupSettings {
    if ($NoDostup) { return $null }
    if ($DostupFile) {
        if (-not (Test-Path -LiteralPath $DostupFile)) { Stop-WithError "немає файла з рядком Dostup: $DostupFile. Нічого не змінено." }
        $s = ConvertTo-DostupSettings ([IO.File]::ReadAllText($DostupFile))
        if ($s.Error) { Stop-WithError "файл $DostupFile не підходить: $($s.Error). Нічого не змінено." }
        return $s
    }
    if ($Unattended) { Stop-WithError 'у режимі без запитань (-Erase) вкажіть -DostupFile ФАЙЛ або -NoDostup. Нічого не змінено.' }
    Say ''
    Say 'Dostup (віддалена підтримка)'
    Say '  Вставте рядок підключення Linux із вашого кабінету Dostup - як є, наприклад:'
    Say '      curl -fsSL https://dostup.yednamo.com/i/XXXX-XXXX-XXXX/linux | sudo sh'
    Say '  Він запишеться лише на флешку. Те, що ви вводите, на екрані не показується.'
    Say '  Просто Enter - флешка без Dostup.'
    for ($try = 1; $try -le 5; $try++) {
        $text = Read-Secret 'Рядок підключення Dostup'
        if (-not "$text".Trim()) {
            $a = Read-Host 'Рядок порожній. Записати флешку БЕЗ Dostup? Введіть y (так) або Enter, щоб увести рядок ще раз'
            if ("$a".Trim() -match '^(y|yes|т|так)$') { return $null }
            continue
        }
        $s = ConvertTo-DostupSettings $text
        $text = $null
        if ($s.Error) { Say "  Не підходить: $($s.Error). Спробуйте ще раз."; continue }
        return $s
    }
    Stop-WithError 'рядок підключення Dostup не введено. Нічого не змінено.'
}

# Блок налаштувань флешки: позначка з образу + рядок Dostup, доповнені до розміру блоку.
function New-SlotBytes($Manifest, $Settings) {
    $text = "$($Manifest.conf_marker)`nDOSTUP_URL=$($Settings.Url)`n"
    if ($Settings.Mode) { $text += "DOSTUP_MODE=$($Settings.Mode)`n" }
    $bytes = [Text.Encoding]::ASCII.GetBytes($text)
    $size = [int]$Manifest.conf_size
    if ($bytes.Length -gt $size) { Stop-WithError 'рядок Dostup задовгий для блоку налаштувань. Нічого не змінено.' }
    $slot = New-Object byte[] $size
    for ($i = 0; $i -lt $size; $i++) { $slot[$i] = 10 }
    [Array]::Copy($bytes, $slot, $bytes.Length)
    return , $slot
}

# ---------------------------------------------------------------- диски
function Get-UsbDisks {
    return @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem -and $_.Size -gt 0 } | Sort-Object Number)
}

function Show-UsbDisks($Disks) {
    foreach ($d in $Disks) {
        $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object {
                $v = Get-Volume -DriveLetter $_.DriveLetter -ErrorAction SilentlyContinue
                if ($v -and $v.FileSystemLabel) { "$($_.DriveLetter): «$($v.FileSystemLabel)»" } else { "$($_.DriveLetter):" }
            }) -join ', '
        if (-not $vols) { $vols = '-' }
        Say ("  диск {0}: {1}, {2} ГБ, серійний {3}, томи: {4}" -f $d.Number, $d.FriendlyName,
            [math]::Round($d.Size / 1GB, 1), ("$($d.SerialNumber)".Trim()), $vols)
    }
}

# ---------------------------------------------------------------- копіювання образу з блоком налаштувань
# Читає образ, вписує блок налаштувань у його місце і пише в $Dest. Повертає SHA256 записаного.
# $FirstChunkLast: перший блок (у ньому таблиця розділів) пишеться останнім - доки його немає,
# Windows не бачить на флешці томів і не блокує запис у їхні сектори.
function Copy-ImagePatched {
    param([string]$Source, [IO.Stream]$Dest, [int64]$Length, [byte[]]$Slot, [int64]$SlotOffset, [bool]$FirstChunkLast)
    $chunk = 4MB
    $sha = [Security.Cryptography.SHA256]::Create()
    $src = [IO.File]::OpenRead($Source)
    try {
        $buf = New-Object byte[] $chunk
        $first = $null
        $pos = [int64]0
        $lastShown = 0
        while ($pos -lt $Length) {
            $want = [int][math]::Min([int64]$chunk, $Length - $pos)
            $n = 0
            while ($n -lt $want) {
                $r = $src.Read($buf, $n, $want - $n)
                if ($r -le 0) { break }
                $n += $r
            }
            if ($n -ne $want) { throw 'файл образу коротший, ніж має бути.' }
            if ($Slot) {
                $a = [math]::Max($pos, $SlotOffset)
                $b = [math]::Min($pos + $n, $SlotOffset + $Slot.Length)
                if ($a -lt $b) { [Array]::Copy($Slot, [int]($a - $SlotOffset), $buf, [int]($a - $pos), [int]($b - $a)) }
            }
            [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
            # запис на диск іде цілими секторами по 512 байтів
            $w = [int]([math]::Ceiling($n / 512) * 512)
            if ($w -gt $n) { [Array]::Clear($buf, $n, $w - $n) }
            if ($pos -eq 0 -and $FirstChunkLast) {
                $first = New-Object byte[] $w
                [Array]::Copy($buf, $first, $w)
                $Dest.Position = [int64]$w
            }
            else {
                $Dest.Write($buf, 0, $w)
            }
            $pos += $n
            $pct = [int](100 * $pos / $Length)
            if ($pct -ne $lastShown -and $pct % 10 -eq 0) { Say "  записано $pct %"; $lastShown = $pct }
        }
        $Dest.Flush()
        if ($first) {
            $Dest.Position = 0
            $Dest.Write($first, 0, $first.Length)
            $Dest.Flush()
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLower()
    }
    finally {
        $src.Close()
    }
}

function Get-StreamHash([IO.Stream]$Stream, [int64]$Length) {
    $chunk = 4MB
    $sha = [Security.Cryptography.SHA256]::Create()
    $buf = New-Object byte[] $chunk
    $Stream.Position = 0
    $left = $Length
    while ($left -gt 0) {
        $want = [int][math]::Min([int64]$chunk, [int64]([math]::Ceiling($left / 512) * 512))
        $got = 0
        while ($got -lt $want) {
            $r = $Stream.Read($buf, $got, $want - $got)
            if ($r -le 0) { break }
            $got += $r
        }
        if ($got -le 0) { break }
        $use = [int][math]::Min([int64]$got, $left)
        [void]$sha.TransformBlock($buf, 0, $use, $null, 0)
        $left -= $use
    }
    [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
    return ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLower()
}

try {
    $WorkDir = Get-FullPath $WorkDir
    $Image = Get-FullPath $Image
    $OutImage = Get-FullPath $OutImage
    $DostupFile = Get-FullPath $DostupFile
    foreach ($name in 'WorkDir', 'Image', 'OutImage', 'DostupFile') {
        if ($PSBoundParameters.ContainsKey($name)) { $PSBoundParameters[$name] = (Get-Variable -Name $name -ValueOnly) }
    }

    # Папка «усе в одному»: якщо поруч із програмкою лежить dostup.txt (або ptashnyk.json),
    # рядок Dostup береться з dostup.txt, а образ тримається в цій самій папці.
    $kitDir = "$PSScriptRoot"
    $kitDostup = ''
    $kitManifest = ''
    if ($kitDir) { $kitDostup = Join-Path $kitDir 'dostup.txt'; $kitManifest = Join-Path $kitDir 'ptashnyk.json' }
    $kitMode = [bool]($kitDir -and ((Test-Path -LiteralPath $kitDostup) -or (Test-Path -LiteralPath $kitManifest)))
    $dostupFromKit = $false
    if ($kitMode -and -not $DostupFile -and -not $NoDostup -and (Test-Path -LiteralPath $kitDostup)) {
        $DostupFile = $kitDostup
        $dostupFromKit = $true
    }

    if ($Erase -and $Disk -lt 0) { Stop-WithError '-Erase працює лише разом із -Disk НОМЕР. Нічого не змінено.' }
    if ($DostupFile -and $NoDostup) { Stop-WithError 'вкажіть щось одне: -DostupFile або -NoDostup. Нічого не змінено.' }
    if ($Erase -and -not $OutImage -and -not $DostupFile -and -not $NoDostup) {
        Stop-WithError 'у режимі без запитань (-Erase) вкажіть -DostupFile ФАЙЛ або -NoDostup. Нічого не змінено.'
    }

    Write-Host 'Флешка «Пташник»: завантаження образу і запис на флешку (версія програмки 16.12.2026-3)'
    Write-Host ''

    # ------------------------------------------------------------ лише перелік дисків
    if ($List) {
        $usb = @(Get-UsbDisks)
        if ($usb.Count -eq 0) { Say 'Дисків USB (флешок) не знайдено.' }
        else { Say 'Диски USB цього комп''ютера:'; Show-UsbDisks $usb }
        exit 0
    }

    # ------------------------------------------------------------ права адміністратора
    $needDisk = -not ($DownloadOnly -or $OutImage)
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($needDisk -and -not $isAdmin) {
        if (-not $PSCommandPath) { Stop-WithError 'запускайте скрипт із файла - командою з інструкції.' }
        $log = Join-Path $env:TEMP ('ptashnyk-make-usb-{0}.log' -f $PID)
        Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
        $argText = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
        foreach ($k in @($PSBoundParameters.Keys)) {
            if ($k -eq 'LogFile' -or $k -eq 'Elevated') { continue }
            $v = $PSBoundParameters[$k]
            if ($v -is [switch]) { if ($v.IsPresent) { $argText += " -$k" } }
            else { $argText += ' -{0} "{1}"' -f $k, $v }
        }
        $argText += ' -Elevated -LogFile "{0}"' -f $log
        Write-Host 'Запис на флешку потребує прав адміністратора.'
        Write-Host 'Зараз Windows попросить дозволу - натисніть «Так». Далі все відбувається в новому вікні.'
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argText -Wait
        }
        catch {
            Stop-WithError "дозвіл адміністратора не надано ($($_.Exception.Message)). Нічого не змінено."
        }
        $result = ''
        if (Test-Path -LiteralPath $log) { $result = (Get-Content -LiteralPath $log -Encoding UTF8 | Select-Object -Last 1) }
        Write-Host ''
        if ($result -eq 'RESULT=OK') {
            Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -match '^(ОБРАНО|SHA256|Dostup)' } | ForEach-Object { Write-Host "  $_" }
            Write-Host 'Готово: флешку записано й перевірено. Її можна виймати.' -ForegroundColor Green
            Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
            exit 0
        }
        Write-Host 'Флешку НЕ записано (запис скасовано або сталася помилка).' -ForegroundColor Yellow
        if (Test-Path -LiteralPath $log) { Write-Host "Журнал: $log" }
        exit 1
    }
    if ($Elevated) { try { $Host.UI.RawUI.WindowTitle = 'Пташник: запис флешки' } catch { } }

    # ------------------------------------------------------------ 1. опис образу
    if ($Tag -eq 'latest') { $baseUrl = "https://github.com/$Repo/releases/latest/download" }
    else { $baseUrl = "https://github.com/$Repo/releases/download/$Tag" }
    if ($Image) {
        if (-not (Test-Path -LiteralPath $Image)) { Stop-WithError "немає файла образу: $Image" }
        $manifestPath = Join-Path (Split-Path -Parent $Image) 'ptashnyk.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { Stop-WithError "поруч з образом немає файла опису ptashnyk.json ($manifestPath)." }
        $manifestText = [IO.File]::ReadAllText($manifestPath)
    }
    else {
        try { $manifestText = (Invoke-WebRequest -Uri "$baseUrl/ptashnyk.json" -UseBasicParsing).Content }
        catch {
            if ($kitMode -and (Test-Path -LiteralPath $kitManifest)) {
                Say 'GitHub недоступний (немає інтернету?) - беру опис образу з папки програмки.'
                $manifestText = [IO.File]::ReadAllText($kitManifest)
            }
            else { Stop-WithError "не вдалося завантажити опис образу з $baseUrl ($($_.Exception.Message)). Перевірте інтернет." }
        }
        if ($manifestText -is [byte[]]) { $manifestText = [Text.Encoding]::UTF8.GetString($manifestText) }
    }
    try { $manifest = "$manifestText" | ConvertFrom-Json } catch { Stop-WithError 'файл опису образу (ptashnyk.json) пошкоджений.' }
    $isoName = "$($manifest.iso)"
    $expected = "$($manifest.sha256)".ToLower()
    $imgLen = [int64]$manifest.size
    $slotOffset = [int64]$manifest.conf_offset
    $slotSize = [int]$manifest.conf_size
    $slotMarker = "$($manifest.conf_marker)"
    if ($isoName -notmatch '^[A-Za-z0-9._-]+\.iso$' -or $expected -notmatch '^[0-9a-f]{64}$' -or $imgLen -le 0 -or
        $slotOffset -le 0 -or $slotSize -le 0 -or $slotSize -gt 65536 -or ($slotOffset + $slotSize) -gt $imgLen -or
        ($slotOffset % 512) -ne 0 -or ($slotSize % 512) -ne 0 -or $slotMarker -notmatch '^[\x20-\x7E]{8,200}$') {
        Stop-WithError 'файл опису образу (ptashnyk.json) має неправильний вміст.'
    }
    $sizeMb = [math]::Round($imgLen / 1MB)
    Say "Образ:   $isoName, $sizeMb МБ"

    # ------------------------------------------------------------ 2. запитання: Dostup, флешка, ERASE
    $settings = $null
    $slot = $null
    $diskSerial = ''
    $diskSize = [int64]0
    if (-not $DownloadOnly) {
        $settings = Get-DostupSettings
        if ($settings) {
            $slot = New-SlotBytes $manifest $settings
            if ($dostupFromKit) { Say "Dostup:  рядок узято з файла dostup.txt поруч із програмкою ($($settings.About))" }
            else { Say "Dostup:  рядок прийнято ($($settings.About))" }
        }
        else { Say 'Dostup:  без Dostup - комп''ютери не підключатимуться до кабінету самі' }
    }
    if ($needDisk) {
        Say ''
        while ($true) {
            $usb = @(Get-UsbDisks)
            if ($usb.Count -eq 0) {
                if ($Unattended) { Stop-WithError 'диск USB (флешку) не знайдено. Нічого не змінено.' }
                Say 'Флешку (диск USB) не знайдено.'
                $a = Read-Host 'Вставте флешку і натисніть Enter (або введіть q, щоб вийти)'
                if ("$a".Trim() -eq 'q') { Stop-WithError 'скасовано. Нічого не змінено.' }
                continue
            }
            Say 'Диски USB цього комп''ютера:'
            Show-UsbDisks $usb
            if ($Disk -ge 0) { break }
            if ($usb.Count -eq 1) { $Disk = [int]$usb[0].Number; Say 'Флешка одна - номер диска не питаю.'; break }
            $answer = "$(Read-Host 'Номер диска-флешки, яку треба СТЕРТИ і записати (Enter - оновити список)')".Trim()
            if ($answer -eq '') { continue }
            if ($answer -notmatch '^\d+$') { Say 'Введіть номер диска зі списку.'; continue }
            $Disk = [int]$answer
            break
        }
        $target = $usb | Where-Object { $_.Number -eq $Disk } | Select-Object -First 1
        if (-not $target) { Stop-WithError "диск $Disk не є флешкою (диском USB) з переліку. Нічого не змінено." }
        $diskSerial = "$($target.SerialNumber)".Trim()
        $diskSize = [int64]$target.Size
        if ($Serial -and ($diskSerial -ne $Serial)) {
            Stop-WithError "серійний номер диска $Disk ($diskSerial) не збігається з указаним ($Serial). Нічого не змінено."
        }
        if ($diskSize -lt $imgLen) { Stop-WithError 'флешка менша за образ. Нічого не змінено.' }
        if ($diskSize -gt $BigDiskLimit -and -not $AllowBigDisk) {
            Stop-WithError ("диск $Disk має {0} ГБ - це схоже не на флешку, а на зовнішній диск. Якщо це справді він, додайте параметр -AllowBigDisk. Нічого не змінено." -f [math]::Round($diskSize / 1GB))
        }
        Say ''
        Say ("ОБРАНО: диск {0} - {1}, {2} ГБ, серійний {3}" -f $target.Number, $target.FriendlyName, [math]::Round($diskSize / 1GB, 1), $diskSerial)
        Say 'УСІ ДАНІ НА ЦЬОМУ ДИСКУ БУДЕ ЗНИЩЕНО.'
        if ($Erase) { Say 'Режим без запитань (-Erase): слово підтвердження не питається.' }
        else {
            $word = Read-Host 'Щоб продовжити, введіть слово ERASE'
            if ($word -cne 'ERASE') { Stop-WithError 'слово підтвердження не введено. Нічого не змінено.' }
        }
        Say ''
    }

    # ------------------------------------------------------------ 3. образ: завантаження і контрольна сума
    if ($Image) { $iso = $Image }
    else {
        $need = $imgLen + 200MB
        if ($OutImage) { $need += $imgLen }
        if (-not $WorkDir -and $kitMode) {
            # образ лежить (або ляже) поруч із програмкою, якщо він там уже є або там досить місця
            if ((Test-IsoPresent $kitDir $isoName $imgLen) -or ((Get-FreeBytes $kitDir) -ge ($need + 3GB))) { $WorkDir = $kitDir }
            else { Say 'У папці програмки замало місця для образу - образ буде на диску, де місця найбільше.' }
        }
        if (-not $WorkDir) {
            $WorkDir = Join-Path $env:USERPROFILE 'Downloads\ptashnyk-usb'
            # якщо на диску з папкою «Завантаження» після образу лишилося б менше 3 ГБ - беремо диск, де місця найбільше
            if ((Get-FreeBytes $WorkDir) -lt ($need + 3GB)) {
                $best = [IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady } |
                    Sort-Object AvailableFreeSpace -Descending | Select-Object -First 1
                if ($best -and $best.AvailableFreeSpace -ge $need) { $WorkDir = Join-Path $best.RootDirectory.FullName 'ptashnyk-usb' }
            }
        }
        if (-not (Test-IsoPresent $WorkDir $isoName $imgLen) -and (Get-FreeBytes $WorkDir) -lt $need) {
            Stop-WithError "для образу потрібно $([math]::Round($need / 1GB, 1)) ГБ вільного місця. Звільніть місце або вкажіть іншу папку параметром -WorkDir. Нічого не змінено."
        }
        New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
        $iso = Join-Path $WorkDir $isoName
        Say "Папка:   $WorkDir"
    }

    function Test-Image {
        if (-not (Test-Path -LiteralPath $iso)) { return $false }
        if ((Get-Item -LiteralPath $iso).Length -ne $imgLen) { return $false }
        Say 'Перевіряю контрольну суму образу (хвилина-дві)...'
        return ((Get-FileHash -LiteralPath $iso -Algorithm SHA256).Hash.ToLower() -eq $expected)
    }

    if ($Image) {
        if (-not (Test-Image)) { Stop-WithError 'образ не відповідає файлу опису ptashnyk.json (розмір або контрольна сума). Нічого не змінено.' }
    }
    elseif (Test-Image) {
        Say 'Образ уже завантажено раніше, контрольна сума збігається.'
    }
    else {
        $part = "$iso.$($expected.Substring(0, 8)).part"
        if ((Test-Path -LiteralPath $part) -and ((Get-Item -LiteralPath $part).Length -gt $imgLen)) { Remove-Item -LiteralPath $part -Force }
        if (-not ((Test-Path -LiteralPath $part) -and ((Get-Item -LiteralPath $part).Length -eq $imgLen))) {
            Say "Завантажую образ, $sizeMb МБ..."
            $url = "$baseUrl/$isoName"
            $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
            if ($curl) {
                # -C - : якщо завантаження обірвалось, наступний запуск продовжить з того самого місця
                & $curl.Source -L --fail --retry 5 --retry-delay 5 -C - -o $part $url
                if ($LASTEXITCODE -ne 0) { Stop-WithError "завантаження не вдалося (код curl $LASTEXITCODE). Перевірте інтернет і запустіть ще раз - воно продовжиться. Нічого не змінено." }
            }
            else {
                try { Invoke-WebRequest -Uri $url -OutFile $part -UseBasicParsing }
                catch { Stop-WithError "завантаження не вдалося ($($_.Exception.Message)). Нічого не змінено." }
            }
        }
        Remove-Item -LiteralPath $iso -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $part -Destination $iso
        if (-not (Test-Image)) {
            Remove-Item -LiteralPath $iso -Force -ErrorAction SilentlyContinue
            Stop-WithError 'контрольна сума завантаженого образу НЕ збігається. Файл видалено; запустіть ще раз. Нічого не змінено.'
        }
        Say 'Образ завантажено, контрольна сума збігається.'
    }
    Say "SHA256:  $expected"
    Say "Файл:    $iso"

    if ($DownloadOnly) {
        Say ''
        Say 'Готово: образ завантажено й перевірено. На флешку нічого не записано (параметр -DownloadOnly).'
        Write-Log 'RESULT=OK'
        exit 0
    }

    # блок налаштувань в образі має бути саме там, де сказано в описі
    if ($slot) {
        $markerBytes = [Text.Encoding]::ASCII.GetBytes($slotMarker)
        $probe = New-Object byte[] $markerBytes.Length
        $fs = [IO.File]::OpenRead($iso)
        try { $fs.Position = $slotOffset; [void]$fs.Read($probe, 0, $probe.Length) } finally { $fs.Close() }
        if ([BitConverter]::ToString($probe) -ne [BitConverter]::ToString($markerBytes)) {
            Stop-WithError 'образ і його опис не узгоджені (блок налаштувань не на своєму місці). Нічого не змінено.'
        }
    }

    # ------------------------------------------------------------ 4а. файл образу замість флешки (для перевірки)
    if ($OutImage) {
        if ($OutImage -eq $iso) { Stop-WithError '-OutImage має бути іншим файлом, ніж сам образ.' }
        Say "Записую образ у файл $OutImage ..."
        $dst = New-Object IO.FileStream($OutImage, [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 4MB)
        try {
            $writtenHash = Copy-ImagePatched -Source $iso -Dest $dst -Length $imgLen -Slot $slot -SlotOffset $slotOffset -FirstChunkLast $false
            $dst.Flush()
            $readHash = Get-StreamHash $dst $imgLen
        }
        finally { $dst.Close() }
        if ($readHash -ne $writtenHash) { Stop-WithError 'записаний файл не збігається з тим, що записувалось.' }
        Say "SHA256 файла: $readHash"
        if ($slot) { Say 'УВАГА: у цьому файлі - рядок Dostup із кодом фірми. Нікому його не передавайте.' }
        Say 'Готово.'
        Write-Log 'RESULT=OK'
        exit 0
    }

    # ------------------------------------------------------------ 4б. запис на флешку
    # флешку могли вийняти або замінити, поки завантажувався образ, - звіряємо ще раз
    $diskNow = Get-Disk -Number $Disk -ErrorAction SilentlyContinue
    if (-not $diskNow -or $diskNow.BusType -ne 'USB' -or $diskNow.IsBoot -or $diskNow.IsSystem -or
        ("$($diskNow.SerialNumber)".Trim() -ne $diskSerial) -or ([int64]$diskNow.Size -ne $diskSize)) {
        Stop-WithError "диск $Disk змінився, поки готувався образ (флешку вийняли або замінили). Нічого не змінено; запустіть ще раз."
    }

    Say 'Стираю таблицю розділів флешки...'
    if ($diskNow.PartitionStyle -ne 'RAW') {
        Clear-Disk -Number $Disk -RemoveData -RemoveOEM -Confirm:$false
    }
    Start-Sleep -Seconds 2

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class PtashnykRawDisk {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec,
        uint disposition, uint flags, IntPtr template);
}
'@
    $GENERIC_READ = [uint32]2147483648
    $GENERIC_WRITE = [uint32]1073741824
    $path = "\\.\PhysicalDrive$Disk"

    Say "Записую образ на $path ..."
    $handle = [PtashnykRawDisk]::CreateFile($path, ($GENERIC_READ -bor $GENERIC_WRITE), 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
    if ($handle.IsInvalid) { Stop-WithError "не вдалося відкрити $path (код $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))." }
    $dst = New-Object System.IO.FileStream($handle, [System.IO.FileAccess]::ReadWrite, 4MB)
    try {
        $writtenHash = Copy-ImagePatched -Source $iso -Dest $dst -Length $imgLen -Slot $slot -SlotOffset $slotOffset -FirstChunkLast $true
        Say 'Перевіряю записане (читаю з флешки і звіряю контрольну суму)...'
        $readHash = Get-StreamHash $dst $imgLen
    }
    finally {
        $dst.Close()
        $handle.Close()
    }

    if (-not $slot -and $writtenHash -ne $expected) { Stop-WithError 'образ змінився під час запису. Флешка непридатна, повторіть запис.' }
    Say "SHA256 записаного: $writtenHash"
    Say "SHA256 з флешки:   $readHash"
    if ($readHash -ne $writtenHash) { Stop-WithError 'записане НЕ збігається з образом. Флешка непридатна, повторіть запис.' }

    try { Update-HostStorageCache } catch { }
    Say ''
    Say 'ГОТОВО: флешку записано і перевірено.'
    if ($slot) { Say 'Dostup: рядок підключення записано на флешку. На флешці - код вашої фірми: не віддавайте її стороннім.' }
    else { Say 'Dostup: флешка без рядка підключення - комп''ютери не підключатимуться до кабінету самі.' }
    Say 'У Провіднику флешка виглядатиме як маленький диск на кілька мегабайтів - так і має бути.'
    Say 'Якщо Windows запропонує відформатувати диск - ВІДМОВТЕСЯ: це нормально для завантажувальної флешки Linux.'
    Write-Log 'RESULT=OK'
    Wait-BeforeClose
    exit 0
}
catch {
    Stop-WithError $_.Exception.Message
}
