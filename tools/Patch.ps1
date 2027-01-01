param(
    [Parameter(Mandatory=$true)][ValidateSet('Install','Restore')][string]$Mode,
    [string]$GameDir=''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

# 해시는 Windows 내장 모듈로 계산한다(큰 동영상도 빠르다).
function New-Sha { return [Security.Cryptography.SHA256CryptoServiceProvider]::new() }
function Get-Sha([string]$FilePath) {
    $h = New-Sha; $f = [IO.File]::OpenRead($FilePath)
    try { return [BitConverter]::ToString($h.ComputeHash($f)).Replace('-','').ToLowerInvariant() } finally { $f.Dispose(); $h.Dispose() }
}
function Copy-Range($InputStream, $OutputStream, [long]$Length) {
    while ($Length -gt 0) {
        $read = $InputStream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $Length))
        if ($read -le 0) { throw '예상보다 파일이 짧습니다.' }
        $OutputStream.Write($buffer,0,$read)
        $Length -= $read
    }
}
function Add-Hash($Stream, $Hash, [long]$Length) {
    while ($Length -gt 0) {
        $read = $Stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $Length))
        if ($read -le 0) { throw '예상보다 파일이 짧습니다.' }
        [void]$Hash.TransformBlock($buffer,0,$read,$null,0)
        $Length -= $read
    }
}
# 바뀌는 구간과 그 밖을 따로 해시해 파일 상태를 가린다: original, patched, partial(이전 설치가 중간에 끊김), other(다른 판)
function Get-FileState([string]$FilePath, $Item) {
    if (-not [IO.File]::Exists($FilePath) -or ([IO.FileInfo]$FilePath).Length -ne $Item.size) { return 'other' }
    $out = New-Sha; $in = New-Sha; $f = [IO.File]::OpenRead($FilePath)
    try {
        [long]$pos = 0
        foreach ($r in $Item.ranges) {
            Add-Hash $f $out ([long]$r[0] - $pos); Add-Hash $f $in ([long]$r[1]); $pos = [long]$r[0] + [long]$r[1]
        }
        Add-Hash $f $out ($f.Length - $pos)
        $none = [byte[]]::new(0)
        [void]$out.TransformFinalBlock($none,0,0); [void]$in.TransformFinalBlock($none,0,0)
        $o = [BitConverter]::ToString($out.Hash).Replace('-','').ToLowerInvariant()
        $i = [BitConverter]::ToString($in.Hash).Replace('-','').ToLowerInvariant()
    } finally { $f.Dispose(); $out.Dispose(); $in.Dispose() }
    if ($o -ne $Item.rest) { return 'other' }
    if ($i -eq $Item.old) { return 'original' }
    if ($i -eq $Item.new) { return 'patched' }
    return 'partial'
}
# 구간만 모은 자료(백업이나 패치 데이터)를 파일의 제자리에 쓴다.
function Write-Ranges([string]$FilePath, $Item, $Source) {
    $f = [IO.File]::Open($FilePath,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read)
    try {
        foreach ($r in $Item.ranges) { $f.Position = [long]$r[0]; Copy-Range $Source $f ([long]$r[1]) }
        $f.Flush($true)
    } finally { $f.Dispose() }
}
function Save-Ranges([string]$FilePath, $Item, [string]$Target) {
    $tmp = $Target + '.tmp'
    $f = [IO.File]::OpenRead($FilePath)
    try {
        $o = [IO.File]::Open($tmp,[IO.FileMode]::Create,[IO.FileAccess]::Write)
        try { foreach ($r in $Item.ranges) { $f.Position = [long]$r[0]; Copy-Range $f $o ([long]$r[1]) }; $o.Flush($true) } finally { $o.Dispose() }
    } finally { $f.Dispose() }
    if ((Get-Sha $tmp) -ne $Item.old) { throw "백업 검증 실패  $($Item.path)" }
    if ([IO.File]::Exists($Target)) { [IO.File]::Delete($Target) }
    [IO.File]::Move($tmp,$Target)
}
function Set-FileState($Job, [string]$To) {
    if ($To -eq 'patched') { $src = $zip.GetEntry($Job.Entry).Open() } else { $src = [IO.File]::OpenRead($Job.Bak) }
    try { Write-Ranges $Job.Live $Job.Data $src } finally { $src.Dispose() }
}
function Test-GameClosed {
    if (Get-Process -Name hackGU, hackGU_* -ErrorAction SilentlyContinue) { throw '게임을 먼저 종료하세요.' }
}
# 게임 폴더 확인과 탐색. 드라이브 문자를 가정하지 않고, 없는 드라이브나 잘못된 경로에서도 오류를 내지 않는다.
# (Join-Path 는 없는 드라이브를 만나면 바로 멈추므로 쓰지 않는다.)
function Test-GameDir([string]$Dir) {
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
    try { return [IO.Directory]::Exists([IO.Path]::Combine($Dir, 'cpk')) } catch { return $false }
}
function Find-GameDir {
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($v in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) { if ($v) { $roots.Add([IO.Path]::Combine($v, 'Steam')) } }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try { if ($d.DriveType -ne [IO.DriveType]::Fixed -or -not $d.IsReady) { continue } } catch { continue }
        foreach ($s in 'Steam', 'SteamLibrary', 'Program Files (x86)\Steam', 'Program Files\Steam', 'Games\Steam', 'Games\SteamLibrary', 'Games') { $roots.Add($d.Name + $s) }
    }
    $libs = New-Object System.Collections.Generic.List[string]
    foreach ($r in $roots) {
        try {
            if (-not [IO.Directory]::Exists([IO.Path]::Combine($r, 'steamapps'))) { continue }
            $libs.Add($r)
            $vdf = [IO.Path]::Combine($r, 'steamapps\libraryfolders.vdf')
            if (-not [IO.File]::Exists($vdf)) { continue }
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '(?im)^\s*"(?:path|\d+)"\s+"([^"\r\n]+)"')) {
                $libs.Add(($m.Groups[1].Value -replace '\\\\', '\'))
            }
        } catch {}
    }
    foreach ($lib in $libs) {
        try {
            $cand = [IO.Path]::Combine($lib, 'steamapps\common\hackGU')
            if (Test-GameDir $cand) { return $cand }
        } catch {}
    }
    return ''
}
$zip = $null
$jobs = @()
$fjobs = @()
$done = @()
$fdone = @()
$committed = $false
try {
    Test-GameClosed
    $GameDir = ([string]$GameDir).Trim().Trim('"')
    if ($GameDir) {
        if (-not (Test-GameDir $GameDir)) { throw "지정한 폴더에 cpk 폴더가 없습니다. hackGU 설치 폴더를 지정하세요. $GameDir" }
    } else {
        $GameDir = Find-GameDir
        if ($GameDir) { Write-Host "게임 폴더를 찾았습니다. $GameDir" }
        else {
            Write-Host '게임 폴더를 자동으로 찾지 못했습니다.'
            Write-Host 'Steam 라이브러리에서 게임 우클릭 > 관리 > 로컬 파일 보기로 열리는 폴더의 경로를 붙여 넣으세요.'
            $GameDir = ([string](Read-Host 'hackGU 설치 폴더의 전체 경로를 입력하세요')).Trim().Trim('"')
            if (-not (Test-GameDir $GameDir)) { throw "cpk 폴더가 들어 있는 hackGU 설치 폴더가 아닙니다. $GameDir" }
        }
    }
    $root = (Get-Item -LiteralPath $GameDir).FullName
    $cpk = (Get-Item -LiteralPath (Join-Path $root 'cpk')).FullName
    $backup = Join-Path $root '_hackGU_KO_backup_04'
    $patch = Join-Path $PSScriptRoot 'korean.patch'
    if ((Get-Sha $patch) -ne '863dfc455174aa3722523ef54bb192b0e1a5061e0812f0234ea49341ef929ee3') {
        throw '패치 데이터의 SHA-256이 다릅니다. 압축을 다시 풀어 주세요.'
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($patch)
    $reader = [IO.StreamReader]::new($zip.GetEntry('plan.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    $buffer = [byte[]]::new(1048576)
    Write-Host "대상 폴더  $root"
    Write-Host '원본과 백업을 검사하는 중입니다. 동영상까지 확인하느라 몇 분 걸릴 수 있습니다.'
    [long]$need = 0
    foreach ($item in $manifest.archives.PSObject.Properties) {
        $name = $item.Name
        if ($name -notmatch '^hackGU_(cmn|vol[1-4])_[ai](_pc)?\.cpk$') {throw $name}
        $d = $item.Value
        $path = Join-Path $cpk $name
        $bak = Join-Path $backup $name
        $hash = Get-Sha $path
        $hasBak = [IO.File]::Exists($bak)
        $from = ''
        if ($hash -eq $d.original) {
            if ($Mode -eq 'Restore') {continue}
            if ($hasBak) {
                # 게임 파일이 이미 원본이면 같은 내용의 백업은 그대로 다시 쓴다.
                if ((Get-Sha $bak) -ne $d.original) {throw "기존 백업을 보존하기 위해 중단합니다. $bak"}
                $from = 'again'
            } else {$from = 'original'}
        } elseif ($hash -eq $d.patched -or @($d.prev) -contains $hash) {
            if (-not $hasBak -or (Get-Sha $bak) -ne $d.original) {throw "원본 백업을 확인하세요. $name"}
            if ($Mode -eq 'Install' -and $hash -eq $d.patched) {continue}
            $from = 'older'
        } else {throw "파일 버전이 다르거나 다른 패치가 있습니다. $name"}
        $tmp = Join-Path $backup ([Guid]::NewGuid().ToString('N')+'.tmp')
        if ($Mode -eq 'Install') {$need += [long]$d.size}
        $jobs += [pscustomobject]@{Name=$name;Data=$d;Live=$path;Bak=$bak;Temp=$tmp;Prev=($tmp+'.prev');From=$from;Hash=$hash}
    }
    $index = -1
    foreach ($d in @($manifest.files)) {
        $index++
        $name = [string]$d.path
        if ($name -notmatch '^(hackGU\.exe|hackGU_(vol[1-4]|title|terminal)\.dll|cmn/movie/([A-Za-z0-9_]+/){0,4}[A-Za-z0-9_]+\.usm)$') {throw $name}
        $path = Join-Path $root ($name.Replace('/','\'))
        $bak = Join-Path $backup ($name.Replace('/','_')+'.orig')
        $state = Get-FileState $path $d
        if ($state -eq 'other') {throw "파일 버전이 다르거나 다른 패치가 있습니다. $name"}
        if ($Mode -eq 'Restore' -and $state -eq 'original') {continue}
        if ($state -ne 'original') {
            if (-not [IO.File]::Exists($bak) -or (Get-Sha $bak) -ne $d.old) {throw "원본 백업을 확인하세요. $name"}
            if ($Mode -eq 'Install' -and $state -eq 'patched') {continue}
        } else {foreach ($r in $d.ranges) {$need += [long]$r[1]}}
        $fjobs += [pscustomobject]@{Name=$name;Data=$d;Live=$path;Bak=$bak;Entry="files/$index";State=$state}
    }
    if ($jobs.Count + $fjobs.Count -eq 0) {Write-Host '이미 요청한 상태입니다.'; exit 0}
    $free = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($root)).AvailableFreeSpace
    if ($free -lt $need + 268435456) {throw ('디스크 공간이 모자랍니다. {0:N1}GB가 더 필요합니다.' -f (($need + 268435456 - $free)/1GB))}
    [void][IO.Directory]::CreateDirectory($backup)
    $dirs = @($cpk,$backup)
    foreach ($job in $fjobs) {
        $part = $job.Name.Split('/')
        for ($i = 1; $i -lt $part.Count; $i++) {$dirs += Join-Path $root ($part[0..($i-1)] -join '\')}
    }
    foreach ($dir in @($dirs | Select-Object -Unique)) {
        if ((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw "연결된 폴더는 지원하지 않습니다. $dir"}
    }
    if ($Mode -eq 'Install') {
        foreach ($job in $jobs) {
            Write-Host "한글 파일 생성 중  $($job.Name)"
            $source = [IO.File]::OpenRead($(if ($job.From -eq 'older') {$job.Bak} else {$job.Live}))
            try {
                $payload = $zip.GetEntry($job.Name).Open()
                try {
                    $out = [IO.File]::Open($job.Temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write)
                    try {
                        foreach ($op in $job.Data.ops) {
                            if ($op[0] -lt 0) {Copy-Range $payload $out $op[1]}
                            else {
                                $source.Position = $op[0]
                                Copy-Range $source $out $op[1]
                            }
                        }
                        if ($out.Length -ne $job.Data.size -or $payload.ReadByte() -ne -1) {throw $job.Name}
                    } finally {$out.Dispose()}
                } finally {$payload.Dispose()}
            } finally {$source.Dispose()}
            if ((Get-Sha $job.Temp) -ne $job.Data.patched) {throw "생성 파일 검증 실패  $($job.Name)"}
        }
        foreach ($job in $fjobs) {
            if ($job.State -eq 'original') {Write-Host "원본 구간 백업 중  $($job.Name)"; Save-Ranges $job.Live $job.Data $job.Bak}
        }
    }
    Test-GameClosed
    Write-Host '파일을 교체하고 결과를 확인합니다.'
    foreach ($job in $jobs) {
        if ((Get-Sha $job.Live) -ne $job.Hash) {throw $job.Name}
        if ($Mode -eq 'Restore') {[IO.File]::Replace($job.Bak,$job.Live,$job.Temp)}
        elseif ($job.From -eq 'original') {[IO.File]::Replace($job.Temp,$job.Live,$job.Bak)}
        else {[IO.File]::Replace($job.Temp,$job.Live,$job.Prev)}
        $done += $job
    }
    $want = if ($Mode -eq 'Install') {'patched'} else {'original'}
    foreach ($job in $fjobs) {
        Write-Host "교체 중  $($job.Name)"
        $fdone += $job
        Set-FileState $job $want
        if ((Get-FileState $job.Live $job.Data) -ne $want) {throw "교체 결과가 다릅니다. $($job.Name)"}
    }
    foreach ($job in $done) {
        $expected = if ($Mode -eq 'Install') {$job.Data.patched} else {$job.Data.original}
        if ((Get-Sha $job.Live) -ne $expected) {throw $job.Name}
    }
    $committed = $true
    if ($Mode -eq 'Install') {Write-Host "설치 완료. 일본어 설정을 권장합니다. 원본 백업  $backup"}
    else {Write-Host '원본 복구와 해시 확인을 마쳤습니다.'}
} catch {
    Write-Host "중단  $($_.Exception.Message)" -ForegroundColor Red
    for ($i=$fdone.Count-1; $i -ge 0; $i--) {
        $job=$fdone[$i]
        # 설치 중이었으면 원본으로, 복구 중이었으면 한글판으로 되돌린다.
        try {Set-FileState $job $(if ($Mode -eq 'Install') {'original'} else {'patched'})}
        catch {Write-Warning "자동 복구 실패  $($job.Name). 백업 폴더를 보존하고 다시 실행하세요."}
    }
    for ($i=$done.Count-1; $i -ge 0; $i--) {
        $job=$done[$i]
        try {
            if ($Mode -eq 'Restore') {[IO.File]::Replace($job.Temp,$job.Live,$job.Bak)}
            elseif ($job.From -eq 'original') {[IO.File]::Replace($job.Bak,$job.Live,$job.Temp)}
            else {[IO.File]::Replace($job.Prev,$job.Live,$job.Temp)}
        } catch {Write-Warning "자동 복구 실패  $($job.Name). 백업 폴더를 보존하세요."}
    }
    exit 1
} finally {
    if ($null -ne $zip) {$zip.Dispose()}
    foreach ($job in $jobs) {
        if (($committed -or $Mode -eq 'Install') -and [IO.File]::Exists($job.Temp)) {
            Remove-Item -LiteralPath $job.Temp -ErrorAction SilentlyContinue
        }
        if ($committed -and [IO.File]::Exists($job.Prev)) {Remove-Item -LiteralPath $job.Prev -ErrorAction SilentlyContinue}
    }
    if ($committed -and $Mode -eq 'Restore') {
        foreach ($job in $fjobs) {Remove-Item -LiteralPath $job.Bak -ErrorAction SilentlyContinue}
    }
}
