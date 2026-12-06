# Read CopyFiles sections that target the Linux runtime directory (11, lxss\lib).
param(
    [Parameter(Mandatory)][string]$Inf,
    [ValidateSet('x86_64','aarch64')][string]$Arch,
    [string]$ActiveSection
)
$ErrorActionPreference = 'Stop'
if (-not $Arch) {
    $osArch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    $Arch = switch ($osArch) {
        'X64'   { 'x86_64' }
        'Arm64' { 'aarch64' }
        default { throw "Unsupported host architecture: $osArch" }
    }
}
$decoration = if ($Arch -eq 'aarch64') { 'arm64' } else { 'amd64' }

function Test-ApplicableSection([string]$Name) {
    if ($Name -match '(?:^|\.)(?:NT)?(amd64|arm64|x86|arm)(?:\.|$)') {
        return $Matches[1].ToLowerInvariant() -eq $decoration
    }
    return $true
}

$sections = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::OrdinalIgnoreCase)
$strings = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
$current = ''
$pending = ''
foreach ($rawLine in [IO.File]::ReadLines($Inf)) {
    $line = ($rawLine -split ';', 2)[0].Trim()
    if (-not $line) { continue }
    if ($line.EndsWith('\')) {
        $pending += $line.Substring(0, $line.Length - 1).TrimEnd() + ' '
        continue
    }
    if ($pending) {
        $line = $pending + $line
        $pending = ''
    }
    if ($line -match '^\[([^\]]+)\]$') {
        $current = $Matches[1].Trim()
        if (-not $sections.ContainsKey($current)) {
            $sections[$current] = [Collections.Generic.List[string]]::new()
        }
    } elseif ($current) {
        $sections[$current].Add($line)
    }
}

foreach ($secName in $sections.Keys) {
    if ($secName -ieq 'Strings') {
        foreach ($row in $sections[$secName]) {
            if ($row -match '^([^=]+?)\s*=\s*(.*)$') {
                $k = $Matches[1].Trim().Trim('"')
                $v = $Matches[2].Trim().Trim('"')
                $strings[$k] = $v
            }
        }
    }
}

function Expand-InfTokens([string]$Text) {
    if (-not $Text -or -not $Text.Contains('%')) { return $Text }
    return ([regex]::Replace($Text, '%([^%]+)%', {
        param($m)
        $token = $m.Groups[1].Value
        if ($token -eq '') { return '%' }
        if ($strings.ContainsKey($token)) { return $strings[$token] }
        return $m.Value
    }))
}

$lxssTargets = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($secName in $sections.Keys) {
    if ($secName -notmatch '^DestinationDirs(?:\.|$)') { continue }
    if (-not (Test-ApplicableSection $secName)) { continue }
    foreach ($entry in $sections[$secName]) {
        $expanded = Expand-InfTokens $entry
        if ($expanded -notmatch '^([^=]+?)\s*=\s*(.+)$') { continue }
        $copySec = $Matches[1].Trim()
        $rhs = $Matches[2].Split(',')
        if ($rhs.Count -lt 2) { continue }
        $dirId = $rhs[0].Trim(' ', '"')
        $subDir = ($rhs[1].Trim(' ', '"') -replace '/', '\').Trim('\')
        if ($dirId -eq '11' -and $subDir -ieq 'lxss\lib' -and (Test-ApplicableSection $copySec)) {
            [void]$lxssTargets.Add($copySec)
        }
    }
}

$activeCopySections = $null
if ($ActiveSection -and $lxssTargets.Count -gt 0) {
    $queue = [Collections.Generic.Queue[string]]::new()
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($secName in $sections.Keys) {
        if (($secName -ieq $ActiveSection -or $secName.StartsWith("$ActiveSection.", [StringComparison]::OrdinalIgnoreCase)) -and (Test-ApplicableSection $secName)) {
            if ($visited.Add($secName)) { $queue.Enqueue($secName) }
        }
    }
    $found = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    while ($queue.Count -gt 0) {
        $sec = $queue.Dequeue()
        if (-not $sections.ContainsKey($sec)) { continue }
        foreach ($line in $sections[$sec]) {
            $expanded = Expand-InfTokens $line
            if ($expanded -match '^CopyFiles\s*=\s*(.+)$') {
                foreach ($part in $Matches[1].Split(',')) {
                    $t = $part.Trim(' ', '"')
                    if ($t -and -not $t.StartsWith('@') -and $lxssTargets.Contains($t)) {
                        [void]$found.Add($t)
                    }
                }
            } elseif ($expanded -match '^Needs\s*=\s*(.+)$') {
                foreach ($need in $Matches[1].Split(',')) {
                    $n = $need.Trim(' ', '"')
                    if ($n -and $sections.ContainsKey($n) -and $visited.Add($n)) {
                        $queue.Enqueue($n)
                    }
                }
            }
        }
    }
    if ($found.Count -gt 0) { $activeCopySections = $found }
}

$selectedSections = if ($null -ne $activeCopySections) { $activeCopySections } else { $lxssTargets }
$aliases = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)

foreach ($copy in $selectedSections) {
    if (-not $sections.ContainsKey($copy)) { continue }
    foreach ($rawRow in $sections[$copy]) {
        $row = Expand-InfTokens $rawRow
        $parts = $row.Split(',')
        $dst = $parts[0].Trim(' ', '"')
        if ($dst.StartsWith('@')) {
            $dst = $dst.Substring(1).Trim(' ', '"')
            $src = $dst
        } else {
            $src = if ($parts.Count -gt 1 -and $parts[1].Trim()) { $parts[1].Trim(' ', '"') } else { $dst }
        }
        if (-not $dst) { continue }
        if ($src -notmatch '^[A-Za-z0-9_+.-]+$' -or $dst -notmatch '^[A-Za-z0-9_+.-]+$' -or $src -in '.', '..' -or $dst -in '.', '..') {
            throw "Unsupported INF filename in ${Inf}: $rawRow"
        }
        if ($aliases.ContainsKey($dst) -and $aliases[$dst] -cne $src) {
            throw "Ambiguous Linux driver file $dst"
        }
        $aliases[$dst] = $src
    }
}
$aliases
