# local_weekly.ps1 - nedelnaya lokalnaya zadacha carcheck (Planirovshchik Windows).
#
# Soobrazheniya (po-russki, tekst skripta namerenno ASCII: PowerShell 5.1 ne
# lyubit kirillicu bez BOM):
#
# Oblako (GitHub Release db-latest) - ODIN istochnik pravdy. Ran'she lokalnaya
# zadacha vela svoyu kopiyu bazy, i dve linii razoshlis (avgust, noyabr 2026),
# prishlos sliyat vruchnuyu. Teper kazhdyj zapusk:
#   1. delaet datirovannyj bekap lokalnoj bazy (hranim 4 poslednih),
#   2. kachaet oblachnuyu bazu i sravnivaet nabor snimkov (collector.db_compare):
#        equal / cloud_ahead -> lokalnaya zamenyaetsya oblachnoj,
#        local_ahead         -> lokalnaya ostaetsya i potom ujdet v oblako,
#        diverged            -> NICHEGO ne trogaem, status diverged, vyhod 1
#                               (nuzhno slienie, sm. HANDOFF),
#   3. zapuskaet sborshchik poverh etoj bazy (zapasnoj kanal: 30.11.2026 oblako
#      uronilo reestr IncompleteRead, a kompyuter ego sobral),
#   4. esli poyavilis novye snimki i v Actions seychas nichego ne idet -
#      zalivaet bazu obratno v oblako (szhatuyu).
# Itog kazhdogo zapuska - collector\logs\local_status.json (ego chitaet storozh).

$ErrorActionPreference = "Continue"
$Repo   = $PSScriptRoot
Set-Location $Repo
$GhRepo = "komikagze/carcheck"
# VSE DANNYE (baza, arhiv srezov, bekapy, vremennye fajly) lezhat na diske D:
# (resheniye vladel'ca 01.12.2026). Sborshchik beret puti iz peremennyh
# CARCHECK_DB / CARCHECK_ARCHIVE (collector\config.py). Esli D: net - ostanavlivaemsya,
# a NE pishem molcha na C:.
$DataDir = "D:\carcheck"
$Db     = Join-Path $DataDir "db\carcheck.sqlite3"
$Py     = Join-Path $Repo ".venv\Scripts\python.exe"
$Backup = "D:\carcheck_backups"
$LogDir = Join-Path $Repo "collector\logs"
$Status = Join-Path $LogDir "local_status.json"
$CollLog = Join-Path $LogDir "collector.log"
$Tmp    = Join-Path $DataDir "tmp"
$env:PYTHONIOENCODING = "utf-8"
$env:CARCHECK_DB = $Db
$env:CARCHECK_ARCHIVE = Join-Path $DataDir "archive"

New-Item -ItemType Directory -Force $LogDir | Out-Null
if (-not (Test-Path "D:\")) {
    "{0} [local_weekly] D: drive not found, aborting" -f (Get-Date -Format s) | Add-Content (Join-Path $LogDir "local_weekly.log")
    '{"result":"failed","detail":"D: drive not found"}' | Set-Content -Path $Status -Encoding ASCII
    exit 1
}
New-Item -ItemType Directory -Force $Backup, (Split-Path $Db), $env:CARCHECK_ARCHIVE | Out-Null

function Log($msg) {
    $line = "{0} [local_weekly] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line
    Add-Content -Path (Join-Path $LogDir "local_weekly.log") -Value $line
}

$script:info = [ordered]@{
    time = (Get-Date).ToString("s"); result = "unknown"; detail = ""
    verdict = ""; snapshots_before = $null; snapshots_after = $null
    new_snapshots = 0; collector_errors = 0; uploaded = $false
}

function Finish($result, $detail, $code) {
    $script:info.result = $result
    $script:info.detail = $detail
    $script:info.finished = (Get-Date).ToString("s")
    ($script:info | ConvertTo-Json) | Set-Content -Path $Status -Encoding ASCII
    Log "RESULT=$result $detail"
    Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
    exit $code
}

function SnapshotCount($path) {
    $n = & $Py -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute('select count(*) from snapshots where row_count>0').fetchone()[0])" $path
    return [int]$n
}

function GunzipFile($src, $dst) {
    $in = [IO.File]::OpenRead($src)
    $gs = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
    $out = [IO.File]::Create($dst)
    try { $gs.CopyTo($out) } finally { $out.Close(); $gs.Close(); $in.Close() }
}

function GzipFile($src, $dst) {
    $in = [IO.File]::OpenRead($src)
    $out = [IO.File]::Create($dst)
    $gs = New-Object IO.Compression.GZipStream($out, [IO.Compression.CompressionLevel]::Optimal)
    try { $in.CopyTo($gs) } finally { $gs.Close(); $out.Close(); $in.Close() }
}

try {
    Log "=== start ==="
    if (-not (Test-Path $Py)) { Finish "failed" "no python at $Py" 1 }

    # 0. Svezhij kod (tam lezhat ispravleniya sborshchika).
    & git pull --ff-only origin main | Out-Null
    if ($LASTEXITCODE -ne 0) { Log "WARN git pull ne udalsya, rabotayu na tekushchem kode" }

    # 1. Bekap lokalnoj bazy.
    if (Test-Path $Db) {
        $dst = Join-Path $Backup ("carcheck_{0}_local.sqlite3" -f (Get-Date -Format yyyyMMdd))
        Copy-Item $Db $dst -Force
        Get-ChildItem $Backup -Filter "carcheck_????????_local.sqlite3" |
            Sort-Object Name -Descending | Select-Object -Skip 4 | Remove-Item -Force
        Log "backup: $dst"
    }

    # 2. Oblachnaya baza + sravnenie.
    $canUpload = $false
    Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $Tmp | Out-Null
    $gz = Join-Path $Tmp "carcheck.sqlite3.gz"
    $cloud = Join-Path $Tmp "cloud.sqlite3"
    & gh release download db-latest --repo $GhRepo --pattern carcheck.sqlite3.gz --dir $Tmp --clobber
    $haveCloud = ($LASTEXITCODE -eq 0) -and (Test-Path $gz)
    if ($haveCloud) {
        GunzipFile $gz $cloud
        Remove-Item $gz -Force
        $qc = & $Py -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute('pragma quick_check').fetchone()[0])" $cloud
        if ($qc -ne "ok") { Log "WARN cloud DB failed quick_check ($qc), ignoring it"; $haveCloud = $false }
    } else {
        Log "WARN cannot download cloud DB, working on local copy without upload"
    }

    if ($haveCloud -and (Test-Path $Db)) {
        $verdict = (& $Py -m collector.db_compare $Db $cloud | Select-Object -First 1)
        $script:info.verdict = $verdict
        Log "compare local vs cloud: $verdict"
        switch ($verdict) {
            "diverged"    { Finish "diverged" "local and cloud lines diverged; merge needed (see HANDOFF), nothing changed" 1 }
            "local_ahead" { $canUpload = $true }
            default       { Move-Item $cloud $Db -Force; $canUpload = $true; Log "local DB replaced with cloud copy" }
        }
    } elseif ($haveCloud) {
        Move-Item $cloud $Db -Force; $canUpload = $true
        Log "no local DB, took cloud copy"
    }

    # 3. Sborshchik.
    $before = SnapshotCount $Db
    $script:info.snapshots_before = $before
    $logLinesBefore = 0
    if (Test-Path $CollLog) { $logLinesBefore = @(Get-Content $CollLog).Count }
    & $Py -u (Join-Path $Repo "collector\collector.py")
    $collExit = $LASTEXITCODE
    $after = SnapshotCount $Db
    $script:info.snapshots_after = $after
    $script:info.new_snapshots = $after - $before
    if (Test-Path $CollLog) {
        $newLines = @(Get-Content $CollLog) | Select-Object -Skip $logLinesBefore
        $script:info.collector_errors = @($newLines | Where-Object { $_ -match "\[ERROR\]" }).Count
    }
    if ($collExit -ne 0) { Finish "failed" "collector exit code $collExit" 1 }

    # 4. Obratno v oblako.
    if ($script:info.new_snapshots -gt 0 -and $canUpload) {
        $busy = 0
        foreach ($st in @("in_progress", "queued")) {
            $n = & gh run list --repo $GhRepo --workflow weekly.yml --status $st --json databaseId --jq "length"
            if ($n) { $busy += [int]$n }
        }
        if ($busy -gt 0) {
            Finish "ok_not_uploaded" "new snapshots collected but Actions run is active; will upload next time (local_ahead)" 0
        }
        $up = Join-Path $Tmp "carcheck.sqlite3.gz"
        GzipFile $Db $up
        & gh release upload db-latest $up --repo $GhRepo --clobber
        if ($LASTEXITCODE -ne 0) { Finish "failed" "release upload failed" 1 }
        $script:info.uploaded = $true
        Log "uploaded merged DB to release"
    }

    if ($script:info.collector_errors -gt 0) {
        Finish "partial" "collector logged $($script:info.collector_errors) [ERROR] lines" 1
    }
    Finish "ok" "new_snapshots=$($script:info.new_snapshots)" 0
}
catch {
    Finish "failed" ("exception: " + $_.Exception.Message) 1
}
