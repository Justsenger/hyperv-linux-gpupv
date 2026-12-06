param(
    [Parameter(Mandatory)]$Card,
    [Parameter(Mandatory)][string]$Store,
    [ValidateSet('x86_64','aarch64')][string]$Arch
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/BundleTools.ps1"

if (-not $Arch) {
    $osArch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    $Arch = if ($osArch -eq 'Arm64') { 'aarch64' } else { 'x86_64' }
}
$expectedMachine = if ($Arch -eq 'aarch64') { 183 } else { 62 }
$storeNorm = $Store.TrimEnd('\', '/')

$script:OnlineDriverMap = $null
function Resolve-PublishedInf([string]$InfName) {
    if ([string]::IsNullOrWhiteSpace($InfName)) { return $null }
    if ($null -eq $script:OnlineDriverMap) {
        $script:OnlineDriverMap = @{}
        foreach ($d in @(Get-WindowsDriver -Online -ErrorAction SilentlyContinue)) {
            if ($d.Driver -and $d.OriginalFileName) {
                $script:OnlineDriverMap[$d.Driver.ToLowerInvariant()] = $d.OriginalFileName
            }
        }
    }
    $key = $InfName.Trim().ToLowerInvariant()
    if ($script:OnlineDriverMap.ContainsKey($key) -and [IO.File]::Exists($script:OnlineDriverMap[$key])) {
        return $script:OnlineDriverMap[$key]
    }
    $drv = Get-WindowsDriver -Online -Driver $InfName -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($drv -and $drv.OriginalFileName -and [IO.File]::Exists($drv.OriginalFileName)) {
        $script:OnlineDriverMap[$key] = $drv.OriginalFileName
        return $drv.OriginalFileName
    }
    return $null
}

function Get-InfDriverVersion([string]$InfPath) {
    if (-not [IO.File]::Exists($InfPath)) { return $null }
    foreach ($raw in [IO.File]::ReadLines($InfPath)) {
        $line = ($raw -split ';', 2)[0].Trim()
        if ($line -match '^DriverVer\s*=\s*[^,]+,\s*([0-9]+(?:\.[0-9]+)+)') {
            return $Matches[1]
        }
    }
    return $null
}

function Get-TargetElfFilesInDirectory([string]$DirectoryPath) {
    $results = [Collections.Generic.List[string]]::new()
    if (-not [IO.Directory]::Exists($DirectoryPath)) { return @() }
    $dirInfo = [IO.DirectoryInfo]::new($DirectoryPath)
    if ($dirInfo.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected package reparse point: $DirectoryPath"
    }
    $stack = [Collections.Generic.Stack[string]]::new()
    $stack.Push($dirInfo.FullName)
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in [IO.Directory]::GetDirectories($cur)) {
            $si = [IO.DirectoryInfo]::new($sub)
            if (-not $si.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                $stack.Push($si.FullName)
            }
        }
        foreach ($f in [IO.Directory]::GetFiles($cur)) {
            $fi = [IO.FileInfo]::new($f)
            if ($fi.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { continue }
            $meta = Read-Elf64Metadata $fi.FullName
            if ($null -ne $meta -and $meta.IsSupportedElf64 -and $meta.Machine -eq $expectedMachine -and ($meta.Type -in @(2, 3))) {
                $results.Add($fi.FullName)
            }
        }
    }
    return @($results)
}

function Add-StorePackage([hashtable]$PackagesMap, [string]$DirectoryPath) {
    $dir = Get-Item -LiteralPath $DirectoryPath
    if ($dir.Parent.FullName.TrimEnd('\', '/') -ine $storeNorm) {
        throw "Unexpected driver package location outside DriverStore: $DirectoryPath"
    }
    if ($dir.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected package reparse point: $DirectoryPath"
    }
    $PackagesMap[$dir.Name] = $dir.FullName
}

$inf = Resolve-PublishedInf $Card.Inf
if (-not $inf) { throw "Cannot resolve active INF location for $($Card.Inf)" }
$primary = (Get-Item -LiteralPath $inf).Directory
$packages = @{}
Add-StorePackage $packages $primary.FullName
$boundPackageNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
[void]$boundPackageNames.Add($primary.Name)

$scopeByPackage = @{}
$driverKey = (Get-PnpDeviceProperty -InstanceId $Card.Pnp -KeyName DEVPKEY_Device_Driver -ErrorAction Stop).Data
$regPath = "HKLM:/SYSTEM/CurrentControlSet/Control/Class/$driverKey"
$reg = Get-Item -LiteralPath $regPath
$values = [ordered]@{}

foreach ($name in ($reg.GetValueNames() | Where-Object { $_ -match 'WSL|OpenCLDriverName|LevelZeroDriverPath|DriverStorePathForComputeRuntime' })) {
    $values[$name] = @($reg.GetValue($name))
    foreach ($entry in $values[$name]) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        if ([IO.Directory]::Exists($entry)) {
            $actualDir = (Get-Item -LiteralPath $entry).FullName
            if ($actualDir.StartsWith("$storeNorm\", [StringComparison]::OrdinalIgnoreCase)) {
                $pkgName = $actualDir.Substring($storeNorm.Length + 1).Split('\')[0]
                $elfs = Get-TargetElfFilesInDirectory (Join-Path $storeNorm $pkgName)
                if ($elfs.Count -gt 0) {
                    Add-StorePackage $packages (Join-Path $storeNorm $pkgName)
                    [void]$boundPackageNames.Add($pkgName)
                }
            }
            continue
        }
        if (-not [IO.File]::Exists($entry)) { continue }
        $actual = (Get-Item -LiteralPath $entry).FullName
        $meta = Read-Elf64Metadata $actual
        if ($null -eq $meta) { continue }
        if (-not $actual.StartsWith("$storeNorm\", [StringComparison]::OrdinalIgnoreCase)) {
            throw "Registered ELF outside DriverStore: $actual"
        }
        if (-not ($meta.IsSupportedElf64 -and $meta.Machine -eq $expectedMachine -and ($meta.Type -in @(2, 3)))) {
            throw "Registered WSL ELF architecture mismatch: $actual"
        }
        $relAfterStore = $actual.Substring($storeNorm.Length + 1)
        $parts = $relAfterStore.Split('\')
        $pkgName = $parts[0]
        Add-StorePackage $packages (Join-Path $storeNorm $pkgName)
        [void]$boundPackageNames.Add($pkgName)
        if ($name -ieq 'UserModeDriverNameWsl' -and $parts.Count -gt 2) {
            $subScope = ($parts[1..($parts.Count - 2)] -join '\')
            $scopeByPackage[$pkgName] = $subScope
        }
    }
}

$companions = [Collections.Generic.List[object]]::new()

function Add-BoundExtensionInfs([string]$PnpInstanceId) {
    $extIds = @((Get-PnpDeviceProperty -InstanceId $PnpInstanceId -KeyName DEVPKEY_Device_ExtendedConfigurationIds -ErrorAction SilentlyContinue).Data)
    foreach ($extEntry in $extIds) {
        if ([string]::IsNullOrWhiteSpace($extEntry)) { continue }
        $oemInf = ($extEntry -split ':', 2)[0].Trim()
        if ($oemInf -notmatch '^[\w.-]+\.inf$') { continue }
        $extOriginal = Resolve-PublishedInf $oemInf
        if (-not $extOriginal) { continue }
        $extDir = (Get-Item -LiteralPath $extOriginal).Directory
        $elf = Get-TargetElfFilesInDirectory $extDir.FullName
        $companions.Add([pscustomobject]@{
            extension = $oemInf
            package = $extDir.Name
            linuxFiles = @($elf | ForEach-Object { [IO.Path]::GetFileName($_) })
        })
        [void]$boundPackageNames.Add($extDir.Name)
        if ($elf.Count -gt 0) {
            Add-StorePackage $packages $extDir.FullName
        }
    }
}

Add-BoundExtensionInfs $Card.Pnp

# Walk SoftwareComponent children recursively (handles nested Qualcomm/Intel SWC hierarchies).
$childQueue = [Collections.Generic.Queue[string]]::new()
$visitedChildren = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($cid in @((Get-PnpDeviceProperty -InstanceId $Card.Pnp -KeyName DEVPKEY_Device_Children -ErrorAction SilentlyContinue).Data)) {
    if ($cid -and $visitedChildren.Add($cid)) { $childQueue.Enqueue($cid) }
}
while ($childQueue.Count -gt 0) {
    $id = $childQueue.Dequeue()
    $child = Get-PnpDevice -InstanceId $id -PresentOnly -ErrorAction SilentlyContinue
    if (-not $child) { continue }
    foreach ($subId in @((Get-PnpDeviceProperty -InstanceId $id -KeyName DEVPKEY_Device_Children -ErrorAction SilentlyContinue).Data)) {
        if ($subId -and $visitedChildren.Add($subId)) { $childQueue.Enqueue($subId) }
    }
    if ($child.Class -ne 'SoftwareComponent') { continue }
    Add-BoundExtensionInfs $id
    $componentInf = (Get-PnpDeviceProperty -InstanceId $id -KeyName DEVPKEY_Device_DriverInfPath -ErrorAction SilentlyContinue).Data
    if (-not $componentInf) { continue }
    $component = Resolve-PublishedInf $componentInf
    if (-not $component) { continue }
    $directory = (Get-Item -LiteralPath $component).Directory
    $elf = Get-TargetElfFilesInDirectory $directory.FullName
    $companions.Add([pscustomobject]@{
        child = $id
        ref = $componentInf
        package = $directory.Name
        linuxFiles = @($elf | ForEach-Object { [IO.Path]::GetFileName($_) })
    })
    [void]$boundPackageNames.Add($directory.Name)
    if ($elf.Count -gt 0) {
        Add-StorePackage $packages $directory.FullName
    }
}

# Parse CopyINF scoped to active InfSection (falling back to architecture-applicable sections if unspecified).
function Get-ScopedCopyInfReferences([string]$InfPath, [string]$ActiveSec, [string]$TargetArch) {
    $dec = if ($TargetArch -eq 'aarch64') { 'arm64' } else { 'amd64' }
    $secs = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::OrdinalIgnoreCase)
    $cur = ''
    foreach ($raw in [IO.File]::ReadLines($InfPath)) {
        $l = ($raw -split ';', 2)[0].Trim()
        if (-not $l) { continue }
        if ($l -match '^\[([^\]]+)\]$') {
            $cur = $Matches[1].Trim()
            if (-not $secs.ContainsKey($cur)) { $secs[$cur] = [Collections.Generic.List[string]]::new() }
        } elseif ($cur) {
            $secs[$cur].Add($l)
        }
    }
    function Is-ArchApplicable([string]$SecName) {
        if ($SecName -match '(?:^|\.)(?:NT)?(amd64|arm64|x86|arm)(?:\.|$)') {
            return $Matches[1].ToLowerInvariant() -eq $dec
        }
        return $true
    }
    $targetSecs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($ActiveSec) {
        $q = [Collections.Generic.Queue[string]]::new()
        foreach ($sn in $secs.Keys) {
            if (($sn -ieq $ActiveSec -or $sn.StartsWith("$ActiveSec.", [StringComparison]::OrdinalIgnoreCase)) -and (Is-ArchApplicable $sn)) {
                if ($targetSecs.Add($sn)) { $q.Enqueue($sn) }
            }
        }
        while ($q.Count -gt 0) {
            $s = $q.Dequeue()
            if (-not $secs.ContainsKey($s)) { continue }
            foreach ($line in $secs[$s]) {
                if ($line -match '^Needs\s*=\s*(.+)$') {
                    foreach ($nd in $Matches[1].Split(',')) {
                        $n = $nd.Trim(' ', '"')
                        if ($n -and $secs.ContainsKey($n) -and $targetSecs.Add($n)) { $q.Enqueue($n) }
                    }
                }
            }
        }
    }
    if ($targetSecs.Count -eq 0) {
        foreach ($sn in $secs.Keys) {
            if (Is-ArchApplicable $sn) { [void]$targetSecs.Add($sn) }
        }
    }
    $refsOut = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sn in $targetSecs) {
        if (-not $secs.ContainsKey($sn)) { continue }
        foreach ($line in $secs[$sn]) {
            if ($line -match '^CopyINF\s*=\s*(.+)$') {
                foreach ($part in $Matches[1].Split(',')) {
                    $clean = ($part.Trim(' ', '"') -replace '/', '\')
                    if ($clean) { [void]$refsOut.Add($clean) }
                }
            }
        }
    }
    return @($refsOut | Sort-Object)
}

$activeSection = if ($null -ne $Card.PSObject.Properties['InfSection']) { [string]$Card.InfSection } else { '' }
$primaryVer = Get-InfDriverVersion $inf
$refs = Get-ScopedCopyInfReferences $inf $activeSection $Arch

foreach ($ref in $refs) {
    if ($ref -notmatch '^[\w.\\-]+\.inf$' -or [IO.Path]::IsPathRooted($ref) -or ($ref.Split('\') -contains '..')) {
        throw "Unexpected CopyINF entry: $ref"
    }
    $leaf = Split-Path -Leaf $ref
    $embedded = Join-Path $primary.FullName $ref
    $candidates = @(Get-ChildItem -LiteralPath $storeNorm -Directory -Filter ($leaf + '_*') | Where-Object {
        Test-Path -LiteralPath (Join-Path $_.FullName $leaf)
    })
    if ($candidates.Count -gt 1 -and (Test-Path -LiteralPath $embedded)) {
        $hash = Get-FileSha256Hex $embedded
        $exactHash = @($candidates | Where-Object { (Get-FileSha256Hex (Join-Path $_.FullName $leaf)) -eq $hash })
        if ($exactHash.Count -gt 0) { $candidates = $exactHash }
    }

    $elfCandidates = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $candidates) {
        $elf = Get-TargetElfFilesInDirectory $candidate.FullName
        $companions.Add([pscustomobject]@{
            ref = $ref
            package = $candidate.Name
            linuxFiles = @($elf | ForEach-Object { [IO.Path]::GetFileName($_) })
        })
        if ($elf.Count -gt 0) {
            $elfCandidates.Add($candidate)
        }
    }

    if ($elfCandidates.Count -gt 1) {
        $boundMatches = @($elfCandidates | Where-Object { $boundPackageNames.Contains($_.Name) })
        if ($boundMatches.Count -eq 1) {
            $elfCandidates = [Collections.Generic.List[object]]@($boundMatches)
        } elseif ($primaryVer) {
            $verMatches = @($elfCandidates | Where-Object { (Get-InfDriverVersion (Join-Path $_.FullName $leaf)) -ieq $primaryVer })
            if ($verMatches.Count -eq 1) {
                $elfCandidates = [Collections.Generic.List[object]]@($verMatches)
            }
        }
    }

    if ($elfCandidates.Count -gt 1) {
        throw "Ambiguous Linux companion package for $ref"
    }
    if ($elfCandidates.Count -eq 1) {
        Add-StorePackage $packages $elfCandidates[0].FullName
    }
    if (-not $candidates.Count) {
        $companions.Add([pscustomobject]@{
            ref = $ref
            package = $null
            embedded = (Test-Path -LiteralPath $embedded)
            linuxFiles = @()
        })
    }
}

$elfFiles = @(foreach ($kv in ($packages.GetEnumerator() | Sort-Object Name)) {
    $pkgName = $kv.Key
    $pkgPath = $kv.Value
    $allInPkg = Get-TargetElfFilesInDirectory $pkgPath
    if ($scopeByPackage.ContainsKey($pkgName)) {
        $sc = $scopeByPackage[$pkgName]
        $allInPkg = @($allInPkg | Where-Object {
            $rel = $_.Substring($pkgPath.TrimEnd('\', '/').Length + 1)
            (-not $rel.Contains('\')) -or $rel.StartsWith("$sc\", [StringComparison]::OrdinalIgnoreCase)
        })
    }
    $allInPkg
})

$umd = [bool](@($values['UserModeDriverNameWsl']) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
$notes = @()
if ($Card.Pnp -like '*VEN_10DE&DEV_1F15*' -and $Card.Driver -eq '32.0.16.1742') {
    $notes += '本机 RTX 2060 在 Debian 12 双卡来宾通过 CUDA 和 D3D12 数值验证。NVML 仍可能产生 dxgkio_escape -22。参见 artifacts/reports/phase1/results.md。'
}
if ($Card.Pnp -like '*VEN_8086*') {
    if (-not $umd) {
        $notes += '缺少已注册且存在的 Intel WSL 用户态驱动。请核对显示驱动版本及伴随 INF 包。'
    } else {
        $notes += '来宾使用 gpupv-guest verify 测试 D3D12 Compute。有 GPU OpenCL ICD 时会加验 OpenCL；可选视频使用 --with-video。'
    }
    if ($Card.Driver -eq '32.0.101.6876' -and $Card.Pnp -like '*DEV_9A49*') {
        $notes += '本机 Debian 12 来宾的 Iris Xe 验证了 D3D12 的 64 项和 OpenCL 的 32 项计算结果。单独运行 Intel OpenCL 时仍有两条 dxgkio_reserve_gpu_va -75，详见 artifacts/reports/phase1/compute-isolated/opencl.dmesg。'
        if ($reg.GetValueNames() -notcontains 'DXCoreWSLAttributes') {
            $notes += '适配器键缺少 DXCoreWSLAttributes。实测 DXCore 对此值的查询由宿主返回 0xc0000034，旧版 DX9/10/11 UMD 名称查询返回 0xc000000d。同一进程随后成功创建 D3D12 设备并完成 64 项计算回读。'
        }
    }
}

[pscustomobject]@{
    name = $Card.Name
    version = $Card.Driver
    inf = $inf
    infSection = $activeSection
    primary = $primary.Name
    packages = @($packages.Values | Sort-Object)
    packageMap = $packages
    scopeByPackage = $scopeByPackage
    registry = $values
    companions = @($companions)
    linuxFiles = $elfFiles
    wslUmdPresent = $umd
    notes = $notes
}
