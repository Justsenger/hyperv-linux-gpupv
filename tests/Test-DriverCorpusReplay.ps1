# Replay Build-LinuxDriverPlan & Read-Elf64Metadata against the 4-vendor driver corpus when present locally.
param(
    [string]$CorpusRoot = $env:GPUPV_DRIVER_CORPUS_ROOT
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../host/BundleTools.ps1"

if ([string]::IsNullOrWhiteSpace($CorpusRoot)) {
    Write-Host 'Skipping local corpus replay (pass -CorpusRoot or set GPUPV_DRIVER_CORPUS_ROOT).'
    return
}
$dbPath = Join-Path $CorpusRoot '03_analysis\db\driver_corpus.db'
$extractedRoot = Join-Path $CorpusRoot '02_extracted'
if (-not (Test-Path -LiteralPath $dbPath) -or -not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Host "Skipping local corpus replay (corpus DB or node not present at $dbPath)."
    return
}

$querySql = @'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(process.env.GPUPV_CORPUS_DB, { readOnly: true });
const rows = db.prepare(`
  SELECT p.package_id, p.vendor, p.extract_relpath, p.extracted_bytes, b.file_relpath, b.file_name, b.machine_arch, b.elf_soname, b.elf_needed, b.sha256
  FROM binary_abi b
  JOIN packages p ON p.package_id = b.package_id
  WHERE b.format = 'ELF' AND b.machine_arch IN ('x86_64', 'aarch64')
  ORDER BY p.vendor, p.extracted_bytes ASC, p.package_id, b.file_relpath
`).all();
const scopes = new Map();
for (const r of rows) {
  const compDir = path.win32.dirname(r.file_relpath);
  const k = JSON.stringify([r.package_id, r.vendor, r.extract_relpath, compDir, r.machine_arch]);
  if (!scopes.has(k)) scopes.set(k, []);
  scopes.get(k).push(r);
}
const out = [];
for (const [k, items] of scopes.entries()) {
  const [packageId, vendor, extractRel, compDir, arch] = JSON.parse(k);
  out.push({ packageId, vendor, extractRel, compDir, arch, elfCount: items.length });
}
console.log(JSON.stringify(out));
db.close();
'@
$env:GPUPV_CORPUS_DB = $dbPath
try {
    $jsonScopes = $querySql | node -
} finally {
    Remove-Item Env:\GPUPV_CORPUS_DB -ErrorAction SilentlyContinue
}

$scopes = ConvertFrom-Json -InputObject $jsonScopes
if (-not $scopes -or $scopes.Count -eq 0) {
    throw 'Empty ELF scope set from driver_corpus.db'
}

$checkedScopes = 0
$onDiskTested = 0
$byVendor = @{}

foreach ($sc in $scopes) {
    $checkedScopes++
    if (-not $byVendor.ContainsKey($sc.vendor)) { $byVendor[$sc.vendor] = 0 }
    $byVendor[$sc.vendor]++

    if (-not $sc.extractRel) { continue }
    $compFull = Join-Path $CorpusRoot (Join-Path $sc.extractRel $sc.compDir)
    if (-not (Test-Path -LiteralPath $compFull -PathType Container)) { continue }

    $vendorTestedKey = "tested_$($sc.vendor)"
    if (-not $byVendor.ContainsKey($vendorTestedKey)) { $byVendor[$vendorTestedKey] = 0 }
    if ($byVendor[$vendorTestedKey] -ge 2) { continue }

    $plan = Build-LinuxDriverPlan -Arch $sc.arch -AdapterInputs @(
        @{
            Name = "$($sc.vendor)-$($sc.packageId.Substring(0,8))"
            InfSection = ''
            Packages = @{ "pkg_$($sc.packageId.Substring(0,12))" = $compFull }
            ScopeByPackage = @{}
        }
    )
    if ($plan.Stats.TargetElfCount -lt 1 -or $plan.Links.Count -lt 1) {
        throw "Empty plan produced for $($sc.vendor) scope $compFull"
    }
    if ($sc.vendor -eq 'Qualcomm' -and -not $plan.Links.Contains('liba4xcompiler.so')) {
        throw "Qualcomm scope $compFull missing liba4xcompiler.so SONAME alias"
    }
    $byVendor[$vendorTestedKey]++
    $onDiskTested++
}

$replayScript = Join-Path $CorpusRoot '03_analysis\distilled\07_linux_and_master_gate\replay_linux_so.cjs'
if (Test-Path -LiteralPath $replayScript) {
    $replayOut = node $replayScript
    if ($LASTEXITCODE -ne 0) {
        throw "Corpus replay_linux_so.cjs failed: $replayOut"
    }
    $replayObj = ConvertFrom-Json -InputObject $replayOut
    if ($replayObj.residuals -ne 0) {
        throw "Corpus replay reported $($replayObj.residuals) residuals"
    }
    Write-Host "Corpus SQLite gate passed: packages=$($replayObj.packages), withElf=$($replayObj.withElf), scopes=$($replayObj.componentScopes), aliases=$($replayObj.aliases), loaderWins=$($replayObj.loaderWins), residuals=$($replayObj.residuals)"
}

Write-Host "Build-LinuxDriverPlan real-binary corpus verification passed: indexedScopes=$checkedScopes, onDiskComponentDirsTested=$onDiskTested"
