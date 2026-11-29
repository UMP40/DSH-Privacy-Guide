<#
.SYNOPSIS
  按 signals.json 核对 DSH 上游版本与手册声明的版本，检测数据收集端点与行为漂移。

.DESCRIPTION
  版本一致时默认跳过；不一致时下载对应包并逐条比对。
  存在漂移时写出 JSON/Markdown 报告并返回 1；无漂移或 -WarnOnly 返回 0。

.PARAMETER SourceRoot
  改为核对本地源码树，跳过 npm 下载。

.PARAMETER Version
  指定上游版本；默认取全部 dist-tags 中的最大值（含 prerelease）。

.PARAMETER Always
  版本一致时仍执行探针。

.PARAMETER WarnOnly
  检测到漂移也返回 0。

.PARAMETER Quiet
  无漂移时只输出一行摘要。

.PARAMETER GitHubOutput
  向 $env:GITHUB_OUTPUT 写入 drift / upstream / guide / report / fingerprint / drift_ids。

.EXAMPLE
  pwsh -File tools/dsh-drift/check.ps1 -Always

.EXAMPLE
  pwsh -File tools/dsh-drift/check.ps1 -SourceRoot '<path-to-deepseek-harness>'
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
  [string]$Root,
  [string]$SignalsPath,
  [string]$SourceRoot,
  [string]$Version,
  [string]$CacheDir,
  [string]$ReportDir,
  [switch]$Always,
  [switch]$WarnOnly,
  [switch]$Quiet,
  [switch]$GitHubOutput
)

$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
if (-not $SignalsPath) { $SignalsPath = Join-Path $PSScriptRoot 'signals.json' }
if (-not $CacheDir) { $CacheDir = Join-Path $PSScriptRoot '.cache' }
if (-not $ReportDir) { $ReportDir = Join-Path $PSScriptRoot 'reports' }

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }

function Get-SemVerParts([string]$Text) {
  $v = $Text.Trim()
  $dash = $v.IndexOf('-')
  if ($dash -ge 0) { $core = $v.Substring(0, $dash); $pre = $v.Substring($dash + 1) }
  else { $core = $v; $pre = $null }
  $nums = @()
  foreach ($part in $core.Split('.')) {
    $digit = ($part -replace '[^0-9]', '')
    if ($digit -eq '') { $digit = '0' }
    $nums += [int]$digit
  }
  [pscustomobject]@{ Core = $nums; Pre = $pre }
}

function Compare-PreRelease([string]$A, [string]$B) {
  if ($null -eq $A -and $null -eq $B) { return 0 }
  if ($null -eq $A) { return 1 }   # null 表示正式版，正式版高于预发布版
  if ($null -eq $B) { return -1 }
  $pa = $A.Split('.')
  $pb = $B.Split('.')
  $len = [Math]::Min($pa.Count, $pb.Count)
  for ($i = 0; $i -lt $len; $i++) {
    $x = $pa[$i]; $y = $pb[$i]
    $xn = 0; $yn = 0
    $xIsNum = [int]::TryParse($x, [ref]$xn)
    $yIsNum = [int]::TryParse($y, [ref]$yn)
    if ($xIsNum -and $yIsNum) {
      if ($xn -ne $yn) { return [Math]::Sign($xn - $yn) }
    }
    elseif ($xIsNum -and -not $yIsNum) { return -1 }
    elseif (-not $xIsNum -and $yIsNum) { return 1 }
    else {
      $c = [string]::CompareOrdinal($x, $y)
      if ($c -ne 0) { return [Math]::Sign($c) }
    }
  }
  return [Math]::Sign($pa.Count - $pb.Count)
}

function Compare-SemVer([string]$A, [string]$B) {
  $va = Get-SemVerParts $A
  $vb = Get-SemVerParts $B
  $len = [Math]::Max($va.Core.Count, $vb.Core.Count)
  for ($i = 0; $i -lt $len; $i++) {
    $x = if ($i -lt $va.Core.Count) { $va.Core[$i] } else { 0 }
    $y = if ($i -lt $vb.Core.Count) { $vb.Core[$i] } else { 0 }
    if ($x -ne $y) { return [Math]::Sign($x - $y) }
  }
  return Compare-PreRelease $va.Pre $vb.Pre
}

function Get-MaxVersion([string[]]$Versions) {
  $max = $null
  foreach ($v in $Versions) {
    if ([string]::IsNullOrWhiteSpace($v)) { continue }
    if ($null -eq $max -or (Compare-SemVer $v $max) -gt 0) { $max = $v }
  }
  return $max
}

function Get-RegistryDocument([string]$Package) {
  $url = 'https://registry.npmjs.org/' + ($Package -replace '/', '%2F')
  return Invoke-RestMethod -Uri $url -TimeoutSec 60
}

function Get-PackageTarball([string]$Package, [string]$TargetVersion) {
  $safe = ($Package -replace '[\\/:*?"<>|@]', '_')
  $dir = Join-Path (Join-Path $CacheDir 'pkg') ("{0}@{1}" -f $safe, $TargetVersion)
  $marker = Join-Path $dir '.extracted'
  if (Test-Path $marker) { return $dir }

  $doc = Get-RegistryDocument $Package
  $entry = $doc.versions.$TargetVersion
  if ($null -eq $entry) {
    $fallback = $doc.'dist-tags'.latest
    Write-Warning "包 $Package 没有版本 $TargetVersion，回退到 latest=$fallback"
    $TargetVersion = $fallback
    $entry = $doc.versions.$TargetVersion
  }
  if ($null -eq $entry) { throw "无法解析 $Package 的版本 $TargetVersion" }

  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $tgz = Join-Path $dir 'package.tgz'
  if (-not (Test-Path $tgz)) {
    Write-Step "下载 $Package@$TargetVersion"
    $part = "$tgz.$PID.part"
    try {
      Invoke-WebRequest -Uri $entry.dist.tarball -OutFile $part -UseBasicParsing -TimeoutSec 120
      Move-Item -LiteralPath $part -Destination $tgz -Force
    }
    finally {
      if (Test-Path $part) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
    }
  }
  $tar = Get-Command tar -ErrorAction SilentlyContinue
  if (-not $tar) { throw '系统缺少 tar，无法解包 npm tarball' }
  & tar -xzf $tgz -C $dir
  if ($LASTEXITCODE -ne 0) { throw "解包失败：$tgz" }
  Set-Content -LiteralPath $marker -Value $TargetVersion -Encoding utf8
  return $dir
}

function New-LocalPackageIndex([string]$Source) {
  $index = @{}
  $packagesRoot = Join-Path $Source 'packages'
  foreach ($file in Get-ChildItem -Path $packagesRoot -Recurse -Depth 2 -Filter 'package.json' -File -ErrorAction SilentlyContinue) {
    try {
      $json = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
      if ($json.name) { $index[$json.name] = $file.DirectoryName }
    }
    catch { }
  }
  return $index
}

function Resolve-PackageFile([string]$Package, [string]$RelativeFile) {
  if ($script:LocalIndex) {
    if (-not $script:LocalIndex.ContainsKey($Package)) { return $null }
    $path = Join-Path $script:LocalIndex[$Package] $RelativeFile
    if (Test-Path $path) { return $path }
    return $null
  }
  $dir = Get-PackageTarball -Package $Package -TargetVersion $script:UpstreamVersion
  $path = Join-Path (Join-Path $dir 'package') $RelativeFile
  if (Test-Path $path) { return $path }
  return $null
}

function Invoke-Probe($Probe) {
  $result = [ordered]@{
    id = $Probe.id
    title = $Probe.title
    doc = $Probe.doc
    package = $Probe.package
    file = $Probe.file
    status = 'ok'
    expected = $null
    actual = $null
    detail = $null
  }
  try {
    $path = Resolve-PackageFile -Package $Probe.package -RelativeFile $Probe.file
    if ($null -eq $path) {
      $result.status = 'missing'
      $result.detail = '源码文件不存在'
      return [pscustomobject]$result
    }
    $text = Get-Content -LiteralPath $path -Raw
    $matches = [regex]::Matches($text, $Probe.pattern)
    if ($Probe.PSObject.Properties.Name -contains 'expectPresent' -and $Probe.expectPresent) {
      $result.expected = 'present'
      $result.actual = if ($matches.Count -gt 0) { 'present' } else { 'absent' }
      if ($matches.Count -eq 0) { $result.status = 'drift'; $result.detail = '期望存在但未找到' }
      return [pscustomobject]$result
    }
    if ($Probe.PSObject.Properties.Name -contains 'expectAbsent' -and $Probe.expectAbsent) {
      $result.expected = 'absent'
      $result.actual = if ($matches.Count -gt 0) { 'present' } else { 'absent' }
      if ($matches.Count -gt 0) { $result.status = 'drift'; $result.detail = '期望不存在但找到了' }
      return [pscustomobject]$result
    }
    $result.expected = [string]$Probe.expect
    if ($matches.Count -eq 0) {
      $result.status = 'drift'
      $result.actual = '(no match)'
      $result.detail = '正则未命中'
      return [pscustomobject]$result
    }
    $m = $matches[0]
    $value = if ($m.Groups.Count -gt 1) { $m.Groups[1].Value } else { $m.Value }
    $value = ($value -replace '\s+', ' ').Trim()
    $result.actual = $value
    if ($value -ne $result.expected) { $result.status = 'drift'; $result.detail = '取值变化' }
    return [pscustomobject]$result
  }
  catch {
    $result.status = 'error'
    $result.detail = $_.Exception.Message
    return [pscustomobject]$result
  }
}

$signals = Get-Content -LiteralPath $SignalsPath -Raw | ConvertFrom-Json
$readmePath = Join-Path $Root $signals.guide.readme
if (-not (Test-Path $readmePath)) { throw "找不到手册：$readmePath" }
$readme = Get-Content -LiteralPath $readmePath -Raw
$guideMatch = [regex]::Match($readme, $signals.guide.versionPattern)
if (-not $guideMatch.Success) { throw '无法从 README 读取手册版本' }
$guideVersion = $guideMatch.Groups[1].Value.Trim()

if ($SourceRoot) {
  $script:LocalIndex = New-LocalPackageIndex -Source $SourceRoot
  $script:UpstreamVersion = if ($Version) { $Version } else { (Get-Content -LiteralPath (Join-Path $SourceRoot 'package.json') -Raw | ConvertFrom-Json).version }
  $mode = "local:$SourceRoot"
}
else {
  Write-Step "查询 npm registry: $($signals.package)"
  $doc = Get-RegistryDocument $signals.package
  $tags = @{}
  foreach ($p in $doc.'dist-tags'.PSObject.Properties) { $tags[$p.Name] = $p.Value }
  $candidates = @($tags.Values) + @($doc.versions.PSObject.Properties.Name)
  $latest = if ($Version) { $Version } else { Get-MaxVersion $candidates }
  $script:UpstreamVersion = $latest
  $script:LocalIndex = $null
  $mode = 'npm'
  Write-Host ("    手册版本: {0}" -f $guideVersion)
  Write-Host ("    上游版本: {0}  (dist-tags: {1})" -f $latest, (($tags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
}

$isSame = (Compare-SemVer $guideVersion $script:UpstreamVersion) -eq 0
if ($isSame -and -not $Always) {
  Write-Host "手册与上游版本一致（$guideVersion），跳过探针。使用 -Always 可强制核对。" -ForegroundColor Green
  if ($GitHubOutput -and $env:GITHUB_OUTPUT) {
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "drift=false"
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "guide=$guideVersion"
    Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "upstream=$($script:UpstreamVersion)"
  }
  exit 0
}

Write-Step ("执行 {0} 条探针" -f $signals.probes.Count)
$results = foreach ($probe in $signals.probes) { Invoke-Probe $probe }

$drift = @($results | Where-Object { $_.status -ne 'ok' })

# 指纹由上游版本与漂移项组成，供 CI 对同一批问题只提醒一次。
$driftKey = ($drift | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.expected, $_.actual } | Sort-Object) -join "`n"
$fingerprint = ''
if ($drift.Count -gt 0 -and $null -ne $script:UpstreamVersion) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("$($script:UpstreamVersion)`n$driftKey")
    $fingerprint = (-join ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })).Substring(0, 16)
  }
  finally { $sha.Dispose() }
}
$driftIds = ($drift | ForEach-Object { $_.id }) -join ','

$summary = [ordered]@{
  total = @($results).Count
  ok = @($results | Where-Object { $_.status -eq 'ok' }).Count
  drift = $drift.Count
}

$report = [ordered]@{
  generatedAt = (Get-Date).ToUniversalTime().ToString('o')
  guideVersion = $guideVersion
  upstreamVersion = $script:UpstreamVersion
  mode = $mode
  summary = $summary
  probes = @($results)
}

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$jsonPath = Join-Path $ReportDir ("dsh-drift-{0}-{1}.json" -f $script:UpstreamVersion, $stamp)
$mdPath = Join-Path $ReportDir ("dsh-drift-{0}-{1}.md" -f $script:UpstreamVersion, $stamp)
$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding utf8

$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# DSH 漂移报告：$($script:UpstreamVersion)")
[void]$md.AppendLine('')
[void]$md.AppendLine("- 手册版本：$guideVersion")
[void]$md.AppendLine("- 上游版本：$($script:UpstreamVersion)")
[void]$md.AppendLine("- 生成时间：$($report.generatedAt)")
[void]$md.AppendLine("- 结果：$($summary.ok)/$($summary.total) 一致，$($summary.drift) 项漂移")
[void]$md.AppendLine('')
[void]$md.AppendLine('| 探针 | 说明 | 状态 | 期望 | 实际 |')
[void]$md.AppendLine('|---|---|---|---|---|')
foreach ($r in $results) {
  $icon = switch ($r.status) { 'ok' { '✅' } 'drift' { '⚠️' } 'missing' { '❓' } default { '❗' } }
  $expected = if ($null -eq $r.expected) { '' } else { ([string]$r.expected) -replace '\|', '\|' }
  $actual = if ($null -eq $r.actual) { '' } else { ([string]$r.actual) -replace '\|', '\|' }
  [void]$md.AppendLine("| ``$($r.id)`` | $($r.title) | $icon $($r.status) | ``$expected`` | ``$actual`` |")
}
$md.ToString() | Set-Content -LiteralPath $mdPath -Encoding utf8

if ($Quiet -and $drift.Count -eq 0) {
  Write-Host ("全部探针通过（{0}/{0}），无漂移，无输出。" -f $summary.total) -ForegroundColor Green
}
else {
  $results | Format-Table -AutoSize @{ n = '状态'; e = { $_.status } }, id, title, expected, actual | Out-String | Write-Host

  if ($drift.Count -gt 0) {
    Write-Host ("检测到 {0} 项漂移，请更新 docs/ 与 signals.json。" -f $drift.Count) -ForegroundColor Yellow
    if ($fingerprint) { Write-Host ("漂移指纹：{0}" -f $fingerprint) -ForegroundColor Yellow }
    foreach ($d in $drift) { Write-Host ("  - {0}: {1}（期望 {2}，实际 {3}）" -f $d.id, $d.title, $d.expected, $d.actual) -ForegroundColor Yellow }
  }
  else {
    Write-Host '全部探针通过：数据收集端点与行为与手册一致。' -ForegroundColor Green
  }

  Write-Host ("报告：{0}" -f $mdPath)
}

if ($GitHubOutput -and $env:GITHUB_OUTPUT) {
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value ("drift={0}" -f ($(if ($drift.Count -gt 0) { 'true' } else { 'false' })))
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "guide=$guideVersion"
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "upstream=$($script:UpstreamVersion)"
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "report=$mdPath"
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "fingerprint=$fingerprint"
  Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "drift_ids=$driftIds"
}

if ($drift.Count -gt 0 -and -not $WarnOnly) { exit 1 }
exit 0
