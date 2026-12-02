#Requires -Version 5.1
<#
.SYNOPSIS
  PDFgear 起動遅延 調査ツール (オフライン環境向け / Windows 10/11)

.DESCRIPTION
  PDFgear の起動にかかる時間を計測し、遅延の原因になりやすい次の項目を自動で調べます。
    - 起動中の CPU 使用状況 (CPUが動かずに「待っている」時間があるか)
    - 起動中に PDFgear が試みたネットワーク接続 (TCP)
    - 証明書の失効確認 (CRL/OCSP) のネットワーク取得 (CAPI2 ログ ※管理者時のみ)
    - DNS 問い合わせ (DNS-Client ログ ※管理者時のみ)
    - DNS / インターネット到達のタイムアウト時間
    - プロキシ自動検出 (WPAD)、ルート証明書自動更新、Defender のクラウド保護 などの設定
    - 「失効確認OFF」にした場合に起動が速くなるかの比較テスト (一時的・終了時に元に戻します)

  結果はスクリプトと同じフォルダの PDFgearDiag_<PC名>_<日時> フォルダと ZIP に出力します。
  外部への送信は一切行いません。

.PARAMETER ExePath
  PDFgear の実行ファイルのパス。省略時は自動検出します。

.PARAMETER Runs
  計測回数 (既定 3 回)。

.PARAMETER TimeoutSec
  1回の起動を待つ最大秒数 (既定 180 秒)。

.PARAMETER SkipFixTest
  「失効確認OFF」比較テストを行いません。

.PARAMETER Yes
  確認の質問をすべて「はい」で進めます。
#>
[CmdletBinding()]
param(
    [string]$ExePath = "",
    [int]$Runs = 3,
    [int]$TimeoutSec = 180,
    [switch]$SkipFixTest,
    [switch]$Yes
)

$ErrorActionPreference = 'Continue'
$ScriptVersion = '1.1'

# ------------------------------------------------------------
# 共通
# ------------------------------------------------------------
$stamp   = Get-Date -Format 'yyyyMMdd_HHmmss'
$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$OutDir  = Join-Path $baseDir ("PDFgearDiag_{0}_{1}" -f $env:COMPUTERNAME, $stamp)
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

$Findings = New-Object System.Collections.Generic.List[string]
$Advice   = New-Object System.Collections.Generic.List[string]
$Report   = New-Object System.Collections.Generic.List[string]

function Write-Step([string]$msg) {
    Write-Host ""
    Write-Host "=== $msg ===" -ForegroundColor Cyan
}
function Add-Finding([string]$level, [string]$msg) {
    $Findings.Add("[$level] $msg")
    $color = 'Gray'
    if ($level -eq '要注意') { $color = 'Red' } elseif ($level -eq '注意') { $color = 'Yellow' }
    Write-Host "  [$level] $msg" -ForegroundColor $color
}
function Add-Advice([string]$msg) { if (-not $Advice.Contains($msg)) { $Advice.Add($msg) } }
function Add-Report([string]$line) { $Report.Add($line) }
function Save-Text([string]$name, $content) {
    $content | Out-File -FilePath (Join-Path $OutDir $name) -Encoding UTF8 -Width 500
}
function Save-Csv([string]$name, $rows) {
    $arr = @($rows | Where-Object { $null -ne $_ })
    if ($arr.Count -gt 0) {
        $arr | Export-Csv -Path (Join-Path $OutDir $name) -NoTypeInformation -Encoding UTF8
    }
}
function Ask-YesNo([string]$question) {
    if ($Yes) { return $true }
    $a = Read-Host "$question (Y/N)"
    return ($a -match '^[yYｙＹ]')
}
function Get-Avg($values) {
    $v = @($values | Where-Object { $null -ne $_ })
    if ($v.Count -eq 0) { return $null }
    return [math]::Round(($v | Measure-Object -Average).Average, 0)
}
function Fmt-Sec($ms) {
    if ($null -eq $ms) { return '(未検出)' }
    return ('{0:N1} 秒' -f ($ms / 1000.0))
}

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

Start-Transcript -Path (Join-Path $OutDir 'console_log.txt') -Force | Out-Null

Write-Host "PDFgear 起動遅延 調査ツール v$ScriptVersion" -ForegroundColor Green
Write-Host "出力先: $OutDir"
if ($IsAdmin) {
    Write-Host "管理者権限: あり (すべての調査を実行します)" -ForegroundColor Green
} else {
    Write-Host "管理者権限: なし (CAPI2/DNSログ調査は省略されます。詳しく調べるには管理者として実行してください)" -ForegroundColor Yellow
}

# ------------------------------------------------------------
# 1. システム情報
# ------------------------------------------------------------
Write-Step "1. システム情報"
$sys = New-Object System.Collections.Generic.List[string]
try {
    $os  = Get-CimInstance Win32_OperatingSystem
    $cs  = Get-CimInstance Win32_ComputerSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $sys.Add("PC名        : $env:COMPUTERNAME")
    $sys.Add("ユーザー    : $env:USERDOMAIN\$env:USERNAME  (管理者: $IsAdmin)")
    $sys.Add("OS          : $($os.Caption) $($os.Version) (Build $($os.BuildNumber))")
    $sys.Add("最終起動    : $($os.LastBootUpTime)")
    $sys.Add("ドメイン    : $($cs.Domain)  (ドメイン参加: $($cs.PartOfDomain))")
    $sys.Add("CPU         : $($cpu.Name)  論理コア: $($cs.NumberOfLogicalProcessors)")
    $sys.Add(("メモリ      : {0:N1} GB (空き {1:N1} GB)" -f ($cs.TotalPhysicalMemory / 1GB), ($os.FreePhysicalMemory * 1KB / 1GB)))
} catch { $sys.Add("システム情報取得エラー: $_") }

try {
    Get-PhysicalDisk -ErrorAction Stop | ForEach-Object {
        $sys.Add("ディスク    : $($_.FriendlyName)  種類: $($_.MediaType)  接続: $($_.BusType)")
    }
} catch {}

$netfx = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue).Release
$sys.Add(".NET Framework 4.x Release: $netfx")

$dotnetDirs = @("$env:ProgramFiles\dotnet\shared\Microsoft.WindowsDesktop.App", "$env:ProgramFiles\dotnet\shared\Microsoft.NETCore.App")
foreach ($d in $dotnetDirs) {
    if (Test-Path $d) {
        $vers = (Get-ChildItem $d -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) -join ', '
        $sys.Add(".NET ランタイム ($(Split-Path $d -Leaf)): $vers")
    }
}

$wv2Guid = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
$wv2Ver = $null
foreach ($k in @("HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\$wv2Guid",
                 "HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\$wv2Guid",
                 "HKCU:\Software\Microsoft\EdgeUpdate\Clients\$wv2Guid")) {
    $pv = (Get-ItemProperty $k -ErrorAction SilentlyContinue).pv
    if ($pv -and $pv -ne '0.0.0.0') { $wv2Ver = $pv; break }
}
$sys.Add("WebView2 Runtime: $(if ($wv2Ver) { $wv2Ver } else { '見つかりません' })")
if (-not $wv2Ver) {
    Add-Finding '注意' 'WebView2 Runtime が見つかりません。PDFgear の一部画面で必要な場合、起動時に待ち・エラーになる可能性があります。'
}

# ウイルス対策製品
try {
    $av = Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop
    foreach ($a in $av) { $sys.Add("ウイルス対策: $($a.displayName)") }
    $nonMs = @($av | Where-Object { $_.displayName -notmatch 'Defender' })
    if ($nonMs.Count -gt 0) {
        Add-Finding '情報' ("Defender 以外のウイルス対策ソフトがあります: " + (($nonMs | ForEach-Object { $_.displayName }) -join ', ') + "。起動時スキャンやクラウド照会で遅くなることがあります。")
    }
} catch {}

$sys | ForEach-Object { Write-Host "  $_" }
Save-Text 'system_info.txt' $sys

# ------------------------------------------------------------
# 2. PDFgear の場所・署名
# ------------------------------------------------------------
Write-Step "2. PDFgear の検出と署名確認"

function Find-PDFgear {
    # スタートメニュー/デスクトップのショートカット (ユーザーが実際にクリックするもの) を優先
    $lnkDirs = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
                 "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
                 [Environment]::GetFolderPath('Desktop'),
                 "$env:PUBLIC\Desktop")
    $sh = New-Object -ComObject WScript.Shell
    foreach ($d in $lnkDirs) {
        if (-not (Test-Path $d)) { continue }
        $lnks = Get-ChildItem $d -Filter '*PDFgear*.lnk' -Recurse -ErrorAction SilentlyContinue
        foreach ($l in $lnks) {
            $t = $sh.CreateShortcut($l.FullName).TargetPath
            if ($t -and $t -like '*.exe' -and (Test-Path $t) -and $t -notmatch 'unins') { return $t }
        }
    }
    # アンインストール情報
    $cands = @()
    $uninst = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $entries = Get-ItemProperty $uninst -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '*PDFgear*' }
    foreach ($e in $entries) {
        if ($e.InstallLocation) { $cands += $e.InstallLocation }
        if ($e.DisplayIcon) {
            $icon = ($e.DisplayIcon -replace '"', '') -replace ',\s*-?\d+$', ''
            if ($icon -like '*.exe' -and (Test-Path $icon) -and $icon -notmatch 'unins') { return $icon }
            $cands += (Split-Path $icon -Parent)
        }
    }
    $cands += @("$env:ProgramFiles\PDFgear", "${env:ProgramFiles(x86)}\PDFgear", "$env:LOCALAPPDATA\Programs\PDFgear", "$env:LOCALAPPDATA\PDFgear")
    foreach ($d in ($cands | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not (Test-Path $d)) { continue }
        foreach ($n in @('PDFLauncher.exe', 'PDFgear.exe')) {
            $p = Join-Path $d $n
            if (Test-Path $p) { return $p }
        }
        $exe = Get-ChildItem $d -Filter '*.exe' -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match 'pdfgear|launcher' -and $_.Name -notmatch 'unins|update|setup|crash' } |
            Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    return $null
}

if (-not $ExePath) { $ExePath = Find-PDFgear }
while (-not $ExePath -or -not (Test-Path $ExePath)) {
    Write-Host "  PDFgear の実行ファイルが自動で見つかりませんでした。" -ForegroundColor Yellow
    $ExePath = (Read-Host "  PDFgear の .exe のフルパスを入力してください (例: C:\Program Files\PDFgear\PDFLauncher.exe)") -replace '"', ''
}
$AppDir = Split-Path $ExePath -Parent
Write-Host "  実行ファイル: $ExePath"

$appInfo = New-Object System.Collections.Generic.List[string]
$appInfo.Add("起動に使う実行ファイル: $ExePath")
$appInfo.Add("インストール先        : $AppDir")
$isNetFx   = @(Get-ChildItem $AppDir -Filter '*.exe.config' -ErrorAction SilentlyContinue).Count -gt 0
$isNetCore = @(Get-ChildItem $AppDir -Filter '*.runtimeconfig.json' -ErrorAction SilentlyContinue).Count -gt 0
$appInfo.Add(".NET Framework 形式 (exe.config あり): $isNetFx")
$appInfo.Add(".NET (Core/5以降) 形式 (runtimeconfig.json あり): $isNetCore")

$topExes = Get-ChildItem $AppDir -Filter '*.exe' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^unins' }
$certProbe = @()
$sigSlowMax = 0
foreach ($f in $topExes) {
    $vi = $f.VersionInfo
    $appInfo.Add("")
    $appInfo.Add("[$($f.Name)]  バージョン: $($vi.FileVersion)  製品: $($vi.ProductName)  サイズ: {0:N1} MB" -f ($f.Length / 1MB))
    $cfg = "$($f.FullName).config"
    if (Test-Path $cfg) {
        $hasGpe = (Get-Content $cfg -Raw -ErrorAction SilentlyContinue) -match 'generatePublisherEvidence\s+enabled\s*=\s*"false"'
        $appInfo.Add("  exe.config: あり  generatePublisherEvidence=false 設定: $hasGpe")
    }

    # 署名検証にかかる時間 (オフラインだと失効確認のタイムアウトで遅くなることがある)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sig = Get-AuthenticodeSignature -FilePath $f.FullName -ErrorAction SilentlyContinue
    $sw.Stop()
    $sigMs = $sw.ElapsedMilliseconds
    if ($sigMs -gt $sigSlowMax) { $sigSlowMax = $sigMs }
    $appInfo.Add("  署名状態: $($sig.Status)  署名者: $(if ($sig.SignerCertificate) { $sig.SignerCertificate.Subject } else { '(なし)' })")
    $appInfo.Add("  署名確認にかかった時間: $sigMs ms")

    if ($sig.SignerCertificate) {
        $cert = $sig.SignerCertificate
        foreach ($ext in $cert.Extensions) {
            if ($ext.Oid.Value -eq '2.5.29.31' -or $ext.Oid.Value -eq '1.3.6.1.5.5.7.1.1') {
                $txt = $ext.Format($false)
                $urls = [regex]::Matches($txt, 'https?://[^\s,\)]+') | ForEach-Object { $_.Value }
                foreach ($u in $urls) { $appInfo.Add("  証明書内の参照URL ($($ext.Oid.FriendlyName)): $u") }
            }
        }
        # 失効確認あり/なしでの証明書チェーン構築時間を比較
        foreach ($mode in @('NoCheck', 'Online')) {
            $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
            $chain.ChainPolicy.RevocationMode = $mode
            $chain.ChainPolicy.RevocationFlag = 'EntireChain'
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $ok = $false
            try { $ok = $chain.Build($cert) } catch {}
            $sw.Stop()
            $st = ($chain.ChainStatus | ForEach-Object { $_.Status }) -join ','
            $certProbe += [pscustomobject]@{ File = $f.Name; Mode = $mode; Ms = $sw.ElapsedMilliseconds; Ok = $ok; Status = $st }
            $appInfo.Add("  証明書チェーン検証 (失効確認=$mode): $($sw.ElapsedMilliseconds) ms  結果=$ok  $st")
        }
    }
}
$appInfo | ForEach-Object { Write-Host "  $_" }
Save-Text 'pdfgear_info.txt' $appInfo
Save-Csv 'cert_chain_probe.csv' $certProbe

$onlineMax = ($certProbe | Where-Object { $_.Mode -eq 'Online' } | Measure-Object -Property Ms -Maximum).Maximum
if ($onlineMax -ge 3000 -or $sigSlowMax -ge 3000) {
    Add-Finding '要注意' ("署名/証明書の検証に最大 {0:N1} 秒かかりました (失効確認OFFなら一瞬)。オフラインで CRL/OCSP の取得がタイムアウト待ちになっている可能性が高いです。" -f ([math]::Max([double]$onlineMax, [double]$sigSlowMax) / 1000))
    Add-Advice '証明書の失効確認のタイムアウトを無くす (下記「対策A」「対策B」)'
}

# ------------------------------------------------------------
# 3. ネットワーク設定とタイムアウト
# ------------------------------------------------------------
Write-Step "3. ネットワーク設定とタイムアウト計測"
$net = New-Object System.Collections.Generic.List[string]

try {
    Get-NetAdapter -ErrorAction Stop | ForEach-Object {
        $net.Add("アダプタ: $($_.Name) [$($_.InterfaceDescription)] 状態=$($_.Status) 速度=$($_.LinkSpeed)")
    }
} catch {}
$dnsServers = @()
try {
    Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.ServerAddresses } | ForEach-Object {
        $net.Add("DNSサーバー ($($_.InterfaceAlias)): $($_.ServerAddresses -join ', ')")
        $dnsServers += $_.ServerAddresses
    }
} catch {}
$defRoute = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
$net.Add("デフォルトゲートウェイ: " + $(if ($defRoute.Count) { ($defRoute | ForEach-Object { "$($_.NextHop) ($($_.InterfaceAlias))" }) -join ', ' } else { 'なし' }))

$net.Add("")
$net.Add("--- WinHTTP プロキシ ---")
(cmd /c "chcp 437 >nul & netsh winhttp show proxy") | ForEach-Object { if ($_.Trim()) { $net.Add($_.Trim()) } }

$inet = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
$net.Add("")
$net.Add("--- ユーザーのプロキシ設定 (WinINET) ---")
$net.Add("ProxyEnable=$($inet.ProxyEnable)  ProxyServer=$($inet.ProxyServer)  AutoConfigURL=$($inet.AutoConfigURL)")
$autoDetect = $false
$conn = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -ErrorAction SilentlyContinue).DefaultConnectionSettings
if ($conn -and $conn.Length -gt 8) { $autoDetect = (($conn[8] -band 0x08) -ne 0) }
$net.Add("設定を自動的に検出する (WPAD): $autoDetect")
if ($autoDetect) {
    Add-Finding '注意' '「設定を自動的に検出する」(WPAD) が ON です。オフライン環境では通信のたびにプロキシ検出の待ちが発生することがあります。'
    Add-Advice 'プロキシの「設定を自動的に検出する」をOFFにする (下記「対策D」)'
}
if ($inet.AutoConfigURL) {
    Add-Finding '注意' "プロキシ自動構成スクリプト (PAC) が設定されています: $($inet.AutoConfigURL)。到達できない場合は待ちが発生します。"
}

# DNS タイムアウト計測
if ($IsAdmin) { try { Clear-DnsClientCache -ErrorAction Stop } catch {} }
$net.Add("")
$net.Add("--- 外部名の名前解決にかかる時間 (失敗までの時間が長いと起動が遅くなる) ---")
$dnsTests = @()
foreach ($h in @('www.pdfgear.com', 'crl.microsoft.com', 'ocsp.digicert.com', 'ctldl.windowsupdate.com', 'www.msftconnecttest.com')) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = '成功'
    $ips = ''
    try { $ips = ([System.Net.Dns]::GetHostAddresses($h) | ForEach-Object { $_.IPAddressToString }) -join ',' }
    catch { $res = '失敗' }
    $sw.Stop()
    $dnsTests += [pscustomobject]@{ Host = $h; Result = $res; Ms = $sw.ElapsedMilliseconds; IPs = $ips }
    $net.Add(("{0,-28} {1}  {2,6} ms  {3}" -f $h, $res, $sw.ElapsedMilliseconds, $ips))
    Write-Host ("  名前解決 {0,-28} {1} {2} ms" -f $h, $res, $sw.ElapsedMilliseconds)
}
Save-Csv 'dns_timing_test.csv' $dnsTests
$dnsSlow = @($dnsTests | Where-Object { $_.Ms -ge 1500 })
if ($dnsSlow.Count -gt 0) {
    Add-Finding '要注意' ("外部名の名前解決に時間がかかっています (最大 {0:N1} 秒)。社内DNSが外部名の問い合わせに即答せずタイムアウトまで待たせています。PDFgear が起動時に外部へアクセスすると、その分起動が遅れます。" -f (($dnsSlow | Measure-Object Ms -Maximum).Maximum / 1000))
    Add-Advice '外部ホスト名を hosts ファイルで 0.0.0.0 に向け、即座に失敗させる (下記「対策C」)'
}

# インターネット到達 (TCP) のタイムアウト計測
$net.Add("")
$net.Add("--- 外部 TCP 接続の失敗にかかる時間 ---")
$tcpTests = @()
$tcpTargets = @(@{ H = '1.1.1.1'; P = 443 }, @{ H = '8.8.8.8'; P = 443 })
foreach ($ok in ($dnsTests | Where-Object { $_.Result -eq '成功' -and $_.IPs })) {
    $tcpTargets += @{ H = ($ok.IPs -split ',')[0]; P = 80 }
}
foreach ($t in $tcpTargets) {
    $client = New-Object System.Net.Sockets.TcpClient
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $result = ''
    try {
        $task = $client.ConnectAsync($t.H, $t.P)
        if ($task.Wait(8000)) { $result = '接続成功' } else { $result = '8秒以上応答なし(パケット破棄=タイムアウト型)' }
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $result = "即エラー: $($inner.Message)"
    }
    $sw.Stop()
    try { $client.Close() } catch {}
    $tcpTests += [pscustomobject]@{ Target = "$($t.H):$($t.P)"; Result = $result; Ms = $sw.ElapsedMilliseconds }
    $net.Add(("{0,-22} {1,6} ms  {2}" -f "$($t.H):$($t.P)", $sw.ElapsedMilliseconds, $result))
    Write-Host ("  TCP接続 {0,-22} {1} ms {2}" -f "$($t.H):$($t.P)", $sw.ElapsedMilliseconds, $result)
}
Save-Csv 'tcp_timing_test.csv' $tcpTests
if (@($tcpTests | Where-Object { $_.Ms -ge 5000 }).Count -gt 0) {
    Add-Finding '要注意' '外部への TCP 接続が即座に失敗せず「無応答 (タイムアウト)」になります。ファイアウォールがパケットを破棄しているため、アプリの通信1回ごとに最大 20 秒前後待たされることがあります。'
    Add-Advice 'PDFgear が通信しようとする宛先を hosts で 0.0.0.0 にする / ファイアウォールで PDFgear の外向き通信を「拒否(即時)」にする (下記「対策C」)'
}

Save-Text 'network.txt' $net

# ------------------------------------------------------------
# 4. 証明書・セキュリティ関連の設定
# ------------------------------------------------------------
Write-Step "4. 証明書・セキュリティ関連の設定"
$sec = New-Object System.Collections.Generic.List[string]

$spKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing'
$spState = (Get-ItemProperty $spKey -Name State -ErrorAction SilentlyContinue).State
$sec.Add(("発行元証明書の失効確認 (Software Publishing State): {0}" -f $(if ($null -ne $spState) { '0x{0:X}' -f $spState } else { '未設定(既定 0x23C00 = 確認する)' })))

$authRoot = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\SystemCertificates\AuthRoot' -ErrorAction SilentlyContinue
$sec.Add("ルート証明書の自動更新を無効 (DisableRootAutoUpdate): $($authRoot.DisableRootAutoUpdate)")
if ($authRoot.DisableRootAutoUpdate -ne 1) {
    Add-Finding '情報' 'ルート証明書の自動更新が有効のままです。オフラインでは証明書確認のたびに Windows Update (ctldl.windowsupdate.com) への取得を試みて待つことがあります。'
}

$chainCfg = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\SystemCertificates\ChainEngine\Config' -ErrorAction SilentlyContinue
if ($chainCfg) {
    $chainCfg.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object { $sec.Add("ChainEngine設定: $($_.Name) = $($_.Value)") }
} else {
    $sec.Add("ChainEngine設定 (証明書取得タイムアウトのポリシー): 未設定")
}

try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    $sec.Add("Defender リアルタイム保護: $($mp.RealTimeProtectionEnabled)  定義更新日: $($mp.AntivirusSignatureLastUpdated)")
    $pref = Get-MpPreference -ErrorAction Stop
    $sec.Add("Defender クラウド保護 (MAPSReporting 0=無効): $($pref.MAPSReporting)  サンプル送信: $($pref.SubmitSamplesConsent)  初回ブロック無効: $($pref.DisableBlockAtFirstSeen)")
    $sec.Add("Defender 除外パス: $(($pref.ExclusionPath | Where-Object { $_ }) -join '; ')")
    $sec.Add("Defender 除外プロセス: $(($pref.ExclusionProcess | Where-Object { $_ }) -join '; ')")
    if ($mp.RealTimeProtectionEnabled -and $pref.MAPSReporting -ne 0) {
        Add-Finding '注意' 'Defender のクラウド保護が有効です。オフライン環境ではクラウド照会の待ちが発生することがあります。'
        Add-Advice 'Defender のクラウド保護/サンプル送信を無効化、または PDFgear フォルダを除外に追加 (下記「対策E」)'
    }
} catch { $sec.Add("Defender 情報取得不可: $($_.Exception.Message)") }

$sec | ForEach-Object { Write-Host "  $_" }
Save-Text 'security_settings.txt' $sec

# ------------------------------------------------------------
# 5. 起動計測
# ------------------------------------------------------------
function Get-AppProcesses {
    Get-CimInstance Win32_Process -Property ProcessId, ExecutablePath -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($AppDir, [StringComparison]::OrdinalIgnoreCase) }
}

function Close-App {
    $procs = @(Get-AppProcesses)
    if ($procs.Count -eq 0) { return }
    foreach ($x in $procs) {
        $gp = Get-Process -Id $x.ProcessId -ErrorAction SilentlyContinue
        if ($gp -and $gp.MainWindowHandle -ne [IntPtr]::Zero) { [void]$gp.CloseMainWindow() }
    }
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        if (@(Get-AppProcesses).Count -eq 0) { return }
    }
    foreach ($x in @(Get-AppProcesses)) { Stop-Process -Id $x.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 1
}

$AllTimeline = New-Object System.Collections.Generic.List[object]
$AllConns    = New-Object System.Collections.Generic.List[object]
$Results     = New-Object System.Collections.Generic.List[object]
$TrackedNames = @{}
$TrackedPids  = @{}

function Measure-Startup([string]$Label, [int]$Index) {
    Close-App
    Start-Sleep -Seconds 2
    Write-Host ("  [{0} #{1}] 起動中..." -f $Label, $Index) -NoNewline

    $conns = @{}
    $tracked = @{}
    $lastCpu = @{}
    $samples = New-Object System.Collections.Generic.List[object]
    $firstWindowMs = $null
    $readyMs = $null

    $start = Get-Date
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $ExePath -WorkingDirectory $AppDir -PassThru
    $tracked[[int]$p.Id] = $true

    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, ExecutablePath, CreationDate, KernelModeTime, UserModeTime, WorkingSetSize, ThreadCount -ErrorAction SilentlyContinue)
        $ms = [int]$sw.Elapsed.TotalMilliseconds
        $fresh = @($all | Where-Object { $_.CreationDate -and $_.CreationDate -ge $start.AddSeconds(-2) })
        foreach ($x in $fresh) {
            if ($x.ExecutablePath -and $x.ExecutablePath.StartsWith($AppDir, [StringComparison]::OrdinalIgnoreCase)) { $tracked[[int]$x.ProcessId] = $true }
        }
        # 子孫プロセス (WebView2 等) も追跡
        $changed = $true
        while ($changed) {
            $changed = $false
            foreach ($x in $fresh) {
                if (-not $tracked.ContainsKey([int]$x.ProcessId) -and $tracked.ContainsKey([int]$x.ParentProcessId)) {
                    $tracked[[int]$x.ProcessId] = $true; $changed = $true
                }
            }
        }
        $live = @($fresh | Where-Object { $tracked.ContainsKey([int]$_.ProcessId) })
        foreach ($x in $live) {
            $gp = Get-Process -Id $x.ProcessId -ErrorAction SilentlyContinue
            $hasWin = $false; $title = ''; $resp = $null
            if ($gp) {
                $hasWin = ($gp.MainWindowHandle -ne [IntPtr]::Zero)
                $title = $gp.MainWindowTitle
                $resp = $gp.Responding
            }
            $cpu = ([double]$x.KernelModeTime + [double]$x.UserModeTime) / 1e7
            $lastCpu[[int]$x.ProcessId] = $cpu
            $TrackedNames[$x.Name] = $true
            $TrackedPids[[int]$x.ProcessId] = $true
            $AllTimeline.Add([pscustomobject]@{
                Label = $Label; Run = $Index; ElapsedMs = $ms; PID = $x.ProcessId; ParentPID = $x.ParentProcessId; Name = $x.Name
                CpuSec = [math]::Round($cpu, 2); WorkingSetMB = [math]::Round($x.WorkingSetSize / 1MB, 1); Threads = $x.ThreadCount
                HasWindow = $hasWin; Responding = $resp; Title = $title })
            if ($hasWin -and $null -eq $firstWindowMs) { $firstWindowMs = $ms }
            if ($hasWin -and $resp -and $title -and $null -eq $readyMs) { $readyMs = $ms }
        }
        $totalCpu = 0.0
        foreach ($v in $lastCpu.Values) { $totalCpu += $v }
        $samples.Add([pscustomobject]@{ Ms = $ms; Cpu = $totalCpu })

        $pids = @($live | ForEach-Object { [uint32]$_.ProcessId })
        if ($pids.Count -gt 0) {
            Get-NetTCPConnection -OwningProcess $pids -ErrorAction SilentlyContinue |
                Where-Object { $_.RemoteAddress -and $_.RemoteAddress -notin @('0.0.0.0', '::') } | ForEach-Object {
                    $k = "$($_.OwningProcess)|$($_.RemoteAddress)|$($_.RemotePort)"
                    $state = $_.State.ToString()
                    if (-not $conns.ContainsKey($k)) {
                        $conns[$k] = [pscustomobject]@{ Label = $Label; Run = $Index; FirstSeenMs = $ms; LastSeenMs = $ms; PID = $_.OwningProcess
                                                        Remote = $_.RemoteAddress; Port = $_.RemotePort; States = $state }
                    } else {
                        $conns[$k].LastSeenMs = $ms
                        if ($conns[$k].States -notmatch [regex]::Escape($state)) { $conns[$k].States += ",$state" }
                    }
                }
        }

        if ($null -ne $readyMs -and $ms -ge $readyMs + 3000) { break }
        if ($null -eq $readyMs -and $null -ne $firstWindowMs -and $ms -ge $firstWindowMs + 15000) { break }
        Start-Sleep -Milliseconds 250
    }
    $endTime = Get-Date
    if ($null -eq $readyMs) { $readyMs = $firstWindowMs }

    # 起動完了までの CPU 時間と「CPUが止まっていた区間」(=何かを待っている)
    $cpuAtReady = $null
    $idleSpans = @()
    if ($null -ne $readyMs) {
        $s = @($samples | Where-Object { $_.Ms -le $readyMs })
        if ($s.Count -gt 0) { $cpuAtReady = [math]::Round($s[-1].Cpu, 2) }
        $spanStart = $null; $spanCpu = 0
        for ($i = 1; $i -lt $s.Count; $i++) {
            $dCpu = $s[$i].Cpu - $s[$i - 1].Cpu
            $dT = ($s[$i].Ms - $s[$i - 1].Ms) / 1000.0
            $idle = ($dT -gt 0) -and (($dCpu / $dT) -lt 0.05)
            if ($idle -and $null -eq $spanStart) { $spanStart = $s[$i - 1].Ms }
            if (-not $idle -and $null -ne $spanStart) {
                if ($s[$i - 1].Ms - $spanStart -ge 2000) { $idleSpans += ('{0:N1}～{1:N1}秒' -f ($spanStart / 1000), ($s[$i - 1].Ms / 1000)) }
                $spanStart = $null
            }
        }
        if ($null -ne $spanStart -and $s[-1].Ms - $spanStart -ge 2000) { $idleSpans += ('{0:N1}～{1:N1}秒' -f ($spanStart / 1000), ($s[-1].Ms / 1000)) }
    }

    foreach ($c in $conns.Values) { $AllConns.Add($c) }
    $r = [pscustomobject]@{
        Label = $Label; Run = $Index; StartTime = $start; EndTime = $endTime
        FirstWindowMs = $firstWindowMs; ReadyMs = $readyMs; CpuSecAtReady = $cpuAtReady
        IdleSpans = ($idleSpans -join ' / '); Connections = $conns.Count
    }
    $Results.Add($r)
    Write-Host (" 画面表示まで {0} (CPU使用 {1} 秒)  待ち区間: {2}" -f (Fmt-Sec $readyMs), $cpuAtReady, $(if ($idleSpans) { $idleSpans -join ' / ' } else { 'なし' }))
    Close-App
    return $r
}

# --- イベントログ有効化 (管理者のみ) ---
$LogsToEnable = @('Microsoft-Windows-CAPI2/Operational', 'Microsoft-Windows-DNS-Client/Operational')
$LogOrig = @{}
$spOrigExists = $null -ne $spState
$fixApplied = $false
$TestStart = Get-Date

try {
    if ($IsAdmin) {
        Write-Step "5. 調査用イベントログを一時的に有効化 (終了時に元に戻します)"
        foreach ($ln in $LogsToEnable) {
            try {
                $cfg = New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration $ln
                $LogOrig[$ln] = @{ Enabled = $cfg.IsEnabled; Size = $cfg.MaximumSizeInBytes }
                if ($cfg.MaximumSizeInBytes -lt 20MB) { $cfg.MaximumSizeInBytes = 20MB }
                $cfg.IsEnabled = $true
                $cfg.SaveChanges()
                Write-Host "  有効化: $ln"
            } catch { Write-Host "  有効化失敗: $ln  $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }

    $running = @(Get-AppProcesses)
    if ($running.Count -gt 0) {
        Write-Host ""
        Write-Host "PDFgear が起動中です。計測のため終了します。保存していない作業があれば先に保存してください。" -ForegroundColor Yellow
        if (-not (Ask-YesNo "PDFgear を終了して計測を続けますか?")) { throw "ユーザーにより中止されました。" }
    }

    Write-Step "6. 起動時間の計測 (通常状態 × $Runs 回)"
    Write-Host "  ※ 計測中は PC を操作しないでください。PDFgear は自動で起動・終了します。"
    $TestStart = Get-Date
    for ($i = 1; $i -le $Runs; $i++) { [void](Measure-Startup -Label '通常' -Index $i) }

    if (-not $SkipFixTest) {
        Write-Step "7. 比較テスト: 発行元証明書の失効確認を一時的にOFFにして計測"
        Write-Host "  現在のユーザーの設定 (HKCU) を一時的に変更し、テスト後すぐに元へ戻します。"
        if (Ask-YesNo "比較テストを実行しますか?") {
            if (-not (Test-Path $spKey)) { New-Item -Path $spKey -Force | Out-Null }
            Set-ItemProperty -Path $spKey -Name State -Value 0x23e00 -Type DWord
            $fixApplied = $true
            for ($i = 1; $i -le $Runs; $i++) { [void](Measure-Startup -Label '失効確認OFF' -Index $i) }
        }
    }
}
catch {
    Write-Host "中断: $_" -ForegroundColor Red
}
finally {
    if ($fixApplied) {
        if ($spOrigExists) { Set-ItemProperty -Path $spKey -Name State -Value $spState -Type DWord }
        else { Remove-ItemProperty -Path $spKey -Name State -ErrorAction SilentlyContinue }
        Write-Host "  失効確認の設定を元に戻しました。"
    }
    $TestEnd = Get-Date

    if ($IsAdmin) {
        Write-Step "8. イベントログの収集"
        # 調査区間の CAPI2 ログを evtx として保存 (専門家への提出用)
        $utc = $TestStart.ToUniversalTime().AddSeconds(-5).ToString('yyyy-MM-ddTHH:mm:ss.000Z')
        foreach ($ln in $LogsToEnable) {
            $fn = ($ln -replace '[/\\ ]', '_') + '.evtx'
            & wevtutil epl $ln (Join-Path $OutDir $fn) "/q:*[System[TimeCreated[@SystemTime>='$utc']]]" 2>$null
        }
    }
}

# ------------------------------------------------------------
# 9. イベント解析
# ------------------------------------------------------------
function Get-RunOf([datetime]$t) {
    foreach ($r in $Results) {
        if ($t -ge $r.StartTime.AddSeconds(-1) -and $t -le $r.EndTime) {
            return @{ Label = $r.Label; Run = $r.Run; OffsetMs = [int]($t - $r.StartTime).TotalMilliseconds }
        }
    }
    return @{ Label = ''; Run = ''; OffsetMs = '' }
}

$capiRows = @()
$dnsRows  = @()
if ($IsAdmin) {
    $capi = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-CAPI2/Operational'; StartTime = $TestStart.AddSeconds(-2); EndTime = $TestEnd } -ErrorAction SilentlyContinue)
    foreach ($e in $capi) {
        $xml = $e.ToXml()
        $proc = ''
        $m = [regex]::Match($xml, 'ProcessName="([^"]+)"'); if ($m.Success) { $proc = $m.Groups[1].Value }
        $url = ''
        $m = [regex]::Match($xml, '<URL[^>]*>([^<]+)</URL>'); if ($m.Success) { $url = $m.Groups[1].Value }
        $resv = ''
        $m = [regex]::Match($xml, '<Result value="([0-9A-Fa-f]+)"'); if ($m.Success) { $resv = $m.Groups[1].Value }
        $ro = Get-RunOf $e.TimeCreated
        $isApp = ($TrackedNames.ContainsKey($proc)) -or ($TrackedPids.ContainsKey([int]$e.ProcessId))
        $capiRows += [pscustomobject]@{
            Time = $e.TimeCreated.ToString('HH:mm:ss.fff'); Label = $ro.Label; Run = $ro.Run; OffsetMs = $ro.OffsetMs
            EventId = $e.Id; Task = $e.TaskDisplayName; Process = $proc; IsPDFgear = $isApp; Url = $url; Result = $resv }
    }
    Save-Csv 'capi2_events.csv' $capiRows

    $dnsEv = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-DNS-Client/Operational'; StartTime = $TestStart.AddSeconds(-2); EndTime = $TestEnd; Id = 3006, 3008, 3020 } -ErrorAction SilentlyContinue)
    foreach ($e in $dnsEv) {
        $xml = $e.ToXml()
        $qn = ''; $st = ''
        $m = [regex]::Match($xml, 'Name=[''"]QueryName[''"]>([^<]*)<'); if ($m.Success) { $qn = $m.Groups[1].Value }
        $m = [regex]::Match($xml, 'Name=[''"]QueryStatus[''"]>([^<]*)<'); if ($m.Success) { $st = $m.Groups[1].Value }
        $ro = Get-RunOf $e.TimeCreated
        $dnsRows += [pscustomobject]@{
            Time = $e.TimeCreated; TimeText = $e.TimeCreated.ToString('HH:mm:ss.fff'); Label = $ro.Label; Run = $ro.Run; OffsetMs = $ro.OffsetMs
            EventId = $e.Id; QueryName = $qn; Status = $st; PID = $e.ProcessId; IsPDFgear = $TrackedPids.ContainsKey([int]$e.ProcessId) }
    }
    Save-Csv 'dns_events.csv' ($dnsRows | Select-Object TimeText, Label, Run, OffsetMs, EventId, QueryName, Status, PID, IsPDFgear)
}

# アプリケーションログ / Defender ログ (エラー・警告)
$appEv = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $TestStart.AddSeconds(-2); EndTime = $TestEnd; Level = 1, 2, 3 } -ErrorAction SilentlyContinue |
    Select-Object @{ n = 'Time'; e = { $_.TimeCreated } }, ProviderName, Id, LevelDisplayName, @{ n = 'Message'; e = { ($_.Message -split "`n")[0..5] -join ' ' } })
Save-Csv 'application_errors.csv' $appEv
$defEv = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Windows Defender/Operational'; StartTime = $TestStart.AddSeconds(-2); EndTime = $TestEnd } -ErrorAction SilentlyContinue |
    Select-Object @{ n = 'Time'; e = { $_.TimeCreated } }, Id, LevelDisplayName, @{ n = 'Message'; e = { ($_.Message -split "`n")[0..3] -join ' ' } })
Save-Csv 'defender_events.csv' $defEv

Save-Csv 'startup_results.csv' ($Results | Select-Object Label, Run, StartTime, FirstWindowMs, ReadyMs, CpuSecAtReady, IdleSpans, Connections)
Save-Csv 'startup_timeline.csv' $AllTimeline

# 接続先をホスト名に対応付け (DNS キャッシュ)
$dnsCache = @{}
try {
    Get-DnsClientCache -ErrorAction Stop | ForEach-Object { if ($_.Data) { $dnsCache[[string]$_.Data] = $_.Entry } }
} catch {}
$connRows = @($AllConns | ForEach-Object {
    $hn = ''
    if ($dnsCache.ContainsKey([string]$_.Remote)) { $hn = $dnsCache[[string]$_.Remote] }
    $loop = ($_.Remote -match '^(127\.|::1$)')
    $_ | Select-Object Label, Run, FirstSeenMs, LastSeenMs, PID, Remote, @{ n = 'HostName'; e = { $hn } }, Port, States, @{ n = 'Loopback'; e = { $loop } }
})
Save-Csv 'connections.csv' $connRows

# ------------------------------------------------------------
# 10. 判定とレポート
# ------------------------------------------------------------
Write-Step "9. 判定"

$base = @($Results | Where-Object { $_.Label -eq '通常' })
$fix  = @($Results | Where-Object { $_.Label -eq '失効確認OFF' })
$baseAvg = Get-Avg ($base | ForEach-Object { $_.ReadyMs })
$fixAvg  = Get-Avg ($fix | ForEach-Object { $_.ReadyMs })
$baseCpu = Get-Avg ($base | ForEach-Object { if ($null -ne $_.CpuSecAtReady) { $_.CpuSecAtReady * 1000 } })

if ($null -ne $baseAvg) {
    if ($baseAvg -ge 8000) {
        Add-Finding '要注意' ("通常起動の平均は {0} で、遅い状態です。" -f (Fmt-Sec $baseAvg))
    } else {
        Add-Finding '情報' ("通常起動の平均は {0} です。" -f (Fmt-Sec $baseAvg))
    }
    if ($null -ne $baseCpu -and $baseAvg -gt 0) {
        $ratio = $baseCpu / $baseAvg
        if ($ratio -lt 0.35 -and $baseAvg -ge 5000) {
            Add-Finding '要注意' ("起動中 CPU はほとんど動いていません (経過 {0} に対し CPU 使用 {1:N1} 秒)。処理が重いのではなく、ネットワークのタイムアウト等を「待っている」状態です。" -f (Fmt-Sec $baseAvg), ($baseCpu / 1000))
        } elseif ($ratio -ge 0.7) {
            Add-Finding '注意' ("起動中 CPU がよく動いています (経過 {0} に対し CPU 使用 {1:N1} 秒)。PC の性能不足、ウイルス対策ソフトのスキャン、ディスクが遅いなどが疑われます。" -f (Fmt-Sec $baseAvg), ($baseCpu / 1000))
            Add-Advice 'ウイルス対策ソフトで PDFgear フォルダを除外して比較する (下記「対策E」)'
        }
    }
    $idleAll = @($base | Where-Object { $_.IdleSpans } | ForEach-Object { "#$($_.Run): $($_.IdleSpans)" })
    if ($idleAll.Count -gt 0) {
        Add-Finding '注意' ("CPU が止まって待っていた区間: " + ($idleAll -join '  '))
    }
} else {
    Add-Finding '要注意' 'PDFgear の画面表示を検出できませんでした (タイムアウト)。console_log.txt を確認してください。'
}

if ($null -ne $fixAvg -and $null -ne $baseAvg) {
    if ($fixAvg -le $baseAvg * 0.6 -and ($baseAvg - $fixAvg) -ge 2000) {
        Add-Finding '要注意' ("失効確認OFF にすると起動が {0} → {1} に短縮しました。原因は「証明書失効確認 (CRL/OCSP) のタイムアウト待ち」である可能性が高いです。" -f (Fmt-Sec $baseAvg), (Fmt-Sec $fixAvg))
        Add-Advice '証明書の失効確認のタイムアウトを無くす (下記「対策A」「対策B」)'
    } else {
        Add-Finding '情報' ("失効確認OFF でも起動時間はほぼ変わりません ({0} → {1})。失効確認以外の原因を優先して見てください。" -f (Fmt-Sec $baseAvg), (Fmt-Sec $fixAvg))
    }
}

$capiNet = @($capiRows | Where-Object { $_.EventId -eq 53 -and $_.Url -and $_.Label -ne '' })
if ($capiNet.Count -gt 0) {
    $byUrl = $capiNet | Group-Object Url | Sort-Object Count -Descending
    $lst = ($byUrl | Select-Object -First 8 | ForEach-Object { "$($_.Name) ($($_.Count)回)" }) -join "`r`n      "
    Add-Finding '要注意' ("起動中に証明書関連のネットワーク取得 (CAPI2 イベント53) が {0} 件発生しました:`r`n      {1}" -f $capiNet.Count, $lst)
    Add-Advice '証明書の失効確認のタイムアウトを無くす (下記「対策A」「対策B」)'
}

$extConns = @($connRows | Where-Object { -not $_.Loopback -and $_.Label -eq '通常' })
if ($extConns.Count -gt 0) {
    $grp = $extConns | Group-Object Remote, Port | ForEach-Object {
        $f = $_.Group[0]
        $dur = ($_.Group | Measure-Object -Property LastSeenMs -Maximum).Maximum - ($_.Group | Measure-Object -Property FirstSeenMs -Minimum).Minimum
        "{0}:{1} {2} 状態={3} (約{4:N1}秒観測)" -f $f.Remote, $f.Port, $(if ($f.HostName) { "[$($f.HostName)]" } else { '' }), $f.States, ($dur / 1000)
    }
    Add-Finding '要注意' ("起動中に PDFgear (または子プロセス) が外部への接続を試みています:`r`n      " + (($grp | Select-Object -First 10) -join "`r`n      "))
    Add-Advice 'PDFgear が通信しようとする宛先を hosts で 0.0.0.0 にする / ファイアウォールで PDFgear の外向き通信を「拒否(即時)」にする (下記「対策C」)'
}

$dnsApp = @($dnsRows | Where-Object { $_.Label -eq '通常' -and $_.QueryName })
if ($dnsApp.Count -gt 0) {
    $names = $dnsApp | Group-Object QueryName | ForEach-Object {
        $ev = $_.Group | Sort-Object Time
        $q = $ev | Where-Object { $_.EventId -eq 3006 } | Select-Object -First 1
        $c = $ev | Where-Object { $_.EventId -eq 3008 } | Select-Object -First 1
        $dur = if ($q -and $c) { [int]($c.Time - $q.Time).TotalMilliseconds } else { $null }
        [pscustomobject]@{ Name = $_.Name; Count = $_.Count; DurMs = $dur; PDFgear = (@($_.Group | Where-Object { $_.IsPDFgear }).Count -gt 0) }
    } | Sort-Object DurMs -Descending
    $txt = ($names | Select-Object -First 12 | ForEach-Object { "{0}  応答まで {1}{2}" -f $_.Name, $(if ($null -ne $_.DurMs) { "$($_.DurMs) ms" } else { '?' }), $(if ($_.PDFgear) { '  ←PDFgear' } else { '' }) }) -join "`r`n      "
    Add-Finding '情報' ("起動計測中の DNS 問い合わせ (他プロセス分も含む):`r`n      " + $txt)
    $slowNames = @($names | Where-Object { $_.DurMs -ge 1500 -and $_.Name -notmatch '^(wpad|isatap)' })
    if ($slowNames.Count -gt 0) { Add-Advice '外部ホスト名を hosts ファイルで 0.0.0.0 に向け、即座に失敗させる (下記「対策C」)' }
    if (@($names | Where-Object { $_.Name -match '^wpad' }).Count -gt 0) {
        Add-Advice 'プロキシの「設定を自動的に検出する」をOFFにする (下記「対策D」)'
    }
}

if (@($defEv).Count -gt 0) { Add-Finding '情報' "計測中に Defender のイベントが $(@($defEv).Count) 件記録されました (defender_events.csv)。" }
if (@($appEv).Count -gt 0) { Add-Finding '情報' "計測中にアプリケーションログのエラー/警告が $(@($appEv).Count) 件記録されました (application_errors.csv)。" }

# ---- レポート作成 ----
Add-Report "PDFgear 起動遅延 調査レポート  (ツール v$ScriptVersion)"
Add-Report ("作成日時: {0}   PC名: {1}   管理者実行: {2}" -f (Get-Date), $env:COMPUTERNAME, $IsAdmin)
Add-Report "実行ファイル: $ExePath"
Add-Report ""
Add-Report "■ 起動時間の計測結果"
Add-Report "  種別          回  ウィンドウ出現   操作可能       CPU使用(秒)  外部/内部接続数  CPUが止まっていた区間"
foreach ($r in $Results) {
    Add-Report ("  {0,-12} {1,2}  {2,-13} {3,-13} {4,10}  {5,8}        {6}" -f $r.Label, $r.Run, (Fmt-Sec $r.FirstWindowMs), (Fmt-Sec $r.ReadyMs), $r.CpuSecAtReady, $r.Connections, $r.IdleSpans)
}
Add-Report ("  平均 (通常)       : {0}" -f (Fmt-Sec $baseAvg))
if ($null -ne $fixAvg) { Add-Report ("  平均 (失効確認OFF): {0}" -f (Fmt-Sec $fixAvg)) }
Add-Report ""
Add-Report "■ 判定結果"
foreach ($f in $Findings) { Add-Report "  $f" }
Add-Report ""
Add-Report "■ おすすめの対策 (該当しそうなもの)"
if ($Advice.Count -eq 0) { Add-Report "  特定の原因は検出されませんでした。速い端末でも同じツールを実行し、結果を比較してください。" }
foreach ($a in $Advice) { Add-Report "  ・$a" }
Add-Report ""
Add-Report "■ 対策の詳細"
Add-Report "  [対策A] 発行元証明書の失効確認を無効化 (ユーザー単位 / 効果が大きい)"
Add-Report "      reg add ""HKCU\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing"" /v State /t REG_DWORD /d 0x23e00 /f"
Add-Report "      ※ 全ユーザーに配る場合はグループポリシー (GPP のレジストリ) で配布。元に戻すには /d 0x23c00。"
Add-Report "      ※ オフライン環境ではそもそも失効確認ができないため、実質的なセキュリティ低下は小さいです。"
Add-Report "  [対策B] (.NET Framework アプリの場合) exe.config に以下を追加し、起動時の署名確認を省略"
Add-Report "      <configuration><runtime><generatePublisherEvidence enabled=""false""/></runtime></configuration>"
Add-Report "      ※ アップデートで上書きされることがあります。"
Add-Report "  [対策C] 起動時にアクセスしようとする外部ホストを即座に失敗させる"
Add-Report "      C:\Windows\System32\drivers\etc\hosts に「0.0.0.0 ホスト名」を追記 (管理者で編集)。"
Add-Report "      対象ホストは connections.csv / dns_events.csv / capi2_events.csv の Url 列を参照。"
Add-Report "      もしくは Windows ファイアウォールで PDFgear の送信 (Outbound) をブロック。"
Add-Report "  [対策D] プロキシ自動検出の無効化"
Add-Report "      設定 → ネットワークとインターネット → プロキシ →「設定を自動的に検出する」を OFF (GPO でも可)。"
Add-Report "  [対策E] ウイルス対策ソフト"
Add-Report "      PDFgear のインストールフォルダをスキャン除外に追加。Defender ならクラウド保護・サンプル送信を無効化 (オフライン環境のため)。"
Add-Report "  [対策F] ルート証明書の自動更新をオフ (GPO: コンピューターの構成 → 管理用テンプレート → システム → インターネット通信の管理"
Add-Report "      → インターネット通信の設定 →「ルート証明書の自動更新をオフにする」を有効)。"
Add-Report ""
Add-Report "■ 出力ファイル"
Add-Report "  startup_results.csv   各回の起動時間       startup_timeline.csv  起動中のプロセス推移 (0.25秒ごと)"
Add-Report "  connections.csv       起動中の通信先       capi2_events.csv      証明書確認ログ (管理者時)"
Add-Report "  dns_events.csv        DNS問い合わせ (管理者時)   cert_chain_probe.csv  証明書検証時間の比較"
Add-Report "  network.txt / security_settings.txt / system_info.txt / pdfgear_info.txt  各種設定"
Add-Report "  *.evtx                イベントログ原本 (イベントビューアーで開けます)"
Add-Report ""
Add-Report "■ 比較のおすすめ"
Add-Report "  起動が速い端末でも同じツールを実行し、このレポートと見比べると原因を絞り込みやすくなります。"

Save-Text 'summary.txt' $Report
Write-Host ""
$Report | ForEach-Object { Write-Host $_ }

# 元のログ設定に戻す
if ($IsAdmin) {
    foreach ($ln in $LogOrig.Keys) {
        try {
            $cfg = New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration $ln
            $cfg.IsEnabled = $LogOrig[$ln].Enabled
            $cfg.SaveChanges()
            if ($cfg.MaximumSizeInBytes -ne $LogOrig[$ln].Size) {
                $cfg = New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration $ln
                $cfg.MaximumSizeInBytes = $LogOrig[$ln].Size
                try { $cfg.SaveChanges() } catch {}
            }
        } catch {}
    }
    Write-Host "イベントログの設定を元に戻しました。"
}

Stop-Transcript | Out-Null

$zip = "$OutDir.zip"
try {
    Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip -Force
    Write-Host ""
    Write-Host "完了しました。結果: $OutDir" -ForegroundColor Green
    Write-Host "まとめ ZIP     : $zip" -ForegroundColor Green
} catch {
    Write-Host "完了しました。結果: $OutDir" -ForegroundColor Green
}
try { Start-Process notepad.exe (Join-Path $OutDir 'summary.txt') } catch {}
