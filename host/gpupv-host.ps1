[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Position=0)][ValidateSet('list','doctor','pack','iso','push','fetch-wsl-libs')]$Command = 'list',
    [string[]]$Gpu,
    [string]$Bundle,
    [ValidateSet('x86_64','aarch64')][string]$Arch,
    [string]$Output,
    [string]$Destination,
    [string]$VMName,
    [Alias('wsl-lib-dir','-wsl-lib-dir')][string]$WslLibDir,
    [string]$IdentityFile,
    [string]$KnownHostsFile,
    [string]$HostKeyAlias,
    [switch]$KeepWindowsFiles,
    [Parameter(ValueFromRemainingArguments=$true)][string[]]$Trailing
)
$ErrorActionPreference = 'Stop'

# In an interactive PowerShell call a GNU-style double dash can be a positional string.
$positional = @('Gpu','Arch','Output','Destination','IdentityFile','KnownHostsFile','HostKeyAlias') | Where-Object { -not $PSBoundParameters.ContainsKey($_) }
$position = 0
for ($index = 0; $index -lt $Trailing.Count; $index++) {
    $value = $Trailing[$index]
    if ($value -eq '--wsl-lib-dir') {
        if ($WslLibDir -or ++$index -ge $Trailing.Count) { throw 'Expected one directory after --wsl-lib-dir' }
        $WslLibDir = $Trailing[$index]
    } elseif ($value -eq '--keep-windows-files') {
        $KeepWindowsFiles = [switch]::Present
    } elseif ($value.StartsWith('-') -or $position -ge @($positional).Count) {
        throw "Unexpected argument $value"
    } else {
        Set-Variable -Name @($positional)[$position++] -Value $value
    }
}

. "$PSScriptRoot/BundleTools.ps1"
$repo = Split-Path $PSScriptRoot
$required = @('libd3d12.so', 'libd3d12core.so', 'libdxcore.so')

function Get-Gpus {
    $pnpDevices = @(Get-PnpDevice -PresentOnly -Class @('Display', 'ComputeAccelerator') -ErrorAction SilentlyContinue)
    $byPnp = @{}
    foreach ($adapter in Get-VMHostPartitionableGpu) {
        $matchesForAdapter = @($pnpDevices | Where-Object {
            $_.InstanceId -and $adapter.Name.StartsWith(('\\?\' + $_.InstanceId.Replace('\', '#') + '#'), [StringComparison]::OrdinalIgnoreCase)
        })
        if ($matchesForAdapter.Count -ne 1) {
            throw "Cannot identify the bound display/compute INF for $($adapter.Name)"
        }
        $dev = $matchesForAdapter[0]
        $pnpId = $dev.InstanceId
        if ($byPnp.ContainsKey($pnpId)) {
            $existing = $byPnp[$pnpId]
            if ($existing.Instances -notcontains $adapter.Name) {
                $existing.Instances += $adapter.Name
                if ($adapter.Name -match '\\GPUPARAV$') {
                    $existing.Instance = $adapter.Name
                }
            }
            continue
        }
        $infName = [string](Get-PnpDeviceProperty -InstanceId $pnpId -KeyName DEVPKEY_Device_DriverInfPath -ErrorAction Stop).Data
        $drvVer = [string](Get-PnpDeviceProperty -InstanceId $pnpId -KeyName DEVPKEY_Device_DriverVersion -ErrorAction SilentlyContinue).Data
        $drvDesc = [string](Get-PnpDeviceProperty -InstanceId $pnpId -KeyName DEVPKEY_Device_DriverDesc -ErrorAction SilentlyContinue).Data
        $infSec = [string](Get-PnpDeviceProperty -InstanceId $pnpId -KeyName DEVPKEY_Device_DriverInfSection -ErrorAction SilentlyContinue).Data
        if (-not $infName) { throw "Missing bound INF property on $pnpId" }
        $byPnp[$pnpId] = [pscustomobject]@{
            Name = if ($drvDesc) { $drvDesc } else { $dev.FriendlyName }
            Instance = $adapter.Name
            Instances = @($adapter.Name)
            Inf = $infName
            InfSection = $infSec
            Driver = $drvVer
            Pnp = $pnpId
            Class = $dev.Class
        }
    }
    return @($byPnp.Values)
}

function Test-Elf([string]$File, [int[]]$AllowedTypes = @(3)) {
    $meta = Read-Elf64Metadata $File
    if ($null -eq $meta -or -not $meta.IsSupportedElf64) { return $false }
    $machine = if ($Arch -eq 'aarch64') { 183 } else { 62 }
    return ($meta.Machine -eq $machine -and ($meta.Type -in $AllowedTypes))
}

$native = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
$nativeArch = @{ X64 = 'x86_64'; Arm64 = 'aarch64' }[$native]
if (-not $nativeArch) { throw "当前宿主架构 $native 缺少实现。" }
if (-not $Arch) { $Arch = $nativeArch }

$manifest = Get-Content -LiteralPath "$PSScriptRoot/wsl-runtime.json" -Raw | ConvertFrom-Json
$files = @($manifest.files | Where-Object arch -eq $Arch)
if ($files.Count -ne $required.Count -or (Compare-Object $required @($files.name))) {
    throw 'Incomplete runtime manifest'
}
$cache = Join-Path $repo ".tools/wsl-runtime/$($manifest.commit)/$Arch"

function Assert-Cache([string]$Dir) {
    foreach ($entry in $files) {
        $path = Join-Path $Dir $entry.name
        if (-not (Test-Elf $path @(3)) -or (Get-FileSha256Hex $path) -ne $entry.sha256.ToLowerInvariant()) {
            throw "Runtime verification failed: $path"
        }
    }
}

if ($Command -eq 'fetch-wsl-libs') {
    if (-not (Test-Path -LiteralPath $cache)) {
        $parent = [IO.Directory]::CreateDirectory((Split-Path $cache))
        $stage = $parent.CreateSubdirectory([guid]::NewGuid().ToString('N')).FullName
        try {
            foreach ($entry in $files) {
                $url = "https://raw.githubusercontent.com/SherryPlatform/Microsoft.DirectX.Linux.Binaries/$($manifest.commit)/$($entry.path)"
                Invoke-WebRequest -Uri $url -OutFile (Join-Path $stage $entry.name)
            }
            Assert-Cache $stage
            try { [IO.Directory]::Move($stage, $cache) } catch { if (-not (Test-Path -LiteralPath $cache)) { throw } }
        } finally {
            if ((Split-Path $stage) -eq $parent.FullName -and (Split-Path -Leaf $stage) -match '^[0-9a-f]{32}$' -and (Test-Path -LiteralPath $stage)) {
                Remove-Item -LiteralPath $stage -Force -Recurse
            }
        }
    }
    Assert-Cache $cache
    Get-ChildItem -LiteralPath $cache -File | Get-FileHash
    return
}

if (-not (Get-Command Get-VMHostPartitionableGpu -ErrorAction SilentlyContinue)) {
    throw '未检测到可用的 Hyper-V 管理模块。请先启用 Hyper-V 及其 PowerShell 管理工具。'
}

$cards = @(Get-Gpus)
if ($Command -eq 'list') { $cards; return }
if (-not $cards.Count) { throw 'Hyper-V 没有列出可分区显卡。请检查显卡驱动和 GPU-PV 支持。' }
if ($nativeArch -ne $Arch) { throw "宿主架构 $native 与目标 $Arch 不匹配，请选择相同架构。" }

$roots = @("$env:ProgramFiles\WSL\lib", "$env:SystemRoot\System32\lxss\lib")
if ($WslLibDir) {
    $specified = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WslLibDir)
    if ([IO.Path]::GetFullPath($specified).TrimEnd('\', '/') -ieq [IO.Path]::GetFullPath($cache).TrimEnd('\', '/')) {
        Assert-Cache $cache
    }
    $roots += $specified
}

$libs = @{}
foreach ($n in $required) {
    foreach ($root in $roots) {
        $f = Join-Path $root $n
        if (Test-Elf $f @(3)) { $libs[$n] = $f; break }
    }
}
$missing = @($required | Where-Object { -not $libs.ContainsKey($_) })
if (-not $Bundle -and $missing -and (Test-Path -LiteralPath $cache)) {
    Assert-Cache $cache
    foreach ($n in $missing) { $libs[$n] = Join-Path $cache $n }
    $missing = @()
}
if ($missing -and -not $Bundle) {
    throw "缺少匹配 $Arch 的 WSL 运行库：$($missing -join ', ')。请指定 --wsl-lib-dir 或运行 fetch-wsl-libs。已检查 $($roots -join ' 和 ')。"
}

$store = (Get-Item "$env:SystemRoot\System32\DriverStore\FileRepository").FullName
if ($Command -eq 'doctor') {
    if ($Bundle) {
        $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Bundle).Path)
        try { $libs['bundle'] = Read-BundleMetadata $zip $nativeArch $files } finally { $zip.Dispose() }
    }
    $selected = if ($Gpu) { @(Get-SelectedGpu $cards $Gpu) } else { $cards }
    if (-not $selected) { throw 'Unknown adapter' }
    $runtimes = @(foreach ($c in $selected) { & "$PSScriptRoot/Get-GpuRuntime.ps1" -Card $c -Store $store -Arch $Arch })
    $adapterInputs = @(foreach ($rt in $runtimes) {
        @{
            Name = $rt.name
            InfSection = $rt.infSection
            Packages = $rt.packageMap
        }
    })
    $planParams = @{ AdapterInputs = $adapterInputs; Arch = $Arch }
    if ($KeepWindowsFiles) { $planParams['KeepWindowsFiles'] = $true }
    $libs['adapters'] = $runtimes
    $libs['plan'] = Build-LinuxDriverPlan @planParams
    $libs
    return
}

if (-not $Gpu) { throw '请指定一个或多个 -Gpu 实例路径或完整名称。' }
$selected = @(Get-SelectedGpu $cards $Gpu)
if ($VMName) {
    if ($Command -ne 'iso' -or [Management.Automation.WildcardPattern]::ContainsWildcardCharacters($VMName)) {
        throw 'Specify an exact VM name with iso'
    }
    $vm = Get-VM -Name $VMName -ErrorAction Stop
    $adapters = @(Get-VMGpuPartitionAdapter -VM $vm)
    $vmCanonical = @($adapters | ForEach-Object { ConvertTo-CanonicalGpuId $_.InstancePath } | Where-Object { $_ } | Sort-Object)
    $selCanonical = @($selected | ForEach-Object { ConvertTo-CanonicalGpuId $_.Pnp } | Sort-Object)
    if (-not $adapters -or (Compare-Object $vmCanonical $selCanonical)) {
        throw 'VM partitions differ from selected GPUs'
    }
}
if ($Command -ne 'push' -and (-not $Output -or (Test-Path -LiteralPath $Output))) {
    throw 'Specify a new -Output filename'
}
if ($Command -eq 'push' -and $Destination -notmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9.:-]*$') {
    throw 'Expected -Destination user@host'
}

function ConvertTo-ProcessArg([string]$Arg) {
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

$tmpRoot = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName
$stage = New-UniqueTempDirectory 'gpupv-'
try {
    $payload = New-Item -ItemType Directory "$stage/payload"
    if ($Bundle) {
        $zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $Bundle).Path)
        try {
            $bundleMeta = Read-BundleMetadata $zip $nativeArch $files
            if ($zip.Entries | Where-Object { $_.FullName -match '^(drivers/|device\.json$)|[:\\]|(^|/)\.\.(/|$)' }) {
                throw 'Invalid bundle paths'
            }
            [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zip, $payload.FullName)
        } finally {
            $zip.Dispose()
        }
        foreach ($entry in $files) {
            $p = Join-Path "$payload/lib" $entry.name
            if (-not (Test-Elf $p @(3)) -or (Get-FileSha256Hex $p) -ne $entry.sha256.ToLowerInvariant() -or $bundleMeta['libraries'][$entry.name] -ne $entry.sha256) {
                throw "Invalid bundled runtime: $p"
            }
        }
        if ((Get-FileSha256Hex "$payload/guest/d3d12-compute") -ne $bundleMeta['probeSha256']) {
            throw 'Invalid probe checksum'
        }
        if ($bundleMeta['schemaVersion'] -eq 2) {
            $xzOnDisk = Join-Path $payload.FullName 'prebuilt/modules.tar.xz'
            if (-not (Test-Path -LiteralPath $xzOnDisk) -or (Get-FileSha256Hex $xzOnDisk) -ne $bundleMeta['modulesSha256']) {
                throw 'Invalid prebuilt modules archive checksum'
            }
        }
    } else {
        New-Item -ItemType Directory "$payload/lib" | Out-Null
        foreach ($n in $required) { Copy-Item -LiteralPath $libs[$n] -Destination "$payload/lib/$n" }
        Copy-Item -Recurse -LiteralPath "$repo/kernel", "$repo/guest" -Destination $payload
        Copy-Item -LiteralPath "$repo/LICENSE" -Destination $payload
    }

    $driversDir = New-Item -ItemType Directory "$payload/drivers"
    $runtimes = @(foreach ($card in $selected) {
        & "$PSScriptRoot/Get-GpuRuntime.ps1" -Card $card -Store $store -Arch $Arch
    })
    $adapterInputs = @(for ($i = 0; $i -lt $selected.Count; $i++) {
        @{
            Name = $selected[$i].Name
            InfSection = $runtimes[$i].infSection
            Packages = $runtimes[$i].packageMap
        }
    })
    $planParams = @{ AdapterInputs = $adapterInputs; Arch = $Arch }
    if ($KeepWindowsFiles) { $planParams['KeepWindowsFiles'] = $true }
    $plan = Build-LinuxDriverPlan @planParams

    foreach ($copyItem in $plan.CopyEntries) {
        $dstPath = Join-Path $driversDir.FullName ($copyItem.DestRelPosix -replace '/', '\')
        $dstParent = Split-Path -Parent $dstPath
        if (-not [IO.Directory]::Exists($dstParent)) {
            [void][IO.Directory]::CreateDirectory($dstParent)
        }
        Copy-Item -LiteralPath $copyItem.SourcePath -Destination $dstPath
    }

    # Check if the extracted guest installer supports single-source relative link materialization.
    $guestCliPath = Join-Path $payload.FullName 'guest/gpupv-guest'
    $guestSupportsLinks = ([IO.File]::Exists($guestCliPath)) -and ([IO.File]::ReadAllText($guestCliPath).Contains('materialize_driver_links'))
    if (-not $guestSupportsLinks) {
        foreach ($pubName in $plan.LinkSources.Keys) {
            Add-DriverFile $plan.LinkSources[$pubName] "$payload/lib" $pubName
        }
    }

    $devices = @(for ($i = 0; $i -lt $selected.Count; $i++) {
        @{
            name = $selected[$i].Name
            device = $selected[$i].Pnp
            version = $selected[$i].Driver
            package = $runtimes[$i].primary
        }
    })
    $deviceDoc = [ordered]@{
        schemaVersion = 1
        arch = $Arch
        adapters = $devices
        links = $plan.Links
        executables = $plan.Executables
    }
    $deviceJson = ConvertTo-Json -InputObject $deviceDoc -Depth 6
    [IO.File]::WriteAllText("$payload/device.json", $deviceJson + "`n", [Text.UTF8Encoding]::new($false))

    if (-not (Test-Path -LiteralPath "$payload/setup")) {
        [IO.File]::WriteAllText("$payload/setup", "#!/bin/sh`nexec sh `"`$(dirname `"`$0`")/guest/setup`" `"`$@`"`n", [Text.UTF8Encoding]::new($false))
    }

    if ($Command -eq 'iso') {
        & "$PSScriptRoot/New-GpuPvIso.ps1" -Source $payload.FullName -Output $Output
        if ($VMName) {
            $iso = (Resolve-Path -LiteralPath $Output).Path
            Add-VMDvdDrive -VM $vm -Path $iso -ErrorAction Stop
            Get-VMDvdDrive -VM $vm | Where-Object Path -eq $iso
        }
        return
    }

    $tarArchive = "$stage/gpupv.tar"
    tar.exe -cf $tarArchive -C $payload.FullName .
    if ($LASTEXITCODE) { throw 'Archive failed' }

    if ($Command -eq 'pack') {
        $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
        $partial = "$dest.$([guid]::NewGuid()).part"
        try {
            [IO.File]::Copy($tarArchive, $partial)
            [IO.File]::Move($partial, $dest)
        } finally {
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial }
        }
        return
    }

    $remote = 'set -eu; d=$(mktemp -d "$HOME/gpupv-deploy.XXXXXXXX"); trap ''rm -rf "$d"'' EXIT; tar -xf - -C "$d"; sudo -n sh "$d/guest/setup"; /usr/local/bin/gpupv-guest check'
    $p = [Diagnostics.ProcessStartInfo]::new('ssh.exe')
    $p.UseShellExecute = $false
    $p.RedirectStandardInput = $true
    $p.RedirectStandardOutput = $true
    $p.RedirectStandardError = $true
    $options = @('-o', 'BatchMode=yes')
    if ($IdentityFile) { $options += @('-i', (Resolve-Path -LiteralPath $IdentityFile).Path) }
    if ($KnownHostsFile) { $options += @('-o', ('UserKnownHostsFile=' + (Resolve-Path -LiteralPath $KnownHostsFile).Path), '-o', 'StrictHostKeyChecking=yes') }
    if ($HostKeyAlias) {
        if ($HostKeyAlias -notmatch '^[a-zA-Z0-9.-]+$') { throw 'Invalid SSH host key alias' }
        $options += @('-o', "HostKeyAlias=$HostKeyAlias")
    }
    $allArgs = $options + @('--', $Destination, $remote)
    if ($null -ne $p.PSObject.Properties['ArgumentList']) {
        foreach ($arg in $allArgs) { $p.ArgumentList.Add($arg) }
    } else {
        $p.Arguments = (($allArgs | ForEach-Object { ConvertTo-ProcessArg $_ }) -join ' ')
    }

    $ssh = [Diagnostics.Process]::Start($p)
    $stdout = $ssh.StandardOutput.ReadToEndAsync()
    $stderr = $ssh.StandardError.ReadToEndAsync()
    $stream = [IO.File]::OpenRead($tarArchive)
    try {
        $stream.CopyTo($ssh.StandardInput.BaseStream)
    } finally {
        $stream.Dispose()
        $ssh.StandardInput.Close()
        $ssh.WaitForExit()
    }
    $stdout.GetAwaiter().GetResult()
    $stderr.GetAwaiter().GetResult()
    if ($ssh.ExitCode) { throw "SSH deployment failed ($($ssh.ExitCode))" }
} finally {
    if (Test-Path -LiteralPath $stage) {
        $actual = (Resolve-Path -LiteralPath $stage).Path
        if ([IO.Path]::GetDirectoryName($actual).TrimEnd('\') -ieq $tmpRoot.TrimEnd('\') -and [IO.Path]::GetFileName($actual) -like 'gpupv-*') {
            Remove-Item -LiteralPath $actual -Recurse -Force
        }
    }
}
