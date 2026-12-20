#Requires -Version 7.4
# Run against a framework-dependent Windows publish, using its own FFmpeg tools. The workflows and the developing guide
# name this script alone, so it ends by running Test-Gallery.ps1, which checks images, folders and request paths.
param([Parameter(Mandatory)][string] $PublishDirectory)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $PublishDirectory).Path
$scratch = [IO.Directory]::CreateTempSubdirectory('ImageGallery-video-')
$server = $null
. (Join-Path $PSScriptRoot 'GalleryHost.ps1')

try {
    # The app writes its log beside the executable. Keep the release output pristine.
    $publish = Join-Path $scratch 'app'
    Copy-Item -LiteralPath $source -Destination $publish -Recurse
    # The gallery is a folder of its own inside the scratch folder, beside the copy of the application.
    $gallery = $scratch.CreateSubdirectory($scratch.Name).FullName
    $good = Join-Path $gallery 'good.mp4'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/video.mp4') -Destination $good
    # The same video under an extension that the Videos setting does not list until this run adds it.
    Copy-Item -LiteralPath $good -Destination (Join-Path $gallery 'clip.mov')

    # The synthetic H.264 fixture puts its metadata before the media payload. Both truncated
    # copies retain valid dimensions. One has no packets and the other has the start of its first packet.
    $bytes = [IO.File]::ReadAllBytes($good)
    $mdat = [Text.Encoding]::Latin1.GetString($bytes).IndexOf('mdat', [StringComparison]::Ordinal)
    if ($mdat -lt 0) { throw 'The fixture has no media payload.' }
    [IO.File]::WriteAllBytes((Join-Path $gallery 'empty.mp4'), $bytes[0..($mdat + 3)])
    [IO.File]::WriteAllBytes((Join-Path $gallery 'partial.mp4'), $bytes[0..($mdat + 8)])
    & (Join-Path $publish 'ffmpeg/ffmpeg.exe') -v error -nostdin -i $good -map 0:V:0 -c copy @(
        '-encryption_scheme', 'cenc-aes-ctr', '-encryption_key', '000102030405060708090a0b0c0d0e0f'
        '-encryption_kid', '101112131415161718191a1b1c1d1e1f', '-fflags', '+bitexact', (Join-Path $gallery 'encrypted.mp4')
    )
    if ($LASTEXITCODE -ne 0) { throw 'Could not generate the encrypted test input.' }

    $url = Start-Gallery $gallery 'server' @{ Videos__1 = 'mov' }

    $lock = [IO.File]::Open($good, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $failure = Invoke-WebRequest "$url/api/dir/" -SkipHttpErrorCheck -TimeoutSec 20
        if ($failure.StatusCode -ne 500) { throw 'An access error was mistaken for an unsupported video.' }
    } finally {
        $lock.Dispose()
    }
    if ((Invoke-RestMethod "$url/api/dir/status/" -TimeoutSec 10).percent -ne 0) { throw 'Failed scan left progress active.' }

    $index = Invoke-RestMethod "$url/api/dir/" -TimeoutSec 20
    if ($index.'good.mp4'.type -ne 'video' -or $index.'good.mp4'.previewUnavailable) { throw 'Lost playable video.' }
    # A preview is an MP4 file whatever its source is, and the icon is a still frame as wide as Icon:width.
    $preview = Get-Answer '/api/media/thumb/good.mp4'
    if ([string]$preview.Headers['Content-Type'] -ne 'video/mp4' -or
        [Text.Encoding]::Latin1.GetString($preview.RawContentStream.ToArray(), 4, 4) -ne 'ftyp') { throw 'The preview of the playable video is not an MP4 file.' }
    $icon = Get-Answer '/api/media/icon/good.mp4'
    if ([string]$icon.Headers['Content-Type'] -ne 'image/png' -or (Get-PngSize $icon)[0] -ne 100) { throw 'Unexpected icon for the playable video.' }
    $range = Invoke-WebRequest "$url/api/media/file/good.mp4" -Headers @{Range = 'bytes=0-7'} -TimeoutSec 10
    if ($range.StatusCode -ne 206 -or [string]$range.Headers['Content-Range'] -ne "bytes 0-7/$($bytes.Length)") { throw 'A byte range of the playable video was not served.' }
    if ($index.'clip.mov'.type -ne 'video' -or $index.'clip.mov'.previewUnavailable -or
        [string](Get-Answer '/api/media/thumb/clip.mov').Headers['Content-Type'] -ne 'video/mp4') { throw 'The preview of a MOV video is not served as MP4.' }
    foreach ($name in 'empty.mp4', 'partial.mp4', 'encrypted.mp4') {
        if ($index.$name.type -ne 'video' -or !$index.$name.previewUnavailable) { throw "Missing original-file fallback for $name." }
        $original = Invoke-WebRequest "$url/api/media/file/$name" -Headers @{Range = 'bytes=0-7'} -TimeoutSec 10
        if ($original.StatusCode -ne 206) { throw "Could not read the original $name." }
    }
    Write-Host 'Mixed video folder passed.'

    # The index is stored in the folder. A visit that finds nothing changed leaves it as it is, and a video without a
    # preview is tried again only after its file changes.
    $stored = Get-Item -LiteralPath (Join-Path $gallery '_meta.json')
    $stamp = [DateTime]::new(2001, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $stored.LastWriteTimeUtc = $stamp
    $again = Read-Json (Get-Answer '/api/dir/')
    $stored.Refresh()
    if ($stored.LastWriteTimeUtc -ne $stamp) { throw 'A visit that found nothing changed wrote the index again.' }
    if ($again.'good.mp4'.type -ne 'video' -or !$again.'partial.mp4'.previewUnavailable) { throw 'The stored index lost a video.' }
    [IO.File]::WriteAllBytes((Join-Path $gallery 'partial.mp4'), $bytes)
    if ((Read-Json (Get-Answer '/api/dir/')).'partial.mp4'.previewUnavailable) { throw 'A replaced video was not tried again.' }
    $null = Get-Answer '/api/media/thumb/partial.mp4'
    if (Get-ChildItem -LiteralPath (Join-Path $scratch 'work') -Force) { throw 'A video tool left a scratch file behind.' }
    Write-Host 'Stored index passed.'

    # A second gallery gives the FFmpeg tools a time limit that no run can meet. The playable video must fall back
    # to its original file, and the stopped tools must be gone.
    Stop-Gallery
    $limited = $scratch.CreateSubdirectory("$($scratch.Name)-limited").FullName
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/video.mp4') -Destination (Join-Path $limited 'good.mp4')
    $url = Start-Gallery $limited 'limited' @{ MediaToolTimeout = '0.001' }
    $index = Invoke-RestMethod "$url/api/dir/" -TimeoutSec 20
    if ($index.'good.mp4'.type -ne 'video' -or !$index.'good.mp4'.previewUnavailable) { throw 'A tool that passed its time limit did not fall back to the original file.' }
    $tools = @(Get-Process ffmpeg, ffprobe -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($publish, [StringComparison]::OrdinalIgnoreCase) })
    if ($tools) { throw 'A tool that passed its time limit is still running.' }
    Write-Host 'Tool time limit passed.'
} finally {
    Stop-Gallery
    if ($scratch.Parent.FullName.TrimEnd('\') -eq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $scratch.FullName -Recurse -Force
    }
}

& (Join-Path $PSScriptRoot 'Test-Gallery.ps1') -PublishDirectory $source
