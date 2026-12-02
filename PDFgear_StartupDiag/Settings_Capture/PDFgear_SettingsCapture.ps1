#Requires -Version 5.1
<#
.SYNOPSIS
  PDFgear 設定の保存場所 特定ツール (変更前後の差分を取る)

.DESCRIPTION
  1. 現在の PDFgear 関連の設定ファイル・レジストリ・自動起動・タスク・サービスを記録
  2. 利用者が PDFgear の設定画面で「通知」「アップデート」をすべてオフにして PDFgear を閉じる
  3. もう一度記録し、変わった箇所 (= 設定の保存場所と値) を一覧にする

  結果は PDFgearSettings_<PC名>_<日時> フォルダと ZIP に出力します。外部送信はしません。
  このツールは読み取りのみで、設定は一切変更しません。
#>
[CmdletBinding()]
param([switch]$InventoryOnly)

$ErrorActionPreference = 'SilentlyContinue'
$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$OutDir = Join-Path $baseDir ("PDFgearSettings_{0}_{1}" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmmss'))
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$Pattern = 'pdf\s*gear|pdflauncher|pdfgear'
$TextExt = @('.json', '.xml', '.config', '.ini', '.txt', '.cfg', '.conf', '.settings', '.dat', '.yaml', '.yml', '.properties', '')

function Get-Roots {
    $roots = @()
    foreach ($base in @($env:APPDATA, $env:LOCALAPPDATA, (Join-Path (Split-Path $env:LOCALAPPDATA) 'LocalLow'), $env:ProgramData, (Join-Path $env:USERPROFILE 'Documents'))) {
        if (-not $base -or -not (Test-Path $base)) { continue }
        Get-ChildItem $base -Directory -Force | ForEach-Object {
            if ($_.Name -match $Pattern -or $_.Name -match 'gear') { $roots += $_.FullName }
            else {
                # .NET の user.config は 会社名\exe名_Url_xxx\ に置かれるため 1 階層下も見る
                Get-ChildItem $_.FullName -Directory -Force | Where-Object { $_.Name -match $Pattern } | ForEach-Object { $roots += $_.FullName }
            }
        }
    }
    foreach ($p in @("$env:ProgramFiles\PDFgear", "${env:ProgramFiles(x86)}\PDFgear")) {
        if (Test-Path $p) { $roots += $p }
    }
    return $roots | Select-Object -Unique
}

function Get-FileSnapshot($roots) {
    $snap = @{}
    foreach ($r in $roots) {
        Get-ChildItem $r -Recurse -File -Force | Where-Object { $_.Length -lt 20MB -and $_.FullName -notmatch '\\(Cache|Code Cache|GPUCache|blob_storage|EBWebView\\.*\\Cache)\\' } | ForEach-Object {
            $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA1).Hash
            $txt = $null
            if ($_.Length -lt 2MB -and ($TextExt -contains $_.Extension.ToLower())) {
                $txt = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8
            }
            $snap[$_.FullName] = [pscustomobject]@{ Path = $_.FullName; Size = $_.Length; Modified = $_.LastWriteTime; Hash = $h; Text = $txt }
        }
    }
    return $snap
}

function Get-RegSnapshot {
    $snap = @{}
    $bases = @('HKCU:\Software', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node')
    foreach ($b in $bases) {
        foreach ($top in @(Get-ChildItem $b | Where-Object { $_.PSChildName -match $Pattern -or $_.PSChildName -match 'gear' })) {
          $keys = @(Get-Item $top.PSPath) + @(Get-ChildItem $top.PSPath -Recurse)
          foreach ($key in $keys) {
            foreach ($n in $key.GetValueNames()) {
                $v = $key.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
                if ($v -is [byte[]]) { $v = ($v | ForEach-Object { $_.ToString('X2') }) -join ' ' }
                elseif ($v -is [array]) { $v = $v -join '|' }
                $snap["$($key.Name)\\$n"] = [pscustomobject]@{ Key = $key.Name; Name = $n; Kind = $key.GetValueKind($n).ToString(); Value = "$v" }
            }
          }
        }
    }
    # アンインストール情報・関連付けは対象外。自動起動 (Run) は別途記録
    return $snap
}

function Get-Inventory {
    $inv = New-Object System.Collections.Generic.List[string]
    $inv.Add("--- 自動起動 (Run / RunOnce) ---")
    foreach ($k in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                     'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run')) {
        $p = Get-ItemProperty $k
        if ($p) { $p.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' -and ("$($_.Name) $($_.Value)" -match $Pattern) } | ForEach-Object { $inv.Add("$k : $($_.Name) = $($_.Value)") } }
    }
    $inv.Add("--- スタートアップフォルダ ---")
    foreach ($d in @([Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'))) {
        Get-ChildItem $d -Force | Where-Object { $_.Name -match $Pattern } | ForEach-Object { $inv.Add($_.FullName) }
    }
    $inv.Add("--- タスクスケジューラ ---")
    Get-ScheduledTask | Where-Object { $_.TaskName -match $Pattern -or (($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ') -match $Pattern } | ForEach-Object {
        $inv.Add("$($_.TaskPath)$($_.TaskName)  状態=$($_.State)  実行=" + (($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join '; '))
    }
    $inv.Add("--- サービス ---")
    Get-CimInstance Win32_Service | Where-Object { "$($_.Name) $($_.DisplayName) $($_.PathName)" -match $Pattern } | ForEach-Object {
        $inv.Add("$($_.Name) [$($_.DisplayName)] 開始=$($_.StartMode) 状態=$($_.State) $($_.PathName)")
    }
    $inv.Add("--- 実行中のプロセス ---")
    Get-Process | Where-Object { $_.Path -match $Pattern } | ForEach-Object { $inv.Add("$($_.ProcessName) (PID $($_.Id)) $($_.Path)") }
    return $inv
}

function Save-Snapshot($files, $reg, $inv, $label) {
    $files.Values | Select-Object Path, Size, Modified, Hash | Export-Csv (Join-Path $OutDir "files_$label.csv") -NoTypeInformation -Encoding UTF8
    $reg.Values | Export-Csv (Join-Path $OutDir "registry_$label.csv") -NoTypeInformation -Encoding UTF8
    $inv | Out-File (Join-Path $OutDir "inventory_$label.txt") -Encoding UTF8
}

Start-Transcript -Path (Join-Path $OutDir 'console_log.txt') -Force | Out-Null
Write-Host "PDFgear 設定の保存場所 特定ツール" -ForegroundColor Green
Write-Host "※ 設定は変更しません (読み取りのみ)"

Write-Host ""
Write-Host "PDFgear を閉じてから Enter を押してください。" -ForegroundColor Yellow
[void](Read-Host)

$roots = Get-Roots
Write-Host "調査対象フォルダ:"; $roots | ForEach-Object { Write-Host "  $_" }
$roots | Out-File (Join-Path $OutDir 'target_folders.txt') -Encoding UTF8

Write-Host "変更前の状態を記録中..."
$f1 = Get-FileSnapshot $roots; $r1 = Get-RegSnapshot; $i1 = Get-Inventory
Save-Snapshot $f1 $r1 $i1 'before'
$i1 | ForEach-Object { Write-Host "  $_" }

if ($InventoryOnly) { Stop-Transcript | Out-Null; exit 0 }

Write-Host ""
Write-Host "=================================================================" -ForegroundColor Cyan
Write-Host " 1. PDFgear を起動し、設定画面で「通知」「アップデート」関連を" -ForegroundColor Cyan
Write-Host "    すべてオフにしてください (変更した項目をメモしておいてください)" -ForegroundColor Cyan
Write-Host " 2. PDFgear を完全に閉じてください" -ForegroundColor Cyan
Write-Host " 3. 終わったら Enter を押してください" -ForegroundColor Cyan
Write-Host "=================================================================" -ForegroundColor Cyan
[void](Read-Host)
Start-Sleep -Seconds 3

$roots2 = @($roots + (Get-Roots)) | Select-Object -Unique
Write-Host "変更後の状態を記録中..."
$f2 = Get-FileSnapshot $roots2; $r2 = Get-RegSnapshot; $i2 = Get-Inventory
Save-Snapshot $f2 $r2 $i2 'after'

# ---- 差分 ----
$rep = New-Object System.Collections.Generic.List[string]
$rep.Add("PDFgear 設定変更の差分  PC: $env:COMPUTERNAME  ユーザー: $env:USERDOMAIN\$env:USERNAME  $(Get-Date)")
$rep.Add("")
$rep.Add("■ ファイルの変化")
$changedDir = Join-Path $OutDir 'changed_files'
New-Item -ItemType Directory -Path $changedDir -Force | Out-Null
$n = 0
foreach ($k in ((@($f1.Keys) + @($f2.Keys)) | Select-Object -Unique | Sort-Object)) {
    $a = $f1[$k]; $b = $f2[$k]
    $status = $null
    if (-not $a) { $status = '追加' } elseif (-not $b) { $status = '削除' } elseif ($a.Hash -ne $b.Hash) { $status = '変更' }
    if (-not $status) { continue }
    if ($k -match '\.(log|tmp|etl)$' -or $k -match '\\(logs?|Crashpad|EBWebView)\\') { $rep.Add("  [$status] $k  (ログ/一時ファイルのため詳細省略)"); continue }
    $n++
    $rep.Add("  [$status] $k")
    if ($b) { Copy-Item -LiteralPath $k -Destination (Join-Path $changedDir ("{0:D3}_after_{1}" -f $n, (Split-Path $k -Leaf))) -Force }
    if ($a -and $a.Text) { $a.Text | Out-File (Join-Path $changedDir ("{0:D3}_before_{1}" -f $n, (Split-Path $k -Leaf))) -Encoding UTF8 }
    if ($a -and $b -and $a.Text -and $b.Text) {
        $d = Compare-Object ($a.Text -split "`r?`n") ($b.Text -split "`r?`n")
        foreach ($x in $d) { $rep.Add(("      {0} {1}" -f $(if ($x.SideIndicator -eq '=>') { '変更後:' } else { '変更前:' }), $x.InputObject.Trim())) }
    }
}
$rep.Add("")
$rep.Add("■ レジストリの変化")
foreach ($k in ((@($r1.Keys) + @($r2.Keys)) | Select-Object -Unique | Sort-Object)) {
    $a = $r1[$k]; $b = $r2[$k]
    if (-not $a) { $rep.Add("  [追加] $($b.Key)  $($b.Name) ($($b.Kind)) = $($b.Value)") }
    elseif (-not $b) { $rep.Add("  [削除] $($a.Key)  $($a.Name) = $($a.Value)") }
    elseif ($a.Value -ne $b.Value) { $rep.Add("  [変更] $($a.Key)  $($a.Name) ($($b.Kind)): $($a.Value) → $($b.Value)") }
}
$rep.Add("")
$rep.Add("■ 自動起動・タスク・サービスの変化")
$d = Compare-Object @($i1) @($i2)
if ($d) { foreach ($x in $d) { $rep.Add(("  {0} {1}" -f $(if ($x.SideIndicator -eq '=>') { '変更後:' } else { '変更前:' }), $x.InputObject)) } }
else { $rep.Add("  変化なし") }
$rep.Add("")
$rep.Add("■ 現在の自動起動・タスク・サービス (変更後)")
$i2 | ForEach-Object { $rep.Add("  $_") }

$rep | Out-File (Join-Path $OutDir 'diff_summary.txt') -Encoding UTF8 -Width 500
$rep | ForEach-Object { Write-Host $_ }
Stop-Transcript | Out-Null
Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath "$OutDir.zip" -Force
Write-Host ""
Write-Host "完了: $OutDir.zip" -ForegroundColor Green
Start-Process notepad.exe (Join-Path $OutDir 'diff_summary.txt')
