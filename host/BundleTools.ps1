try { Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue } catch {}
try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch {}

$script:GuestSystemAbiPatterns = @(
    '^ld-linux.*\.so(?:\.\d+)*$',
    '^libc\.so(?:\.\d+)*$',
    '^libm\.so(?:\.\d+)*$',
    '^libdl\.so(?:\.\d+)*$',
    '^libpthread\.so(?:\.\d+)*$',
    '^librt\.so(?:\.\d+)*$',
    '^libutil\.so(?:\.\d+)*$',
    '^libresolv\.so(?:\.\d+)*$',
    '^libstdc\+\+\.so(?:\.\d+)*$',
    '^libgcc_s\.so(?:\.\d+)*$',
    '^libz\.so(?:\.\d+)*$',
    '^libedit\.so(?:\.\d+)*$',
    '^libtinfo\.so(?:\.\d+)*$',
    '^libncursesw?\.so(?:\.\d+)*$',
    '^libexpat\.so(?:\.\d+)*$',
    '^libdrm(?:_[A-Za-z0-9]+)?\.so(?:\.\d+)*$',
    '^libva(?:-drm|-x11|-wayland)?\.so(?:\.\d+)*$',
    '^libX11(?:-xcb)?\.so(?:\.\d+)*$',
    '^libxcb(?:-[A-Za-z0-9]+)?\.so(?:\.\d+)*$',
    '^libwayland-(?:client|server|egl)\.so(?:\.\d+)*$'
)

function Test-GuestSystemLibraryName([string]$Name) {
    foreach ($pat in $script:GuestSystemAbiPatterns) {
        if ($Name -cmatch $pat) { return $true }
    }
    return $false
}

function Test-SafeLeafName([string]$Name) {
    return (-not [string]::IsNullOrEmpty($Name)) -and ($Name -cmatch '^[A-Za-z0-9_+.-]+$') -and ($Name -notin @('.', '..'))
}

function Read-ExactBytes([IO.Stream]$Stream, [int]$Count) {
    $buffer = New-Object byte[] $Count
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($buffer, $offset, $Count - $offset)
        if ($read -le 0) { break }
        $offset += $read
    }
    return @{ Buffer = $buffer; BytesRead = $offset }
}

function Get-StreamSha256Hex([IO.Stream]$Stream) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash($Stream)
        return ([BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function Get-FileSha256Hex([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try {
        return (Get-StreamSha256Hex $stream)
    } finally {
        $stream.Dispose()
    }
}

function ConvertTo-HashtableRecursive($InputObject) {
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [Collections.IDictionary]) {
        $ht = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($key in $InputObject.Keys) {
            $ht[[string]$key] = ConvertTo-HashtableRecursive $InputObject[$key]
        }
        return $ht
    }
    if ($InputObject -is [Collections.IEnumerable] -and $InputObject -isnot [string]) {
        $list = [Collections.Generic.List[object]]::new()
        foreach ($item in $InputObject) {
            $list.Add((ConvertTo-HashtableRecursive $item))
        }
        return ,$list.ToArray()
    }
    if ($InputObject -is [psobject] -and $InputObject.PSObject.Properties.Count -gt 0 -and
        $InputObject -isnot [ValueType] -and $InputObject -isnot [string]) {
        $ht = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($prop in $InputObject.PSObject.Properties) {
            $ht[$prop.Name] = ConvertTo-HashtableRecursive $prop.Value
        }
        return $ht
    }
    return $InputObject
}

function ConvertFrom-JsonCompat([string]$JsonText) {
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('AsHashtable')) {
        return (ConvertFrom-Json -InputObject $JsonText -AsHashtable -NoEnumerate)
    }
    $parsed = ConvertFrom-Json -InputObject $JsonText
    return (ConvertTo-HashtableRecursive $parsed)
}

function New-UniqueTempDirectory([string]$Prefix = 'gpupv-') {
    $base = [IO.Path]::GetTempPath()
    $dir = Join-Path $base ($Prefix + [guid]::NewGuid().ToString('N'))
    return ([IO.Directory]::CreateDirectory($dir).FullName)
}

function Assert-BundleArchitecture($Manifest, [string]$ExpectedArch) {
    if ($Manifest['schemaVersion'] -notin @(1, 2) -or $Manifest['arch'] -cne $ExpectedArch) {
        throw "部署包架构 $($Manifest['arch']) 或版本格式不匹配。请选择 $ExpectedArch 包。"
    }
}

function Add-DriverFile([string]$Source, [string]$Directory, [string]$Name) {
    if (-not (Test-SafeLeafName $Name)) { throw "Invalid alias $Name" }
    $dst = Join-Path $Directory $Name
    if (Test-Path -LiteralPath $dst) {
        if ((Get-FileSha256Hex $dst) -ne (Get-FileSha256Hex $Source)) {
            throw "显卡运行库同名内容冲突: $Name"
        }
    } else {
        Copy-Item -LiteralPath $Source -Destination $dst
    }
}

function Read-BundleMetadata($Zip, [string]$ExpectedArch, $PinnedFiles) {
    function Read-JsonEntry([string]$EntryName) {
        $entry = $Zip.GetEntry($EntryName)
        if (-not $entry) { throw "Missing bundle member $EntryName" }
        $reader = [IO.StreamReader]::new($entry.Open())
        try {
            return (ConvertFrom-JsonCompat ($reader.ReadToEnd()))
        } finally {
            $reader.Dispose()
        }
    }
    function Assert-Member([string]$EntryName, [string]$ExpectedHash, [int[]]$Types) {
        $entry = $Zip.GetEntry($EntryName)
        if (-not $entry -or $ExpectedHash -notmatch '^[0-9a-f]{64}$') {
            throw "Invalid bundle member $EntryName"
        }
        $stream = $entry.Open()
        try {
            $res = Read-ExactBytes $stream 64
            $header = $res.Buffer
            $machine = if ($ExpectedArch -eq 'aarch64') { 183 } else { 62 }
            if ($res.BytesRead -ne 64 -or
                [BitConverter]::ToString($header, 0, 6) -ne '7F-45-4C-46-02-01' -or
                [BitConverter]::ToUInt16($header, 16) -notin $Types -or
                [BitConverter]::ToUInt16($header, 18) -ne $machine) {
                throw "Wrong ELF: $EntryName"
            }
        } finally {
            $stream.Dispose()
        }
        $stream = $entry.Open()
        try {
            if ((Get-StreamSha256Hex $stream) -ne $ExpectedHash.ToLowerInvariant()) {
                throw "Checksum mismatch: $EntryName"
            }
        } finally {
            $stream.Dispose()
        }
    }

    $meta = Read-JsonEntry 'manifest.json'
    Assert-BundleArchitecture $meta $ExpectedArch
    foreach ($file in $PinnedFiles) {
        $actualPinned = $meta['libraries'][$file.name]
        if ($actualPinned -ne $file.sha256) {
            throw "Unknown Microsoft runtime: $($file.name)"
        }
        Assert-Member "lib/$($file.name)" $file.sha256 @(3)
    }
    Assert-Member 'guest/d3d12-compute' $meta['probeSha256'] @(2, 3)
    $entries = @(Read-JsonEntry 'prebuilt/index.json')
    $metaKernels = @($meta['kernels'])
    if (-not $entries.Count -or $entries.Count -ne $metaKernels.Count) {
        throw 'Invalid prebuilt index'
    }
    for ($idx = 0; $idx -lt $entries.Count; $idx++) {
        $entry = $entries[$idx]
        $mk = $metaKernels[$idx]
        foreach ($prop in @('arch', 'release', 'name', 'vermagic', 'srcversion', 'sha256')) {
            if ([string]$entry[$prop] -cne [string]$mk[$prop]) {
                throw 'Invalid prebuilt index'
            }
        }
        if ($entry['release'] -notmatch '^[A-Za-z0-9][A-Za-z0-9.+_-]*$' -or
            $entry['arch'] -cne $ExpectedArch -or
            $entry['name'] -cne 'dxgkrnl' -or
            $entry['sha256'] -notmatch '^[0-9a-f]{64}$' -or
            ([string]$entry['vermagic']).Split(' ')[0] -cne $entry['release']) {
            throw 'Invalid module metadata'
        }
        if ($meta['schemaVersion'] -eq 1) {
            Assert-Member "prebuilt/$ExpectedArch/$($entry['release'])/dxgkrnl.ko" $entry['sha256'] @(1)
        }
    }
    if ($meta['schemaVersion'] -eq 2) {
        $modArc = [string]$meta['modulesArchive']
        $modSha = [string]$meta['modulesSha256']
        if ($modArc -cne 'prebuilt/modules.tar.xz' -or $modSha -notmatch '^[0-9a-f]{64}$') {
            throw 'Invalid solid modules archive metadata'
        }
        $xzEntry = $Zip.GetEntry($modArc)
        if (-not $xzEntry) { throw "Missing bundle member $modArc" }
        $xzStream = $xzEntry.Open()
        try {
            $magicRes = Read-ExactBytes $xzStream 6
            if ($magicRes.BytesRead -ne 6 -or [BitConverter]::ToString($magicRes.Buffer, 0, 6) -ne 'FD-37-7A-58-5A-00') {
                throw "Invalid XZ header on $modArc"
            }
        } finally {
            $xzStream.Dispose()
        }
        $xzStream = $xzEntry.Open()
        try {
            if ((Get-StreamSha256Hex $xzStream) -ne $modSha) {
                throw "Checksum mismatch: $modArc"
            }
        } finally {
            $xzStream.Dispose()
        }
    }
    return $meta
}

function ConvertTo-CanonicalGpuId([string]$RawId) {
    if ([string]::IsNullOrWhiteSpace($RawId)) { return '' }
    $norm = $RawId.Trim()
    if ($norm.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) {
        $norm = $norm.Substring(4)
    }
    $braceIdx = $norm.IndexOf('{')
    if ($braceIdx -ge 0) {
        $norm = $norm.Substring(0, $braceIdx)
    }
    return ($norm.Replace('\', '#').TrimEnd('#').ToUpperInvariant())
}

function Get-SelectedGpu($Cards, [string[]]$Ids) {
    $selected = @(foreach ($id in $Ids) {
        $matchesForId = @($Cards | Where-Object {
            $_.Instance -eq $id -or
            $_.Pnp -eq $id -or
            $_.Name -eq $id -or
            ($null -ne $_.PSObject.Properties['Instances'] -and $_.Instances -and ($_.Instances -contains $id))
        })
        if ($matchesForId.Count -ne 1) { throw "无法唯一识别 $id，请使用实例路径。" }
        $matchesForId[0]
    })
    $uniqueKeys = @(foreach ($c in $selected) {
        if ($c.Pnp) { $c.Pnp.ToUpperInvariant() } else { $c.Instance }
    }) | Sort-Object -Unique
    if (@($uniqueKeys).Count -ne $selected.Count) {
        throw 'Duplicate adapter'
    }
    return $selected
}

function Test-WindowsPeFile([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $false }
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.Length -lt 68) { return $false }
        $hdr = (Read-ExactBytes $stream 64).Buffer
        if ($hdr[0] -ne 0x4D -or $hdr[1] -ne 0x5A) { return $false }
        $lfanew = [BitConverter]::ToUInt32($hdr, 0x3C)
        if ($lfanew -lt 64 -or ([int64]$lfanew + 4) -gt $stream.Length) { return $false }
        [void]$stream.Seek([int64]$lfanew, [IO.SeekOrigin]::Begin)
        $sig = (Read-ExactBytes $stream 4).Buffer
        return ($sig[0] -eq 0x50 -and $sig[1] -eq 0x45 -and $sig[2] -eq 0 -and $sig[3] -eq 0)
    } finally {
        $stream.Dispose()
    }
}

function Read-Elf64Metadata([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    $leafName = [IO.Path]::GetFileName($Path)
    $stream = [IO.File]::OpenRead($Path)
    try {
        $len = $stream.Length
        if ($len -lt 4) { return $null }
        $headRead = Read-ExactBytes $stream ([Math]::Min(64, [int]$len))
        $hdr = $headRead.Buffer
        if ($hdr[0] -ne 0x7F -or $hdr[1] -ne 0x45 -or $hdr[2] -ne 0x4C -or $hdr[3] -ne 0x46) {
            return $null
        }
        if ($headRead.BytesRead -lt 64) {
            return [pscustomobject]@{
                IsElf = $true
                IsSupportedElf64 = $false
                Reason = 'Truncated ELF header'
            }
        }
        $eiClass = [int]$hdr[4]
        $eiData = [int]$hdr[5]
        $eType = [int][BitConverter]::ToUInt16($hdr, 16)
        $eMachine = [int][BitConverter]::ToUInt16($hdr, 18)
        if ($eiClass -ne 2 -or $eiData -ne 1 -or ($eMachine -notin @(62, 183)) -or ($eType -notin @(1, 2, 3))) {
            return [pscustomobject]@{
                IsElf = $true
                IsSupportedElf64 = $false
                Class = $eiClass
                Data = $eiData
                Type = $eType
                Machine = $eMachine
            }
        }
        if ($eType -eq 1) {
            return [pscustomobject]@{
                IsElf = $true
                IsSupportedElf64 = $true
                Type = $eType
                Machine = $eMachine
                HasInterp = $false
                IsExecutable = $false
                Soname = $null
                Needed = @()
            }
        }

        $phOff = [BitConverter]::ToUInt64($hdr, 32)
        $phEntSize = [int][BitConverter]::ToUInt16($hdr, 54)
        $phNum = [int][BitConverter]::ToUInt16($hdr, 56)
        if ($phNum -le 0 -or $phNum -gt 512 -or $phEntSize -lt 56 -or ([uint64]$phOff + [uint64]($phEntSize * $phNum)) -gt [uint64]$len) {
            throw "Corrupt ELF program header table in $Path"
        }

        [void]$stream.Seek([int64]$phOff, [IO.SeekOrigin]::Begin)
        $phBytes = (Read-ExactBytes $stream ($phEntSize * $phNum)).Buffer
        $loads = [Collections.Generic.List[object]]::new()
        $dynOffset = [int64]-1
        $dynSize = [int64]0
        $hasInterp = $false

        for ($i = 0; $i -lt $phNum; $i++) {
            $pos = $i * $phEntSize
            $pType = [BitConverter]::ToUInt32($phBytes, $pos)
            $pOffset = [BitConverter]::ToUInt64($phBytes, $pos + 8)
            $pVaddr = [BitConverter]::ToUInt64($phBytes, $pos + 16)
            $pFilesz = [BitConverter]::ToUInt64($phBytes, $pos + 32)
            if (($pOffset + $pFilesz) -gt [uint64]$len) {
                throw "ELF segment exceeds file bounds in $Path"
            }
            if ($pType -eq 1 -and $pFilesz -gt 0) {
                $loads.Add([pscustomobject]@{
                    Vaddr = $pVaddr
                    Offset = $pOffset
                    Filesz = $pFilesz
                })
            } elseif ($pType -eq 2) {
                $dynOffset = [int64]$pOffset
                $dynSize = [int64]$pFilesz
            } elseif ($pType -eq 3) {
                $hasInterp = $true
            }
        }

        $soname = $null
        $needed = [Collections.Generic.List[string]]::new()
        $df1Pie = $false

        if ($dynOffset -ge 0 -and $dynSize -ge 16) {
            [void]$stream.Seek($dynOffset, [IO.SeekOrigin]::Begin)
            $dynBuf = (Read-ExactBytes $stream ([int]$dynSize)).Buffer
            $strtabVa = [uint64]0
            $strsz = [uint64]0
            $hasStrtab = $false
            $sonameIdx = [int64]-1
            $neededIdx = [Collections.Generic.List[uint64]]::new()

            for ($dpos = 0; ($dpos + 16) -le $dynBuf.Length; $dpos += 16) {
                $dTag = [BitConverter]::ToInt64($dynBuf, $dpos)
                $dVal = [BitConverter]::ToUInt64($dynBuf, $dpos + 8)
                if ($dTag -eq 0) { break }
                switch ($dTag) {
                    1  { $neededIdx.Add($dVal) }
                    5  { $strtabVa = $dVal; $hasStrtab = $true }
                    10 { $strsz = $dVal }
                    14 { $sonameIdx = [int64]$dVal }
                    0x6ffffffb { if (($dVal -band 0x08000000) -ne 0) { $df1Pie = $true } }
                }
            }

            if (($sonameIdx -ge 0 -or $neededIdx.Count -gt 0) -and (-not $hasStrtab -or $strsz -eq 0)) {
                throw "Missing ELF DT_STRTAB/DT_STRSZ in $Path"
            }

            if ($hasStrtab -and $strsz -gt 0) {
                $strFileOff = [int64]-1
                foreach ($seg in $loads) {
                    if ($strtabVa -ge $seg.Vaddr -and $strtabVa -lt ($seg.Vaddr + $seg.Filesz)) {
                        $delta = $strtabVa - $seg.Vaddr
                        if (($delta + $strsz) -gt $seg.Filesz) {
                            throw "ELF DT_STRTAB crosses segment boundary in $Path"
                        }
                        $strFileOff = [int64]($seg.Offset + $delta)
                        break
                    }
                }
                if ($strFileOff -lt 0 -or ($strFileOff + [int64]$strsz) -gt $len) {
                    throw "Unmapped ELF DT_STRTAB address in $Path"
                }
                [void]$stream.Seek($strFileOff, [IO.SeekOrigin]::Begin)
                $strBuf = (Read-ExactBytes $stream ([int]$strsz)).Buffer

                function Read-DynString([uint64]$Index) {
                    if ($Index -ge [uint64]$strBuf.Length) {
                        throw "Out-of-bounds ELF dynamic string offset in $Path"
                    }
                    $start = [int]$Index
                    $end = [Array]::IndexOf($strBuf, [byte]0, $start)
                    if ($end -lt 0) {
                        throw "Unterminated ELF dynamic string table in $Path"
                    }
                    $s = [Text.Encoding]::UTF8.GetString($strBuf, $start, $end - $start)
                    if (-not (Test-SafeLeafName $s)) {
                        throw "Unsafe ELF dynamic name '$s' in $Path"
                    }
                    return $s
                }

                if ($sonameIdx -ge 0) {
                    $soname = Read-DynString ([uint64]$sonameIdx)
                }
                foreach ($nIdx in $neededIdx) {
                    $needed.Add((Read-DynString $nIdx))
                }
            }
        }

        $isExec = ($eType -eq 2) -or ($eType -eq 3 -and ($hasInterp -or $df1Pie) -and [string]::IsNullOrEmpty($soname) -and ($leafName -notmatch '\.so(?:\.\d+)*$'))
        return [pscustomobject]@{
            IsElf = $true
            IsSupportedElf64 = $true
            Type = $eType
            Machine = $eMachine
            HasInterp = $hasInterp
            IsExecutable = $isExec
            Soname = $soname
            Needed = @($needed)
        }
    } finally {
        $stream.Dispose()
    }
}

function Build-LinuxDriverPlan {
    param(
        [Parameter(Mandatory)][object[]]$AdapterInputs,
        [Parameter(Mandatory)][ValidateSet('x86_64','aarch64')][string]$Arch,
        [string]$WslMapScript = "$PSScriptRoot/Get-WslFileMap.ps1",
        [string[]]$BundleLibraries = @('libdxcore.so', 'libd3d12.so', 'libd3d12core.so'),
        [switch]$KeepWindowsFiles
    )
    $expectedMachine = if ($Arch -eq 'aarch64') { 183 } else { 62 }
    $bundleLibSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($b in $BundleLibraries) { [void]$bundleLibSet.Add($b) }

    $copyByDest = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $globalLinks = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $executables = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $allTargetElfs = [Collections.Generic.List[object]]::new()
    $sameDirElfs = [Collections.Generic.Dictionary[string, Collections.Generic.HashSet[string]]]::new([StringComparer]::Ordinal)
    $guestDeps = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

    $stats = @{
        OriginalBytes = [int64]0
        KeptBytes = [int64]0
        StrippedPeBytes = [int64]0
        StrippedOtherElfBytes = [int64]0
        StrippedMetaBytes = [int64]0
        TargetElfCount = 0
    }
    $countedPackages = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($adapter in $AdapterInputs) {
        $cardName = [string]$adapter.Name
        $activeSection = [string]$adapter.InfSection
        $pkgMap = $adapter.Packages
        $scopeMap = if ($adapter.ScopeByPackage) { $adapter.ScopeByPackage } else { @{} }
        $adapterElfs = [Collections.Generic.List[object]]::new()
        $infAliases = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)

        foreach ($pkgEntry in $pkgMap.GetEnumerator()) {
            $pkgName = [string]$pkgEntry.Key
            $pkgRoot = (Get-Item -LiteralPath $pkgEntry.Value).FullName.TrimEnd('\', '/')
            if ((Get-Item -LiteralPath $pkgRoot).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw "Unexpected package reparse point: $pkgRoot"
            }

            $scopeRel = $null
            if ($scopeMap.ContainsKey($pkgName) -and -not [string]::IsNullOrWhiteSpace($scopeMap[$pkgName])) {
                $scopeRel = ($scopeMap[$pkgName] -replace '/', '\').Trim('\')
            }
            $countStats = $countedPackages.Add($pkgRoot)

            $pkgTargetByRel = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
            $stack = [Collections.Generic.Stack[string]]::new()
            $stack.Push($pkgRoot)

            while ($stack.Count -gt 0) {
                $curDir = $stack.Pop()
                foreach ($sub in [IO.Directory]::GetDirectories($curDir)) {
                    $subInfo = [IO.DirectoryInfo]::new($sub)
                    if ($subInfo.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { continue }
                    $stack.Push($subInfo.FullName)
                }
                foreach ($filePath in [IO.Directory]::GetFiles($curDir)) {
                    $fInfo = [IO.FileInfo]::new($filePath)
                    if ($fInfo.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) { continue }

                    $relWin = $fInfo.FullName.Substring($pkgRoot.Length + 1)
                    if ($null -ne $scopeRel) {
                        $inScope = ($relWin -ieq $scopeRel) -or $relWin.StartsWith("$scopeRel\", [StringComparison]::OrdinalIgnoreCase) -or (-not $relWin.Contains('\'))
                        if (-not $inScope) { continue }
                    }

                    $relPosix = ($relWin -replace '\\', '/')
                    $destDriversRel = "$pkgName/$relPosix"
                    $size = $fInfo.Length
                    if ($countStats) { $stats.OriginalBytes += $size }

                    $elfMeta = Read-Elf64Metadata $fInfo.FullName
                    if ($null -ne $elfMeta) {
                        if ($elfMeta.IsSupportedElf64 -and $elfMeta.Machine -eq $expectedMachine -and ($elfMeta.Type -in @(2, 3))) {
                            $sha = Get-FileSha256Hex $fInfo.FullName
                            $elfObj = [pscustomobject]@{
                                Package = $pkgName
                                SourcePath = $fInfo.FullName
                                RelWin = $relWin
                                RelPosix = $relPosix
                                DriversRelPosix = $destDriversRel
                                FileName = $fInfo.Name
                                Sha256 = $sha
                                Soname = $elfMeta.Soname
                                Needed = @($elfMeta.Needed)
                                IsExecutable = [bool]$elfMeta.IsExecutable
                                Type = $elfMeta.Type
                            }
                            $pkgTargetByRel[$relWin] = $elfObj
                            $adapterElfs.Add($elfObj)
                            $allTargetElfs.Add($elfObj)
                            $dirKey = "$pkgName/" + ([IO.Path]::GetDirectoryName($relPosix) -replace '\\', '/')
                            if (-not $sameDirElfs.ContainsKey($dirKey)) {
                                $sameDirElfs[$dirKey] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                            }
                            [void]$sameDirElfs[$dirKey].Add($fInfo.Name)
                            if ($elfMeta.Soname) { [void]$sameDirElfs[$dirKey].Add($elfMeta.Soname) }

                            if (-not $copyByDest.ContainsKey($destDriversRel)) {
                                $copyByDest[$destDriversRel] = [pscustomobject]@{
                                    SourcePath = $fInfo.FullName
                                    DestRelPosix = $destDriversRel
                                    IsExecutable = [bool]$elfMeta.IsExecutable
                                }
                                if ($countStats) {
                                    $stats.KeptBytes += $size
                                    $stats.TargetElfCount++
                                }
                            }
                        } elseif (-not $KeepWindowsFiles -and $null -ne $elfMeta.PSObject.Properties['Machine'] -and
                                  ($elfMeta.Machine -in @(3, 40, 62, 164, 183, 243)) -and ($elfMeta.Machine -ne $expectedMachine)) {
                            # Strip foreign CPU / Hexagon DSP (164) / RISC-V GSP firmware (243) ELFs, while keeping GPU shader ELFs (EM_CUDA=190, EM_INTELGT=205, EM_AMDGPU=224).
                            if ($countStats) { $stats.StrippedOtherElfBytes += $size }
                        } else {
                            if (-not $copyByDest.ContainsKey($destDriversRel)) {
                                $copyByDest[$destDriversRel] = [pscustomobject]@{
                                    SourcePath = $fInfo.FullName
                                    DestRelPosix = $destDriversRel
                                    IsExecutable = $false
                                }
                                if ($countStats) { $stats.KeptBytes += $size }
                            }
                        }
                        continue
                    }

                    if (-not $KeepWindowsFiles) {
                        $ext = $fInfo.Extension.ToLowerInvariant()
                        $isPreservedNgxDll = ($ext -eq '.dll') -and ($fInfo.Name.IndexOf('nvngx', [StringComparison]::OrdinalIgnoreCase) -ge 0)
                        if (-not $isPreservedNgxDll -and (Test-WindowsPeFile $fInfo.FullName)) {
                            if ($countStats) { $stats.StrippedPeBytes += $size }
                            continue
                        }
                        if ($ext -in @('.cat', '.pnf') -or $fInfo.Name -ieq 'dxg_on_android.cab') {
                            if ($countStats) { $stats.StrippedMetaBytes += $size }
                            continue
                        }
                    }

                    if (-not $copyByDest.ContainsKey($destDriversRel)) {
                        $copyByDest[$destDriversRel] = [pscustomobject]@{
                            SourcePath = $fInfo.FullName
                            DestRelPosix = $destDriversRel
                            IsExecutable = $false
                        }
                        if ($countStats) { $stats.KeptBytes += $size }
                    }
                }
            }

            foreach ($infFile in [IO.Directory]::GetFiles($pkgRoot, '*.inf', [IO.SearchOption]::TopDirectoryOnly)) {
                $mapParams = @{ Inf = $infFile; Arch = $Arch }
                if ($activeSection) { $mapParams['ActiveSection'] = $activeSection }
                $aliases = & $WslMapScript @mapParams
                foreach ($kv in $aliases.GetEnumerator()) {
                    $dstName = [string]$kv.Key
                    $srcName = [string]$kv.Value
                    $srcFull = Join-Path $pkgRoot $srcName
                    if (-not [IO.File]::Exists($srcFull)) {
                        throw "Missing INF mapped Linux file $srcName in $pkgName"
                    }
                    if (-not $pkgTargetByRel.ContainsKey($srcName)) {
                        throw "Wrong ELF for $Arch in INF mapping ($dstName -> $srcFull)"
                    }
                    $targetObj = $pkgTargetByRel[$srcName]
                    if ($infAliases.ContainsKey($dstName) -and $infAliases[$dstName].Sha256 -ne $targetObj.Sha256) {
                        throw "显卡运行库同名内容冲突: $dstName"
                    }
                    $infAliases[$dstName] = $targetObj
                }
            }
        }

        if ($adapterElfs.Count -eq 0) {
            throw "No Linux UMD in $cardName"
        }

        # Group by component directory scope so loaders supersede raw implementations deterministically.
        $byScope = @{}
        foreach ($e in $adapterElfs) {
            $scopeKey = "$($e.Package)|" + ([IO.Path]::GetDirectoryName($e.RelPosix) -replace '\\', '/')
            if (-not $byScope.ContainsKey($scopeKey)) {
                $byScope[$scopeKey] = [Collections.Generic.List[object]]::new()
            }
            $byScope[$scopeKey].Add($e)
        }

        $adapterClaims = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
        function Add-Claim([string]$PublicName, $ElfObj, [string]$Origin) {
            if (-not (Test-SafeLeafName $PublicName)) { throw "Invalid alias $PublicName" }
            if (-not $adapterClaims.ContainsKey($PublicName)) {
                $adapterClaims[$PublicName] = [Collections.Generic.List[object]]::new()
            }
            $adapterClaims[$PublicName].Add([pscustomobject]@{
                Elf = $ElfObj
                Origin = $Origin
                IsLoader = ($ElfObj.FileName -cmatch '_loader\.so(?:\.\d+)*$')
            })
        }

        foreach ($kv in $infAliases.GetEnumerator()) {
            Add-Claim ([string]$kv.Key) $kv.Value 'inf'
        }

        foreach ($scopeItems in $byScope.Values) {
            $loaderSonames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $loaderStems = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($item in $scopeItems) {
                if ($item.FileName -cmatch '^(.+)_loader(\.so(?:\.\d+)*)$') {
                    $stemBase = $Matches[1] + '.so'
                    [void]$loaderStems.Add($stemBase)
                    if ($item.Soname) { [void]$loaderSonames.Add($item.Soname) }
                }
            }

            foreach ($item in $scopeItems) {
                $isLoader = ($item.FileName -cmatch '^(.+)_loader(\.so(?:\.\d+)*)$')
                if ($isLoader) {
                    $unversionedStem = $Matches[1] + '.so'
                    Add-Claim $item.FileName $item 'self'
                    if ($item.Soname) { Add-Claim $item.Soname $item 'soname' }
                    Add-Claim $unversionedStem $item 'loader-stem'
                    continue
                }

                # Do not expose raw implementation into /usr/lib/wsl/lib when a loader owns its SONAME or stem.
                $shadowedByLoader = ($item.Soname -and $loaderSonames.Contains($item.Soname))
                if (-not $shadowedByLoader) {
                    foreach ($ls in $loaderStems) {
                        if ($item.FileName -ceq $ls -or $item.FileName.StartsWith("$ls.", [StringComparison]::Ordinal)) {
                            $shadowedByLoader = $true
                            break
                        }
                    }
                }
                if ($shadowedByLoader) { continue }

                if (-not $infAliases.ContainsKey($item.FileName)) {
                    Add-Claim $item.FileName $item 'self'
                }
                if ($item.Soname -and -not $infAliases.ContainsKey($item.Soname)) {
                    Add-Claim $item.Soname $item 'soname'
                }
            }
        }

        foreach ($claimEntry in $adapterClaims.GetEnumerator()) {
            $pubName = [string]$claimEntry.Key
            $candidates = @($claimEntry.Value)
            $infPicks = @($candidates | Where-Object Origin -eq 'inf')
            $pool = if ($infPicks.Count -gt 0) {
                $infPicks
            } else {
                $ldrPicks = @($candidates | Where-Object IsLoader)
                if ($ldrPicks.Count -gt 0) { $ldrPicks } else { $candidates }
            }

            $hashes = @($pool | ForEach-Object { $_.Elf.Sha256 } | Sort-Object -Unique)
            if ($hashes.Count -ne 1) {
                throw "显卡运行库同名内容冲突: $pubName"
            }
            $winner = ($pool | Sort-Object { $_.Elf.DriversRelPosix })[0].Elf
            if ($bundleLibSet.Contains($pubName)) {
                throw "Vendor library collides with reserved Microsoft runtime: $pubName"
            }

            if ($globalLinks.ContainsKey($pubName)) {
                if ($globalLinks[$pubName].Sha256 -ne $winner.Sha256) {
                    throw "显卡运行库同名内容冲突: $pubName"
                }
            } else {
                $globalLinks[$pubName] = $winner
            }

            if ($winner.IsExecutable) {
                [void]$executables.Add($pubName)
            }
        }
    }

    # Verify intra-bundle DT_NEEDED closure across all target ELFs.
    foreach ($elfObj in $allTargetElfs) {
        $dirKey = "$($elfObj.Package)/" + ([IO.Path]::GetDirectoryName($elfObj.RelPosix) -replace '\\', '/')
        $localNames = $sameDirElfs[$dirKey]
        foreach ($req in $elfObj.Needed) {
            if ($globalLinks.ContainsKey($req) -or ($null -ne $localNames -and $localNames.Contains($req)) -or $bundleLibSet.Contains($req)) {
                continue
            }
            if (Test-GuestSystemLibraryName $req) {
                [void]$guestDeps.Add($req)
                continue
            }
            throw "Missing Linux dependency '$req' required by '$($elfObj.DriversRelPosix)' ($Arch)"
        }
    }

    $orderedLinks = [ordered]@{}
    $orderedSources = [ordered]@{}
    foreach ($k in ($globalLinks.Keys | Sort-Object)) {
        $w = $globalLinks[$k]
        $orderedLinks[$k] = "../drivers/$($w.DriversRelPosix)"
        $orderedSources[$k] = $w.SourcePath
    }

    return [pscustomobject]@{
        CopyEntries = @($copyByDest.Values | Sort-Object DestRelPosix)
        Links = $orderedLinks
        LinkSources = $orderedSources
        Executables = @($executables | Sort-Object)
        GuestDependencies = @($guestDeps | Sort-Object)
        Stats = [pscustomobject]$stats
    }
}
