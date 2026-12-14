param(
    [Parameter(Mandatory=$true)][ValidateSet('Install','Restore')][string]$Mode,
    [string]$GameDir='F:\Steam\steamapps\common\hackGU'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Get-CpkHash([string]$FilePath) {
    return (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash
}
function Copy-CpkRange($InputStream, $OutputStream, [long]$Length) {
    while ($Length -gt 0) {
        $read = $InputStream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $Length))
        if ($read -le 0) { throw '예상보다 파일이 짧습니다.' }
        $OutputStream.Write($buffer,0,$read)
        $Length -= $read
    }
}
function Test-GameClosed {
    if (Get-Process -Name hackGU -ErrorAction SilentlyContinue) { throw '게임을 먼저 종료하세요.' }
}
$zip = $null
$jobs = @()
$done = @()
$committed = $false
try {
    Test-GameClosed
    if (-not (Test-Path -LiteralPath (Join-Path $GameDir 'cpk') -PathType Container)) {
        $GameDir = (Read-Host 'hackGU 설치 폴더의 전체 경로를 입력하세요').Trim('"')
    }
    $root = (Get-Item -LiteralPath $GameDir).FullName
    $cpk = (Get-Item -LiteralPath (Join-Path $root 'cpk')).FullName
    $backup = Join-Path $root '_hackGU_KO_backup_04'
    $patch = Join-Path $PSScriptRoot 'korean.patch'
    if ((Get-CpkHash $patch) -ne '9449f5cce8e997360b5ce46a3e49b9583f58763f95af6c7fd1ccb0d3f68f9017') {
        throw '패치 데이터의 SHA-256이 다릅니다. 압축을 다시 풀어 주세요.'
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($patch)
    $reader = [IO.StreamReader]::new($zip.GetEntry('plan.json').Open())
    try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    $buffer = [byte[]]::new(1048576)
    Write-Host "대상 폴더  $root"
    Write-Host '원본과 백업을 검사하는 중입니다.'
    foreach ($item in $manifest.archives.PSObject.Properties) {
        $name = $item.Name
        if ($name -notmatch '^hackGU_(cmn|vol[1-4])_[ai](_pc)?\.cpk$') {throw $name}
        $d = $item.Value
        $path = Join-Path $cpk $name
        $bak = Join-Path $backup $name
        $hash = Get-CpkHash $path
        if ($Mode -eq 'Restore' -and $hash -eq $d.original) {continue}
        if ($hash -eq $d.patched) {
            if (-not [IO.File]::Exists($bak) -or (Get-CpkHash $bak) -ne $d.original) {throw "원본 백업을 확인하세요. $name"}
            if ($Mode -eq 'Install') {continue}
        } elseif ($hash -eq $d.original -and $Mode -eq 'Install') {
            if ([IO.File]::Exists($bak)) {throw "기존 백업을 보존하기 위해 중단합니다. $bak"}
        } else {throw "파일 버전이 다르거나 다른 패치가 있습니다. $name"}
        $tmp = Join-Path $backup ([Guid]::NewGuid().ToString('N')+'.tmp')
        $jobs += [pscustomobject]@{Name=$name;Data=$d;Live=$path;Bak=$bak;Temp=$tmp}
    }
    if ($jobs.Count -eq 0) {Write-Host '이미 요청한 상태입니다.'; exit 0}
    [void][IO.Directory]::CreateDirectory($backup)
    foreach ($dir in @($cpk,$backup)) {
        if ((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw "연결된 폴더는 지원하지 않습니다. $dir"}
    }
    if ($Mode -eq 'Install') {
        foreach ($job in $jobs) {
            Write-Host "한글 파일 생성 중  $($job.Name)"
            $source = [IO.File]::OpenRead($job.Live)
            try {
                $payload = $zip.GetEntry($job.Name).Open()
                try {
                    $out = [IO.File]::Open($job.Temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write)
                    try {
                        foreach ($op in $job.Data.ops) {
                            if ($op[0] -lt 0) {Copy-CpkRange $payload $out $op[1]}
                            else {
                                $source.Position = $op[0]
                                Copy-CpkRange $source $out $op[1]
                            }
                        }
                        if ($out.Length -ne $job.Data.size -or $payload.ReadByte() -ne -1) {throw $job.Name}
                    } finally {$out.Dispose()}
                } finally {$payload.Dispose()}
            } finally {$source.Dispose()}
            if ((Get-CpkHash $job.Temp) -ne $job.Data.patched) {throw "생성 파일 검증 실패  $($job.Name)"}
        }
    }
    Test-GameClosed
    Write-Host '파일을 교체하고 결과를 확인합니다.'
    foreach ($job in $jobs) {
        if ($Mode -eq 'Install') {
            if ([IO.File]::Exists($job.Bak) -or (Get-CpkHash $job.Live) -ne $job.Data.original) {throw $job.Name}
            [IO.File]::Replace($job.Temp,$job.Live,$job.Bak)
        } else {
            if ((Get-CpkHash $job.Live) -ne $job.Data.patched) {throw $job.Name}
            [IO.File]::Replace($job.Bak,$job.Live,$job.Temp)
        }
        $done += $job
    }
    foreach ($job in $done) {
        $expected = if ($Mode -eq 'Install') {$job.Data.patched} else {$job.Data.original}
        if ((Get-CpkHash $job.Live) -ne $expected) {throw $job.Name}
    }
    $committed = $true
    if ($Mode -eq 'Install') {Write-Host "설치 완료. 일본어 설정을 권장합니다. 원본 백업  $backup"}
    else {Write-Host '원본 복구와 해시 확인을 마쳤습니다.'}
} catch {
    Write-Host "중단  $($_.Exception.Message)" -ForegroundColor Red
    for ($i=$done.Count-1; $i -ge 0; $i--) {
        $job=$done[$i]
        try {
            if ($Mode -eq 'Install') {[IO.File]::Replace($job.Bak,$job.Live,$job.Temp)}
            else {[IO.File]::Replace($job.Temp,$job.Live,$job.Bak)}
        } catch {Write-Warning "자동 복구 실패  $($job.Name). 백업 폴더를 보존하세요."}
    }
    exit 1
} finally {
    if ($null -ne $zip) {$zip.Dispose()}
    foreach ($job in $jobs) {
        if (($committed -or $Mode -eq 'Install') -and [IO.File]::Exists($job.Temp)) {
            Remove-Item -LiteralPath $job.Temp -ErrorAction SilentlyContinue
        }
    }
}
