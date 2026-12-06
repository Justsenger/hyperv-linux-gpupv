$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../host/BundleTools.ps1"

function New-SyntheticElf64 {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$Type = 3,
        [int]$Machine = 62,
        [string]$Soname = $null,
        [string[]]$Needed = @(),
        [switch]$WithInterp,
        [byte]$PayloadTag = 1
    )
    $strList = [Collections.Generic.List[byte]]::new()
    $strList.Add(0)
    function Add-Str([string]$s) {
        $off = $strList.Count
        $bytes = [Text.Encoding]::UTF8.GetBytes($s)
        foreach ($b in $bytes) { $strList.Add($b) }
        $strList.Add(0)
        return $off
    }
    $sonameOff = if ($Soname) { Add-Str $Soname } else { -1 }
    $neededOffs = @(foreach ($n in $Needed) { Add-Str $n })
    $strBytes = $strList.ToArray()

    $dynEntries = [Collections.Generic.List[object]]::new()
    if ($sonameOff -ge 0) { $dynEntries.Add(@(14L, [uint64]$sonameOff)) }
    foreach ($no in $neededOffs) { $dynEntries.Add(@(1L, [uint64]$no)) }
    $strtabOffset = 512
    $dynEntries.Add(@(5L, [uint64](0x1000 + $strtabOffset)))
    $dynEntries.Add(@(10L, [uint64]$strBytes.Length))
    $dynEntries.Add(@(0L, [uint64]0))

    $dynBytes = New-Object byte[] ($dynEntries.Count * 16)
    for ($i = 0; $i -lt $dynEntries.Count; $i++) {
        [Array]::Copy([BitConverter]::GetBytes([int64]$dynEntries[$i][0]), 0, $dynBytes, $i * 16, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]$dynEntries[$i][1]), 0, $dynBytes, $i * 16 + 8, 8)
    }

    $dynFileOffset = $strtabOffset + $strBytes.Length
    $totalLen = $dynFileOffset + $dynBytes.Length + 16
    $file = New-Object byte[] $totalLen
    $file[$totalLen - 1] = $PayloadTag

    # ELF64 header
    $magic = [byte[]](0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0)
    [Array]::Copy($magic, 0, $file, 0, $magic.Length)
    [Array]::Copy([BitConverter]::GetBytes([uint16]$Type), 0, $file, 16, 2)
    [Array]::Copy([BitConverter]::GetBytes([uint16]$Machine), 0, $file, 18, 2)
    [Array]::Copy([BitConverter]::GetBytes([uint32]1), 0, $file, 20, 4)
    [Array]::Copy([BitConverter]::GetBytes([uint64]64), 0, $file, 32, 8)
    [Array]::Copy([BitConverter]::GetBytes([uint16]64), 0, $file, 52, 2)
    [Array]::Copy([BitConverter]::GetBytes([uint16]56), 0, $file, 54, 2)
    $phCount = if ($WithInterp) { 3 } else { 2 }
    [Array]::Copy([BitConverter]::GetBytes([uint16]$phCount), 0, $file, 56, 2)

    function Write-Phdr([int]$Idx, [uint32]$PType, [uint64]$POff, [uint64]$PVaddr, [uint64]$PSize) {
        $base = 64 + $Idx * 56
        [Array]::Copy([BitConverter]::GetBytes($PType), 0, $file, $base, 4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]5), 0, $file, $base + 4, 4)
        [Array]::Copy([BitConverter]::GetBytes($POff), 0, $file, $base + 8, 8)
        [Array]::Copy([BitConverter]::GetBytes($PVaddr), 0, $file, $base + 16, 8)
        [Array]::Copy([BitConverter]::GetBytes($PVaddr), 0, $file, $base + 24, 8)
        [Array]::Copy([BitConverter]::GetBytes($PSize), 0, $file, $base + 32, 8)
        [Array]::Copy([BitConverter]::GetBytes($PSize), 0, $file, $base + 40, 8)
        [Array]::Copy([BitConverter]::GetBytes([uint64]0x1000), 0, $file, $base + 48, 8)
    }

    Write-Phdr 0 1 0 0x1000 ([uint64]$totalLen)
    Write-Phdr 1 2 ([uint64]$dynFileOffset) ([uint64](0x1000 + $dynFileOffset)) ([uint64]$dynBytes.Length)
    if ($WithInterp) {
        $interpBytes = [Text.Encoding]::ASCII.GetBytes("/lib64/ld-linux-x86-64.so.2`0")
        [Array]::Copy($interpBytes, 0, $file, 400, $interpBytes.Length)
        Write-Phdr 2 3 400 (0x1000 + 400) ([uint64]$interpBytes.Length)
    }

    [Array]::Copy($strBytes, 0, $file, $strtabOffset, $strBytes.Length)
    [Array]::Copy($dynBytes, 0, $file, $dynFileOffset, $dynBytes.Length)
    [IO.File]::WriteAllBytes($Path, $file)
}

function New-SyntheticPe {
    param([Parameter(Mandatory)][string]$Path)
    $buf = New-Object byte[] 128
    $buf[0] = 0x4D; $buf[1] = 0x5A
    [Array]::Copy([BitConverter]::GetBytes([uint32]0x80 - 4), 0, $buf, 0x3C, 4)
    $buf[0x7C] = 0x50; $buf[0x7D] = 0x45; $buf[0x7E] = 0; $buf[0x7F] = 0
    [IO.File]::WriteAllBytes($Path, $buf)
}

Assert-BundleArchitecture @{ schemaVersion = 1; arch = 'aarch64' } 'aarch64'
Assert-BundleArchitecture @{ schemaVersion = 2; arch = 'x86_64' } 'x86_64'
$rejected = $false
try { Assert-BundleArchitecture @{ schemaVersion = 2; arch = 'aarch64' } 'x86_64' } catch { $rejected = $true }
if (-not $rejected) { throw 'Wrong architecture accepted' }
$rejectedBadSchema = $false
try { Assert-BundleArchitecture @{ schemaVersion = 99; arch = 'x86_64' } 'x86_64' } catch { $rejectedBadSchema = $true }
if (-not $rejectedBadSchema) { throw 'Unsupported schemaVersion accepted' }

$tempRoot = New-UniqueTempDirectory 'linuxpv-contract-test-'
try {
    $dest = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'lib'))
    $first = Join-Path $tempRoot 'first'
    $second = Join-Path $tempRoot 'second'
    [IO.File]::WriteAllText($first, 'one')
    [IO.File]::WriteAllText($second, 'one')
    Add-DriverFile $first $dest.FullName 'alias.so'
    Add-DriverFile $second $dest.FullName 'alias.so'
    [IO.File]::WriteAllText($second, 'two')
    $rejected = $false
    try { Add-DriverFile $second $dest.FullName 'alias.so' } catch { $rejected = $true }
    if (-not $rejected -or [IO.File]::ReadAllText((Join-Path $dest.FullName 'alias.so')) -ne 'one') {
        throw 'Collision check failed'
    }

    $infPath = Join-Path $tempRoot 'dual.inf'
    @(
        '[Strings]', 'LxssSub="lxss\lib"',
        '[DestinationDirs.NTamd64]', 'Export.NTamd64=11,%LxssSub%',
        '[DestinationDirs.NTarm64]', 'Export.NTarm64=11,"lxss\lib"',
        '[Export.NTamd64]', 'driver.so,x64.so', '@DirectCase.so',
        '[Export.NTarm64]', 'driver.so,arm64.so'
    ) | Set-Content -LiteralPath $infPath
    foreach ($arch in @('x86_64', 'aarch64')) {
        $map = & "$PSScriptRoot/../host/Get-WslFileMap.ps1" -Inf $infPath -Arch $arch
        $expected = if ($arch -eq 'x86_64') { 'x64.so' } else { 'arm64.so' }
        if ($map['driver.so'] -cne $expected) { throw "Wrong INF alias for $arch" }
    }
    if ($map.ContainsKey('DirectCase.so')) { throw 'Leaked amd64 section into arm64' }
    $x64Map = & "$PSScriptRoot/../host/Get-WslFileMap.ps1" -Inf $infPath -Arch 'x86_64'
    if ($x64Map['DirectCase.so'] -cne 'DirectCase.so' -or $x64Map.ContainsKey('directcase.so')) {
        throw 'Lost case-sensitive @file INF alias'
    }
    'Architecture-decorated & case-sensitive INF aliases: passed'

    # Test PE detection vs non-PE data starting with MZ
    $pePath = Join-Path $tempRoot 'win32.dll'
    $mzDataPath = Join-Path $tempRoot 'nvcubins.bin'
    New-SyntheticPe -Path $pePath
    [IO.File]::WriteAllBytes($mzDataPath, [byte[]](0x4D, 0x5A, 1, 2, 3, 4, 5, 6))
    if (-not (Test-WindowsPeFile $pePath) -or (Test-WindowsPeFile $mzDataPath)) {
        throw 'Windows PE signature detection failed'
    }

    # Test 4-vendor ELF PT_DYNAMIC synthesis: Qualcomm X1/X2 + Hexagon DSP skip
    $qcomPkg = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'qcdx8380.inf_arm64_test')).FullName
    New-SyntheticElf64 -Path (Join-Path $qcomPkg 'libqcdx12arm64wslum.so') -Machine 183 -Soname 'libqcdx12arm64wslum.so' -Needed @('libc.so.6')
    New-SyntheticElf64 -Path (Join-Path $qcomPkg 'qcgpuarm64compilercore.so') -Machine 183 -Soname 'liba4xcompiler.so' -Needed @('libstdc++.so.6', 'libc.so.6')
    # Hexagon DSP ELF (machine = 164) must be silently ignored, not crash ISO build
    New-SyntheticElf64 -Path (Join-Path $qcomPkg 'libQnnHtpV81Skel.so') -Machine 164
    New-SyntheticPe -Path (Join-Path $qcomPkg 'qcdx12arm64um.dll')
    [IO.File]::WriteAllText((Join-Path $qcomPkg 'shader.json'), '{}')

    $qcomPlan = Build-LinuxDriverPlan -Arch 'aarch64' -AdapterInputs @(
        @{ Name = 'Adreno X1'; InfSection = ''; Packages = @{ 'qcdx8380.inf_arm64_test' = $qcomPkg }; ScopeByPackage = @{} }
    )
    if ($qcomPlan.Links['liba4xcompiler.so'] -cne '../drivers/qcdx8380.inf_arm64_test/qcgpuarm64compilercore.so') {
        throw 'Qualcomm X1/X2 non-lib* SONAME liba4xcompiler.so not synthesized'
    }
    if ($qcomPlan.Links.Contains('libQnnHtpV81Skel.so') -or
        ($qcomPlan.CopyEntries.DestRelPosix -contains 'qcdx8380.inf_arm64_test/libQnnHtpV81Skel.so') -or
        ($qcomPlan.CopyEntries.DestRelPosix -contains 'qcdx8380.inf_arm64_test/qcdx12arm64um.dll') -or
        ($qcomPlan.CopyEntries.DestRelPosix -notcontains 'qcdx8380.inf_arm64_test/shader.json')) {
        throw 'Qualcomm PE/DSP stripping or data preservation failed'
    }

    # Test NVIDIA loader precedence + ET_EXEC tool + AMD non-lib* SONAME
    $nvPkg = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'nvinsi.inf_amd64_test')).FullName
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'libcuda_loader.so') -Machine 62 -Soname 'libcuda.so.1' -Needed @('libc.so.6') -PayloadTag 11
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'libcuda.so.1.1') -Machine 62 -Soname 'libcuda.so.1' -Needed @('libc.so.6') -PayloadTag 22
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'libnvidia-ml_loader.so') -Machine 62 -Soname 'libnvidia-ml.so.1' -Needed @('libc.so.6') -PayloadTag 33
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'libnvidia-ml.so.1') -Machine 62 -Soname 'libnvidia-ml.so.1' -Needed @('libc.so.6') -PayloadTag 44
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'nvidia-smi') -Type 2 -Machine 62 -Needed @('libc.so.6') -WithInterp -PayloadTag 55
    # GPU device shader ELF (EM_CUDA = 190) and Wine/Proton NGX DLLs (_nvngx.dll) must be preserved in drivers/, while ordinary WDDM DLLs and RISC-V GSP firmware (243) are stripped.
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'kernel_sm89.cubin') -Machine 190 -PayloadTag 56
    New-SyntheticElf64 -Path (Join-Path $nvPkg 'gsp_tu10x.bin') -Machine 243 -PayloadTag 57
    New-SyntheticPe -Path (Join-Path $nvPkg '_nvngx.dll')
    New-SyntheticPe -Path (Join-Path $nvPkg 'nvngx_dlss.dll')
    New-SyntheticPe -Path (Join-Path $nvPkg 'nvwgf2umx.dll')
    $nvSibDir = [IO.Directory]::CreateDirectory((Join-Path $nvPkg 'opencl')).FullName
    New-SyntheticElf64 -Path (Join-Path $nvSibDir 'libnvidia-opencl.so.1') -Machine 62 -Soname 'libnvidia-opencl.so.1' -Needed @('libc.so.6') -PayloadTag 58
    [IO.File]::WriteAllBytes((Join-Path $nvPkg 'nvcubins.bin'), [byte[]](1, 2, 3, 4))

    $amdPkg = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'u0417693.inf_amd64_test')).FullName
    $amdSub = [IO.Directory]::CreateDirectory((Join-Path $amdPkg 'B417693')).FullName
    New-SyntheticElf64 -Path (Join-Path $amdSub 'amdxc64.so') -Machine 62 -Soname 'amdxc64.so.1' -Needed @('libc.so.6') -PayloadTag 66

    $dualPlan = Build-LinuxDriverPlan -Arch 'x86_64' -AdapterInputs @(
        @{ Name = 'RTX Test'; InfSection = ''; Packages = @{ 'nvinsi.inf_amd64_test' = $nvPkg }; ScopeByPackage = @{} },
        @{ Name = 'Radeon Test'; InfSection = ''; Packages = @{ 'u0417693.inf_amd64_test' = $amdPkg }; ScopeByPackage = @{} }
    )
    foreach ($cudaAlias in @('libcuda.so', 'libcuda.so.1', 'libcuda_loader.so')) {
        if ($dualPlan.Links[$cudaAlias] -cne '../drivers/nvinsi.inf_amd64_test/libcuda_loader.so') {
            throw "Loader precedence failed for $cudaAlias"
        }
    }
    if ($dualPlan.Links.Contains('libcuda.so.1.1')) {
        throw 'Unmapped raw libcuda.so.1.1 leaked into public lib/ links'
    }
    foreach ($mlAlias in @('libnvidia-ml.so', 'libnvidia-ml.so.1', 'libnvidia-ml_loader.so')) {
        if ($dualPlan.Links[$mlAlias] -cne '../drivers/nvinsi.inf_amd64_test/libnvidia-ml_loader.so') {
            throw "NVML loader precedence failed for $mlAlias"
        }
    }
    if ($dualPlan.Links['amdxc64.so.1'] -cne '../drivers/u0417693.inf_amd64_test/B417693/amdxc64.so') {
        throw 'AMD amdxc64.so.1 SONAME link missing'
    }
    if ($dualPlan.Executables -notcontains 'nvidia-smi' -or
        $dualPlan.CopyEntries.DestRelPosix -notcontains 'nvinsi.inf_amd64_test/libcuda.so.1.1' -or
        $dualPlan.CopyEntries.DestRelPosix -notcontains 'nvinsi.inf_amd64_test/nvcubins.bin' -or
        $dualPlan.CopyEntries.DestRelPosix -notcontains 'nvinsi.inf_amd64_test/kernel_sm89.cubin' -or
        $dualPlan.CopyEntries.DestRelPosix -notcontains 'nvinsi.inf_amd64_test/_nvngx.dll' -or
        $dualPlan.CopyEntries.DestRelPosix -notcontains 'nvinsi.inf_amd64_test/nvngx_dlss.dll' -or
        $dualPlan.CopyEntries.DestRelPosix -contains 'nvinsi.inf_amd64_test/nvwgf2umx.dll' -or
        $dualPlan.CopyEntries.DestRelPosix -contains 'nvinsi.inf_amd64_test/gsp_tu10x.bin' -or
        $dualPlan.Links.Contains('kernel_sm89.cubin') -or
        $dualPlan.Links['libnvidia-opencl.so.1'] -cne '../drivers/nvinsi.inf_amd64_test/opencl/libnvidia-opencl.so.1') {
        throw 'Executable detection, GPU shader ELF / NGX DLL preservation, or sibling subdir export failed'
    }

    # Test missing vendor DT_NEEDED rejection
    $brokenPkg = [IO.Directory]::CreateDirectory((Join-Path $tempRoot 'broken.inf_amd64_test')).FullName
    New-SyntheticElf64 -Path (Join-Path $brokenPkg 'libigc.so') -Machine 62 -Soname 'libigc.so' -Needed @('libLLVM-99-missing.so', 'libc.so.6')
    $missingRejected = $false
    try {
        Build-LinuxDriverPlan -Arch 'x86_64' -AdapterInputs @(
            @{ Name = 'Broken GPU'; InfSection = ''; Packages = @{ 'broken.inf_amd64_test' = $brokenPkg }; ScopeByPackage = @{} }
        ) | Out-Null
    } catch {
        $missingRejected = $true
    }
    if (-not $missingRejected) { throw 'Missing vendor DT_NEEDED was not rejected' }

    # Test Read-BundleMetadata on schemaVersion 2 solid archive
    $v2ZipPath = Join-Path $tempRoot 'bundle-v2.zip'
    $lib1 = Join-Path $tempRoot 'libdxcore.so'
    $lib2 = Join-Path $tempRoot 'libd3d12.so'
    $lib3 = Join-Path $tempRoot 'libd3d12core.so'
    $prb = Join-Path $tempRoot 'probe'
    $xzDummy = Join-Path $tempRoot 'modules.tar.xz'
    New-SyntheticElf64 -Path $lib1 -Machine 62 -Soname 'libdxcore.so' -PayloadTag 1
    New-SyntheticElf64 -Path $lib2 -Machine 62 -Soname 'libd3d12.so' -PayloadTag 2
    New-SyntheticElf64 -Path $lib3 -Machine 62 -Soname 'libd3d12core.so' -PayloadTag 3
    New-SyntheticElf64 -Path $prb -Type 2 -Machine 62 -WithInterp -PayloadTag 4
    [IO.File]::WriteAllBytes($xzDummy, [byte[]](0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 1, 2, 3, 4))
    $pinnedFixture = @(
        [pscustomobject]@{ name = 'libdxcore.so'; sha256 = (Get-FileSha256Hex $lib1) },
        [pscustomobject]@{ name = 'libd3d12.so'; sha256 = (Get-FileSha256Hex $lib2) },
        [pscustomobject]@{ name = 'libd3d12core.so'; sha256 = (Get-FileSha256Hex $lib3) }
    )
    $xzSha = Get-FileSha256Hex $xzDummy
    $prbSha = Get-FileSha256Hex $prb
    $kernelsArr = @(@{
        arch = 'x86_64'; release = '6.8.0-45-generic'; name = 'dxgkrnl';
        vermagic = '6.8.0-45-generic SMP preempt mod_unload '; srcversion = 'ABC';
        sha256 = ('a' * 64); targets = @('ubuntu-24.04')
    })
    $manifestObj = @{
        schemaVersion = 2; arch = 'x86_64'; version = 'v0.3.0';
        libraries = @{
            'libdxcore.so' = $pinnedFixture[0].sha256;
            'libd3d12.so' = $pinnedFixture[1].sha256;
            'libd3d12core.so' = $pinnedFixture[2].sha256
        };
        probeSha256 = $prbSha;
        modulesArchive = 'prebuilt/modules.tar.xz';
        modulesSha256 = $xzSha;
        kernels = $kernelsArr
    }
    $z = [IO.Compression.ZipFile]::Open($v2ZipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $lib1, 'lib/libdxcore.so') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $lib2, 'lib/libd3d12.so') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $lib3, 'lib/libd3d12core.so') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $prb, 'guest/d3d12-compute') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $xzDummy, 'prebuilt/modules.tar.xz') | Out-Null
        $idxEntry = $z.CreateEntry('prebuilt/index.json')
        $w1 = [IO.StreamWriter]::new($idxEntry.Open()); $w1.Write((ConvertTo-Json -InputObject $kernelsArr -Depth 5)); $w1.Dispose()
        $manEntry = $z.CreateEntry('manifest.json')
        $w2 = [IO.StreamWriter]::new($manEntry.Open()); $w2.Write((ConvertTo-Json -InputObject $manifestObj -Depth 6)); $w2.Dispose()
    } finally {
        $z.Dispose()
    }
    $zr = [IO.Compression.ZipFile]::OpenRead($v2ZipPath)
    try {
        $parsedMeta = Read-BundleMetadata $zr 'x86_64' $pinnedFixture
        if ($parsedMeta['schemaVersion'] -ne 2 -or $parsedMeta['modulesSha256'] -cne $xzSha) {
            throw 'Read-BundleMetadata v2 failed'
        }
    } finally {
        $zr.Dispose()
    }
    'ELF PT_DYNAMIC SONAME, loader precedence, DSP/PE stripping, DT_NEEDED closure, and schemaVersion 2 bundle check: passed'
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
'architecture mismatch, matching aliases, conflicting aliases: passed'

$cards = @(
    [pscustomobject]@{ Name = 'GPU'; Instance = 'pci-a\GPUPARAV'; Instances = @('pci-a', 'pci-a\GPUPARAV'); Pnp = 'pnp-a' },
    [pscustomobject]@{ Name = 'GPU'; Instance = 'pci-b'; Instances = @('pci-b'); Pnp = 'pnp-b' }
)
$selected = @(Get-SelectedGpu $cards @('pci-a', 'pci-b'))
if ($selected.Count -ne 2) { throw 'Lost multi-GPU or multi-interface selection' }
foreach ($ids in (,@('GPU') + ,@('pci-a', 'absent') + ,@('pci-a', 'pci-a\GPUPARAV') + ,@('pci-b', 'pci-b'))) {
    $rejected = $false
    try { Get-SelectedGpu $cards $ids | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw "Invalid selection accepted: $ids" }
}
if ((ConvertTo-CanonicalGpuId '\\?\PCI#VEN_8086&DEV_9A49#3&1158#0#{064092b3-625e-43bf-9eb5-dc845897dd59}\GPUPARAV') -cne
    (ConvertTo-CanonicalGpuId 'PCI\VEN_8086&DEV_9A49\3&1158\0')) {
    throw 'Canonical GPU ID normalization mismatch'
}
'Single-name ambiguity, multi-interface deduplication, unknown and duplicate cards: passed'
