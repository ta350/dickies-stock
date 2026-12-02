#Requires -Version 5.1
<#
.SYNOPSIS
  PDFgear 起動遅延 対策の切り分けテスト (ローカル検証用)

.DESCRIPTION
  対策を 1 つずつ「適用 → 起動時間を計測 → 元に戻す」を繰り返し、
  どの対策がどれだけ効くかを比較表にまとめます。管理者で実行してください。

  シナリオ:
    S0  現状 (対策なし)
    S1  対策① 発行元証明書の失効確認 OFF            (HKCU ... Software Publishing\State = 0x23e00)
    S2  対策② 証明書取得の累積タイムアウト短縮        (HKLM Policies ChainEngine 累積 = 3秒)
    S3  対策② ルート証明書の自動更新 OFF              (HKLM Policies AuthRoot DisableRootAutoUpdate = 1)
    S4  対策② S2 + S3 の組み合わせ                    (ドメインGPOで同時に設定する想定)
    S5  対策③ 模擬: 外部ホストを即時失敗させる        (hosts に 0.0.0.0 を追記 = DNS/FW 即時失敗の模擬)
    S6  対策④ プロキシ自動検出 (WPAD) OFF             (HKCU DefaultConnectionSettings)
    S7  対策⑥ PDFgear.exe.config に generatePublisherEvidence=false (PC単位の代替案)

  変更はすべてバックアップを取り、各シナリオ終了時に元に戻します。
  途中で強制終了した場合も、次回起動時に自動で元に戻します (pending_restore.json)。

.PARAMETER Scenarios
  実行するシナリオ (既定: すべて)。例: -Scenarios S0,S1,S5

.PARAMETER Runs
  各シナリオの計測回数 (既定 3)

.PARAMETER TimeoutSec
  1回の起動を待つ最大秒数 (既定 120)

.PARAMETER ExePath
  PDFgear の実行ファイル (既定: C:\Program Files\PDFgear\PDFgear.exe / 自動検出)

.PARAMETER RestoreOnly
  前回中断時の変更を元に戻すだけで終了します。
#>
[CmdletBinding()]
param(
    [string[]]$Scenarios = @('S0', 'S1', 'S2', 'S3', 'S4', 'S5', 'S6', 'S7'),
    [int]$Runs = 3,
    [int]$TimeoutSec = 120,
    [string]$ExePath = "",
    [switch]$RestoreOnly
)

$ErrorActionPreference = 'Continue'
$ToolVersion = '1.0'
$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$PendingFile = Join-Path $baseDir 'pending_restore.json'
$BackupDir = Join-Path $baseDir 'isolation_backup'

# ------------------------------------------------------------
# 管理者チェック
# ------------------------------------------------------------
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $IsAdmin) {
    Write-Host "このツールは管理者として実行してください (3_IsolationTest_Admin.bat)。" -ForegroundColor Red
    exit 1
}

# ------------------------------------------------------------
# バックアップ / 復元
# ------------------------------------------------------------
$script:Pending = New-Object System.Collections.ArrayList

function Save-Pending {
    if ($script:Pending.Count -gt 0) {
        ConvertTo-Json -InputObject @($script:Pending) -Depth 6 | Out-File -FilePath $PendingFile -Encoding UTF8
    } elseif (Test-Path $PendingFile) {
        Remove-Item $PendingFile -Force
    }
}

function Backup-Reg([string]$Path, [string]$Name) {
    $exists = $false; $value = $null; $kind = 'DWord'
    if (Test-Path $Path) {
        $item = Get-Item $Path
        if ($item.GetValueNames() -contains $Name) {
            $exists = $true
            $kind = $item.GetValueKind($Name).ToString()
            $raw = $item.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
            if ($kind -eq 'Binary') { $value = @($raw | ForEach-Object { [int]$_ }) } else { $value = $raw }
        }
    }
    [void]$script:Pending.Add([pscustomobject]@{ Type = 'reg'; Path = $Path; Name = $Name; Exists = $exists; Kind = $kind; Value = $value })
    Save-Pending
}

function Backup-File([string]$Path) {
    if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
    $bk = Join-Path $BackupDir ((Split-Path $Path -Leaf) + '.' + (Get-Date -Format 'yyyyMMddHHmmssfff') + '.bak')
    $exists = Test-Path $Path
    if ($exists) { Copy-Item -LiteralPath $Path -Destination $bk -Force }
    [void]$script:Pending.Add([pscustomobject]@{ Type = 'file'; Path = $Path; Backup = $bk; Exists = $exists })
    Save-Pending
}

function Restore-Entry($e) {
    if ($e.Type -eq 'reg') {
        if ($e.Exists) {
            if (-not (Test-Path $e.Path)) { New-Item -Path $e.Path -Force | Out-Null }
            if ($e.Kind -eq 'Binary') {
                $bytes = [byte[]]@($e.Value | ForEach-Object { [byte]$_ })
                Set-ItemProperty -Path $e.Path -Name $e.Name -Value $bytes -Type Binary
            } else {
                Set-ItemProperty -Path $e.Path -Name $e.Name -Value $e.Value -Type $e.Kind
            }
        } else {
            Remove-ItemProperty -Path $e.Path -Name $e.Name -ErrorAction SilentlyContinue
        }
    } elseif ($e.Type -eq 'file') {
        if ($e.Exists) { Copy-Item -LiteralPath $e.Backup -Destination $e.Path -Force }
        else { Remove-Item -LiteralPath $e.Path -Force -ErrorAction SilentlyContinue }
        if ($e.Path -like '*\drivers\etc\hosts') { & ipconfig /flushdns | Out-Null }
    }
}

function Restore-All {
    for ($i = $script:Pending.Count - 1; $i -ge 0; $i--) {
        try { Restore-Entry $script:Pending[$i] }
        catch { Write-Host "  復元失敗: $($script:Pending[$i].Path) $($_.Exception.Message)" -ForegroundColor Red }
    }
    $script:Pending.Clear()
    Save-Pending
}

# 前回中断分の復元
if (Test-Path $PendingFile) {
    Write-Host "前回中断されたテストの変更を元に戻します..." -ForegroundColor Yellow
    try {
        $prev = Get-Content $PendingFile -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in @($prev)) { [void]$script:Pending.Add($p) }
        Restore-All
        Write-Host "  元に戻しました。" -ForegroundColor Green
    } catch {
        Write-Host "  復元に失敗しました: $($_.Exception.Message)  ($PendingFile を確認してください)" -ForegroundColor Red
        exit 1
    }
}
if ($RestoreOnly) { exit 0 }

# ------------------------------------------------------------
# 準備
# ------------------------------------------------------------
if (-not $ExePath) {
    foreach ($c in @("$env:ProgramFiles\PDFgear\PDFgear.exe", "${env:ProgramFiles(x86)}\PDFgear\PDFgear.exe", "$env:LOCALAPPDATA\Programs\PDFgear\PDFgear.exe")) {
        if (Test-Path $c) { $ExePath = $c; break }
    }
}
while (-not $ExePath -or -not (Test-Path $ExePath)) {
    $ExePath = (Read-Host "PDFgear.exe のフルパスを入力してください") -replace '"', ''
}
$AppDir = Split-Path $ExePath -Parent
$AppNames = @(Get-ChildItem $AppDir -Filter '*.exe' -ErrorAction SilentlyContinue | ForEach-Object { $_.BaseName })

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$OutDir = Join-Path $baseDir ("PDFgearIsolation_{0}_{1}" -f $env:COMPUTERNAME, $stamp)
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
Start-Transcript -Path (Join-Path $OutDir 'console_log.txt') -Force | Out-Null

Write-Host "PDFgear 対策切り分けテスト v$ToolVersion" -ForegroundColor Green
Write-Host "実行ファイル: $ExePath"
Write-Host "出力先      : $OutDir"
Write-Host "シナリオ    : $($Scenarios -join ', ')   各 $Runs 回"
Write-Host "※ テスト中は PC を操作しないでください。PDFgear が自動で起動・終了します。" -ForegroundColor Yellow

# ------------------------------------------------------------
# 定数
# ------------------------------------------------------------
$KeySP     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing'
$KeyChain  = 'HKLM:\SOFTWARE\Policies\Microsoft\SystemCertificates\ChainEngine\Config'
$KeyAuth   = 'HKLM:\SOFTWARE\Policies\Microsoft\SystemCertificates\AuthRoot'
$KeyConn   = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections'
$HostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
$ConfigPath = "$ExePath.config"
$HostsTargets = @(
    'ctldl.windowsupdate.com', 'crl.microsoft.com', 'ocsp.digicert.com', 'crl3.digicert.com', 'crl4.digicert.com',
    'cacerts.digicert.com', 'ocsps.ssl.com', 'crls.ssl.com', 'cert.ssl.com',
    'api.pdfgear.com', 'www.pdfgear.com', 'analytics.google.com', 'www.google-analytics.com'
)

function Set-Dword([string]$Path, [string]$Name, [int]$Value) {
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -Path $Path -Name $Name -Value $Value -Type DWord
}
function Get-Val([string]$Path, [string]$Name) {
    $v = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
    if ($null -eq $v) { return '(未設定)' }
    if ($v -is [int] -or $v -is [uint32]) { return ('{0} (0x{0:X})' -f $v) }
    return "$v"
}
function Get-WpadOn {
    $b = (Get-ItemProperty $KeyConn -ErrorAction SilentlyContinue).DefaultConnectionSettings
    if ($b -and $b.Length -gt 8) { return (($b[8] -band 0x08) -ne 0) }
    return $null
}

# ------------------------------------------------------------
# シナリオ定義
# ------------------------------------------------------------
$Defs = [ordered]@{
    'S0' = @{
        Name  = '現状 (対策なし)'
        Apply = { }
        Check = { "State=$(Get-Val $KeySP 'State') / 累積TO=$(Get-Val $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds') / RootAutoUpdate無効=$(Get-Val $KeyAuth 'DisableRootAutoUpdate') / WPAD=$(Get-WpadOn)" }
    }
    'S1' = @{
        Name  = '対策① 失効確認OFF (HKCU State)'
        Apply = { Backup-Reg $KeySP 'State'; Set-Dword $KeySP 'State' 0x23e00 }
        Check = { "State=$(Get-Val $KeySP 'State')" }
    }
    'S2' = @{
        Name  = '対策② 累積タイムアウト3秒'
        Apply = { Backup-Reg $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds'; Set-Dword $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds' 3000 }
        Check = { "累積TO=$(Get-Val $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds')" }
    }
    'S3' = @{
        Name  = '対策② ルート証明書自動更新OFF'
        Apply = { Backup-Reg $KeyAuth 'DisableRootAutoUpdate'; Set-Dword $KeyAuth 'DisableRootAutoUpdate' 1 }
        Check = { "RootAutoUpdate無効=$(Get-Val $KeyAuth 'DisableRootAutoUpdate')" }
    }
    'S4' = @{
        Name  = '対策② S2+S3 組み合わせ'
        Apply = {
            Backup-Reg $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds'; Set-Dword $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds' 3000
            Backup-Reg $KeyAuth 'DisableRootAutoUpdate'; Set-Dword $KeyAuth 'DisableRootAutoUpdate' 1
        }
        Check = { "累積TO=$(Get-Val $KeyChain 'ChainRevAccumulativeUrlRetrievalTimeoutMilliseconds') / RootAutoUpdate無効=$(Get-Val $KeyAuth 'DisableRootAutoUpdate')" }
    }
    'S5' = @{
        Name  = '対策③模擬 hostsで外部即時失敗'
        Apply = {
            Backup-File $HostsPath
            $lines = @('', '# --- PDFgear isolation test (temporary) ---') + ($HostsTargets | ForEach-Object { "0.0.0.0 $_" })
            [System.IO.File]::AppendAllText($HostsPath, (($lines -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
            & ipconfig /flushdns | Out-Null
            $t = [Diagnostics.Stopwatch]::StartNew(); try { [void][System.Net.Dns]::GetHostAddresses('crls.ssl.com') } catch {}; $t.Stop()
            Write-Host "  確認: crls.ssl.com の名前解決 $($t.ElapsedMilliseconds) ms (即時なら hosts が有効)"
        }
        Check = {
            $ok = @(Get-Content $HostsPath -ErrorAction SilentlyContinue | Where-Object { $_ -match '^0\.0\.0\.0\s+crls\.ssl\.com' }).Count -gt 0
            "hosts追記=$ok"
        }
    }
    'S6' = @{
        Name  = '対策④ WPAD(自動検出)OFF'
        Apply = {
            Backup-Reg $KeyConn 'DefaultConnectionSettings'
            $b = (Get-ItemProperty $KeyConn -ErrorAction SilentlyContinue).DefaultConnectionSettings
            if ($b -and $b.Length -gt 8) {
                $nb = [byte[]]$b.Clone()
                $nb[8] = [byte]($nb[8] -band (-bnot 0x08))
                Set-ItemProperty -Path $KeyConn -Name 'DefaultConnectionSettings' -Value $nb -Type Binary
            }
        }
        Check = { "WPAD=$(Get-WpadOn)" }
    }
    'S7' = @{
        Name  = '対策⑥ exe.config generatePublisherEvidence=false'
        Apply = {
            Backup-File $ConfigPath
            $xml = New-Object System.Xml.XmlDocument
            $xml.PreserveWhitespace = $true
            if (Test-Path $ConfigPath) { $xml.Load($ConfigPath) } else { $xml.LoadXml('<?xml version="1.0" encoding="utf-8"?><configuration></configuration>') }
            $cfg = $xml.SelectSingleNode('/configuration')
            $rt = $cfg.SelectSingleNode('runtime')
            if (-not $rt) { $rt = $xml.CreateElement('runtime'); [void]$cfg.AppendChild($rt) }
            $gpe = $rt.SelectSingleNode('generatePublisherEvidence')
            if (-not $gpe) { $gpe = $xml.CreateElement('generatePublisherEvidence'); [void]$rt.AppendChild($gpe) }
            $gpe.SetAttribute('enabled', 'false')
            $xml.Save($ConfigPath)
        }
        Check = {
            $c = Get-Content $ConfigPath -Raw -ErrorAction SilentlyContinue
            $ok = [bool]($c -match 'generatePublisherEvidence\s+enabled="false"')
            "設定反映=$ok"
        }
    }
}

# ------------------------------------------------------------
# 計測
# ------------------------------------------------------------
function Get-App { if ($AppNames.Count) { Get-Process -Name $AppNames -ErrorAction SilentlyContinue } }

function Close-App {
    foreach ($p in @(Get-App)) { if ($p.MainWindowHandle -ne [IntPtr]::Zero) { [void]$p.CloseMainWindow() } }
    for ($i = 0; $i -lt 20; $i++) { Start-Sleep -Milliseconds 500; if (@(Get-App).Count -eq 0) { return } }
    Get-App | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
}

function Measure-Once {
    Close-App
    Start-Sleep -Seconds 2
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void](Start-Process -FilePath $ExePath -WorkingDirectory $AppDir -PassThru)
    $first = $null; $ready = $null
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        foreach ($p in @(Get-App)) {
            if ($p.MainWindowHandle -ne [IntPtr]::Zero) {
                if ($null -eq $first) { $first = [int]$sw.Elapsed.TotalMilliseconds }
                if ($p.MainWindowTitle -and $p.Responding) { $ready = [int]$sw.Elapsed.TotalMilliseconds; break }
            }
        }
        if ($null -ne $ready) { break }
        Start-Sleep -Milliseconds 200
    }
    if ($null -eq $ready) { $ready = $first }
    Start-Sleep -Seconds 1
    Close-App
    return $ready
}

function Get-Median($vals) {
    $v = @($vals | Where-Object { $null -ne $_ } | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    if ($v.Count % 2) { return $v[[int][math]::Floor($v.Count / 2)] }
    return [int](($v[$v.Count / 2 - 1] + $v[$v.Count / 2]) / 2)
}
function Fmt([object]$ms) { if ($null -eq $ms) { '(タイムアウト)' } else { '{0:N1}秒' -f ($ms / 1000.0) } }

# 起動中なら確認
if (@(Get-App).Count -gt 0) {
    $a = Read-Host "PDFgear が起動中です。終了してテストを始めますか? (Y/N)"
    if ($a -notmatch '^[yYｙＹ]') { Stop-Transcript | Out-Null; exit 0 }
}

$Rows = New-Object System.Collections.Generic.List[object]
try {
    foreach ($sid in $Scenarios) {
        $sid = $sid.ToUpper()
        if (-not $Defs.Contains($sid)) { Write-Host "不明なシナリオ: $sid" -ForegroundColor Yellow; continue }
        $d = $Defs[$sid]
        Write-Host ""
        Write-Host "=== $sid : $($d.Name) ===" -ForegroundColor Cyan
        $applyErr = ''
        try { & $d.Apply } catch { $applyErr = $_.Exception.Message }
        $before = & $d.Check
        Write-Host "  適用状態: $before"
        if ($applyErr) { Write-Host "  適用エラー: $applyErr" -ForegroundColor Red }

        $times = @()
        for ($i = 1; $i -le $Runs; $i++) {
            Write-Host ("  #{0} 計測中..." -f $i) -NoNewline
            $t = Measure-Once
            $times += $t
            Write-Host (" {0}" -f (Fmt $t))
        }
        $after = & $d.Check
        $reverted = ($sid -ne 'S0' -and $before -ne $after)
        if ($reverted) { Write-Host "  ※ 計測中に設定が変化しました (GPO等で戻された可能性): $after" -ForegroundColor Yellow }

        Restore-All
        $Rows.Add([pscustomobject]@{
            Scenario = $sid; Name = $d.Name
            Run1 = $times[0]; Run2 = $(if ($times.Count -gt 1) { $times[1] }); Run3 = $(if ($times.Count -gt 2) { $times[2] })
            AllMs = ($times -join ';'); MedianMs = (Get-Median $times)
            StateBefore = $before; StateAfter = $after; ChangedDuringTest = $reverted; ApplyError = $applyErr })
    }
}
catch { Write-Host "中断: $_" -ForegroundColor Red }
finally {
    Restore-All
    Close-App
    Write-Host ""
    Write-Host "すべての変更を元に戻しました。" -ForegroundColor Green
}

# ------------------------------------------------------------
# レポート
# ------------------------------------------------------------
$Rows | Export-Csv -Path (Join-Path $OutDir 'isolation_results.csv') -NoTypeInformation -Encoding UTF8

$baseRow = $Rows | Where-Object { $_.Scenario -eq 'S0' } | Select-Object -First 1
$baseMed = if ($baseRow) { $baseRow.MedianMs } else { $null }

$rep = New-Object System.Collections.Generic.List[string]
$rep.Add("PDFgear 対策切り分けテスト結果  (v$ToolVersion)")
$rep.Add("作成日時: $(Get-Date)   PC名: $env:COMPUTERNAME   実行ユーザー: $env:USERDOMAIN\$env:USERNAME")
$rep.Add("実行ファイル: $ExePath   計測回数: 各 $Runs 回 (中央値で判定)")
$rep.Add("")
$rep.Add("シナリオ  中央値     各回                         判定        内容")
$rep.Add("--------  ---------  ---------------------------  ----------  ----------------------------------------")
foreach ($r in $Rows) {
    $each = (($r.AllMs -split ';') | ForEach-Object { if ($_ -ne '') { Fmt ([int]$_) } else { Fmt $null } }) -join ' / '
    $verdict = ''
    if ($r.Scenario -eq 'S0') { $verdict = '基準' }
    elseif ($null -eq $baseMed -or $null -eq $r.MedianMs) { $verdict = '判定不可' }
    elseif ($r.MedianMs -le $baseMed * 0.3) { $verdict = '◎効果大' }
    elseif ($r.MedianMs -le $baseMed * 0.7) { $verdict = '○効果あり' }
    else { $verdict = '×効果なし' }
    if ($r.ApplyError) { $verdict = '適用失敗' }
    if ($r.ChangedDuringTest) { $verdict += '(要再確認)' }
    $rep.Add(("{0,-8}  {1,-9}  {2,-27}  {3,-10}  {4}" -f $r.Scenario, (Fmt $r.MedianMs), $each, $verdict, $r.Name))
}
$rep.Add("")
$rep.Add("■ 各シナリオの適用状態 (計測前 → 計測後)")
foreach ($r in $Rows) {
    $rep.Add("  $($r.Scenario): $($r.StateBefore)")
    if ($r.ChangedDuringTest) { $rep.Add("      → 計測後: $($r.StateAfter)  ※途中で変化") }
    if ($r.ApplyError) { $rep.Add("      適用エラー: $($r.ApplyError)") }
}
$rep.Add("")
$rep.Add("■ 結果の読み方 (本番展開の方法との対応)")
$rep.Add("  S1 が効く → ドメインGPO「ユーザーの構成 > 基本設定 > レジストリ」で State=0x23e00 を配布")
$rep.Add("  S2/S3/S4 が効く → ドメインGPO の「証明書パスの検証の設定」を変更 (PC全体に効く)")
$rep.Add("  S5 が効く → 社内DNSで外部名を即時失敗 / FWで外向き通信を即時拒否 (根本対策・全アプリに効く)")
$rep.Add("  S6 が効く → GPO でプロキシ自動検出を無効化")
$rep.Add("  S7 が効く → GPP「ファイル」等で PDFgear.exe.config を配布 (PDFgear 更新時に再配布が必要)")
$rep.Add("  ※ S2/S3/S4 はポリシーのレジストリを一時的に直接書き換えて模擬しています (ドメインGPOに上書きされる前に計測)。")
$rep.Add("  ※ S5 は hosts で「DNS即時失敗＋接続即時失敗」を模擬しています。実際の DNS/FW 変更と同等の効果の目安です。")

$rep | Out-File -FilePath (Join-Path $OutDir 'isolation_summary.txt') -Encoding UTF8 -Width 300
Write-Host ""
$rep | ForEach-Object { Write-Host $_ }

Stop-Transcript | Out-Null
try { Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath "$OutDir.zip" -Force } catch {}
Write-Host ""
Write-Host "結果: $OutDir" -ForegroundColor Green
Write-Host "ZIP : $OutDir.zip" -ForegroundColor Green
try { Start-Process notepad.exe (Join-Path $OutDir 'isolation_summary.txt') } catch {}
