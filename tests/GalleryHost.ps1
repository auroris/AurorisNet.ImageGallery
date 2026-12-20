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
