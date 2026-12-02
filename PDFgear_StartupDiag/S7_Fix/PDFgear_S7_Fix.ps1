#Requires -Version 5.1
<#
.SYNOPSIS
  PDFgear 起動遅延対策 S7: exe.config に generatePublisherEvidence=false を追加する

.DESCRIPTION
  PDFgear.exe.config (と PDFLauncher.exe.config) の
    <configuration><runtime><generatePublisherEvidence enabled="false"/></runtime></configuration>
  を「無ければ追加する」だけのスクリプトです。何度実行しても結果は同じです (冪等)。
  PDFgear の更新で config が上書きされても、次回の実行 (PC起動時) で自動的に再適用されます。

  - 変更前の config は C:\ProgramData\PDFgearFix\backup に保存します
  - 実行記録は C:\ProgramData\PDFgearFix\PDFgear_S7_Fix.log に残します
  - 書き込み後に XML として読み直せない場合は自動でバックアップから戻します
  - どんな場合も終了コード 0 で終わります (スタートアップスクリプトで PC 起動を妨げないため)

.PARAMETER Mode
  Apply  : 設定を追加 (既定)
  Check  : 状態を表示するだけ (変更しない)
  Remove : 追加した設定を削除して元の状態に戻す

.PARAMETER Targets
  対象の exe 名 (既定: PDFgear.exe, PDFLauncher.exe)
#>
[CmdletBinding()]
param(
    [ValidateSet('Apply', 'Check', 'Remove')]
    [string]$Mode = 'Apply',
    [string[]]$Targets = @('PDFgear.exe', 'PDFLauncher.exe')
)

$ErrorActionPreference = 'Continue'
$Version = '1.0'
$WorkDir = Join-Path $env:ProgramData 'PDFgearFix'
$BackupDir = Join-Path $WorkDir 'backup'
$LogFile = Join-Path $WorkDir 'PDFgear_S7_Fix.log'

function Write-Log([string]$msg) {
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Mode, $msg
    Write-Host $line
    try {
        if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null }
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) {
            Move-Item $LogFile "$LogFile.old" -Force
        }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch {}
}

function Get-Gpe([xml]$xml) {
    return $xml.SelectSingleNode('/configuration/runtime/generatePublisherEvidence')
}

function Test-Applied([string]$path) {
    try {
        $x = New-Object System.Xml.XmlDocument
        $x.Load($path)
        $n = Get-Gpe $x
        return ($n -and $n.GetAttribute('enabled') -eq 'false')
    } catch { return $null }
}

try {
    $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    Write-Log "開始 v$Version  実行ユーザー: $who  PC: $env:COMPUTERNAME"

    $dirs = @("$env:ProgramFiles\PDFgear", "${env:ProgramFiles(x86)}\PDFgear") | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
    if (-not $dirs) {
        Write-Log "PDFgear のインストールフォルダが見つかりません。何もしません。"
        exit 0
    }

    foreach ($dir in $dirs) {
        foreach ($t in $Targets) {
            $exe = Join-Path $dir $t
            $cfg = "$exe.config"
            if (-not (Test-Path $exe)) { continue }
            $ver = (Get-Item $exe).VersionInfo.FileVersion

            if (-not (Test-Path $cfg)) {
                Write-Log "$cfg が存在しません (PDFgear $ver)。スキップします。"
                continue
            }

            $state = Test-Applied $cfg
            if ($null -eq $state) {
                Write-Log "$cfg を XML として読めません。安全のため変更しません。"
                continue
            }

            if ($Mode -eq 'Check') {
                Write-Log ("{0} : {1}  (PDFgear {2})" -f $cfg, $(if ($state) { '適用済み' } else { '未適用' }), $ver)
                continue
            }

            if ($Mode -eq 'Apply' -and $state) {
                Write-Log "$cfg : 適用済みのため変更なし (PDFgear $ver)"
                continue
            }
            if ($Mode -eq 'Remove' -and -not $state) {
                Write-Log "$cfg : 未適用のため変更なし (PDFgear $ver)"
                continue
            }

            # バックアップ
            if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
            $bk = Join-Path $BackupDir ('{0}.{1}.{2}.bak' -f (Split-Path $cfg -Leaf), ($ver -replace '[^\w\.]', '_'), (Get-Date -Format 'yyyyMMddHHmmss'))
            Copy-Item -LiteralPath $cfg -Destination $bk -Force

            try {
                $xml = New-Object System.Xml.XmlDocument
                $xml.PreserveWhitespace = $true
                $xml.Load($cfg)
                $root = $xml.SelectSingleNode('/configuration')
                if (-not $root) { throw "configuration 要素がありません" }

                if ($Mode -eq 'Apply') {
                    $rt = $root.SelectSingleNode('runtime')
                    if (-not $rt) { $rt = $xml.CreateElement('runtime'); [void]$root.AppendChild($rt) }
                    $gpe = $rt.SelectSingleNode('generatePublisherEvidence')
                    if (-not $gpe) {
                        $gpe = $xml.CreateElement('generatePublisherEvidence')
                        # runtime の先頭に入れる (assemblyBinding 等の既存設定はそのまま)
                        if ($rt.FirstChild) { [void]$rt.InsertBefore($gpe, $rt.FirstChild) } else { [void]$rt.AppendChild($gpe) }
                    }
                    $gpe.SetAttribute('enabled', 'false')
                } else {
                    $gpe = Get-Gpe $xml
                    if ($gpe) { [void]$gpe.ParentNode.RemoveChild($gpe) }
                }

                $xml.Save($cfg)

                # 検証: 読み直せて、期待どおりの状態か
                $after = Test-Applied $cfg
                $expected = ($Mode -eq 'Apply')
                if ($after -ne $expected) { throw "書き込み後の検証に失敗しました (状態=$after)" }
                Write-Log ("{0} : {1}しました (PDFgear {2})  バックアップ: {3}" -f $cfg, $(if ($expected) { '追加' } else { '削除' }), $ver, $bk)
            } catch {
                Copy-Item -LiteralPath $bk -Destination $cfg -Force
                Write-Log "$cfg : エラーのため元に戻しました: $($_.Exception.Message)"
            }
        }
    }
    Write-Log "終了"
} catch {
    Write-Log "予期しないエラー: $($_.Exception.Message)"
}
exit 0
