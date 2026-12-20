# Shared by the test scripts, which dot-source it. The caller keeps its scratch folder in $scratch and its copy of the
# publish output in $publish, and stops the gallery when it is done.

# Starts the published gallery on a free port and returns its address. $settings adds to its environment.
function Start-Gallery([string] $gallery, [string] $name, [hashtable] $settings = @{}) {
    $log = Join-Path $scratch "$name.log"
    $start = @{
        FilePath = (Join-Path $publish 'ImageGallery.exe'); WorkingDirectory = $publish; WindowStyle = 'Hidden'
        Environment = @{ GalleryPath = $gallery; TempDir = (Join-Path $scratch 'work'); ASPNETCORE_URLS = 'http://127.0.0.1:0' } + $settings
        RedirectStandardOutput = $log; RedirectStandardError = (Join-Path $scratch "$name.err"); PassThru = $true
    }
    $script:server = Start-Process @start
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        if ($server.HasExited) { throw "Gallery exited during startup. $(Get-Content $log -Raw)" }
        if ([DateTime]::UtcNow -gt $deadline) { throw 'Timed out waiting for the gallery.' }
        Start-Sleep -Milliseconds 100
        $output = Get-Content -LiteralPath $log -Raw
        $listener = [regex]::Match("$output", 'Now listening on: (http://127\.0\.0\.1:\d+)')
    } until ($listener.Success)
    $listener.Groups[1].Value
}

# Stops the gallery that Start-Gallery started.
function Stop-Gallery {
    if ($server -and !$server.HasExited) {
        $server.Kill($true)
        $server.WaitForExit()
    }
}

# Requests a path from the gallery at $url and throws unless it answers with $status. The gallery keeps its answers
# in a response cache for seven days, so each request asks it to look again.
function Get-Answer([string] $path, [int] $status = 200) {
    $answer = Invoke-WebRequest "$url$path" -Headers @{ 'Cache-Control' = 'no-cache' } -SkipHttpErrorCheck -TimeoutSec 20
    if ($answer.StatusCode -ne $status) {
        $detail = if ($answer.StatusCode -ge 500) { [Text.Encoding]::UTF8.GetString($answer.RawContentStream.ToArray()) }
        throw "$path answered $($answer.StatusCode), not $status. $detail"
    }
    $answer
}

# Reads the body of an answer as JSON.
function Read-Json($answer) {
    [Text.Encoding]::UTF8.GetString($answer.RawContentStream.ToArray()) | ConvertFrom-Json
}

# Reads the width and the height from the header of an answer that is a PNG image.
function Get-PngSize($answer) {
    $png = $answer.RawContentStream.ToArray()
    if ($png.Length -lt 24 -or [Convert]::ToHexString($png, 0, 8) -ne '89504E470D0A1A0A') { throw 'The answer is not a PNG image.' }
    [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png, 16))
    [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($png, 20))
}

# Reads a whole number of $size bytes at $at, stored with its smallest byte first when $little is set.
function Read-Number([byte[]] $bytes, [int] $at, [int] $size, [bool] $little) {
    $number = 0
    for ($i = 0; $i -lt $size; $i++) {
        $index = if ($little) { $at + $size - 1 - $i } else { $at + $i }
        $number = $number * 256 + $bytes[$index]
    }
    $number
}

# Reads the width, the height and the EXIF orientation of an answer that is a JPEG image. An image without an
# orientation counts as 1, which is upright.
function Get-JpegShape($answer) {
    $jpeg = $answer.RawContentStream.ToArray()
    if ($jpeg.Length -lt 4 -or [Convert]::ToHexString($jpeg, 0, 2) -ne 'FFD8') { throw 'The answer is not a JPEG image.' }
    $orientation = 1
    # Each segment is FF, a marker and a length that counts itself. The frame header gives the size.
    for ($at = 2; $at + 9 -lt $jpeg.Length -and $jpeg[$at] -eq 0xFF; $at += 2 + $length) {
        $marker = $jpeg[$at + 1]
        $length = Read-Number $jpeg ($at + 2) 2 $false
        if ($marker -eq 0xE1 -and [Convert]::ToHexString($jpeg, $at + 4, 6) -eq '457869660000') {
            # "Exif", two zero bytes, then a TIFF header whose first directory holds the orientation as tag 0112.
            $tiff = $at + 10
            $little = $jpeg[$tiff] -eq 0x49
            $directory = $tiff + (Read-Number $jpeg ($tiff + 4) 4 $little)
            $count = Read-Number $jpeg $directory 2 $little
            for ($i = 0; $i -lt $count; $i++) {
                $entry = $directory + 2 + 12 * $i
                if ((Read-Number $jpeg $entry 2 $little) -eq 0x0112) { $orientation = Read-Number $jpeg ($entry + 8) 2 $little }
            }
        }
        if ($marker -ge 0xC0 -and $marker -le 0xCF -and $marker -notin 0xC4, 0xC8, 0xCC) {
            return (Read-Number $jpeg ($at + 7) 2 $false), (Read-Number $jpeg ($at + 5) 2 $false), $orientation
        }
    }
    throw 'The JPEG image has no frame header.'
}
