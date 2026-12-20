#Requires -Version 7.4
# Run against a framework-dependent Windows publish. Checks images, folders, the paths the gallery refuses and
# RegenerateThumbnails. Test-VideoFallback.ps1 runs this script after its own checks.
param([Parameter(Mandatory)][string] $PublishDirectory)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $PublishDirectory).Path
$scratch = [IO.Directory]::CreateTempSubdirectory('ImageGallery-gallery-')
$server = $null
. (Join-Path $PSScriptRoot 'GalleryHost.ps1')

# Writes one frame of the video fixture as a PNG image of the given size, with the gallery's own FFmpeg.
function New-Image([string] $path, [string] $size) {
    & (Join-Path $publish 'ffmpeg/ffmpeg.exe') -v error -nostdin -y -i (Join-Path $PSScriptRoot 'fixtures/video.mp4') -map 0:V:0 `
        -vf "scale=$size" -frames:v 1 -c:v png -f image2 -update 1 $path
    if ($LASTEXITCODE -ne 0) { throw "Could not generate $path." }
}

# The name of the memory-mapped file in which the gallery keeps the progress of a visit to a folder: a hash of the
# folder's full path, in upper case and with no separator at its end.
function Get-ProgressName([string] $folder) {
    $path = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($folder)).ToUpperInvariant()
    'ImageGallery-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($path)))
}

# Opens the memory-mapped file of that name and writes a percentage into it, as a visit under way does. The mapping
# lasts until it is disposed.
function New-Progress([string] $name, [byte] $percent) {
    $mapping = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateOrOpen($name, 2048)
    $view = $mapping.CreateViewAccessor()
    try { $view.Write(0, $percent) } finally { $view.Dispose() }
    $mapping
}

try {
    # The app writes its log beside the executable. Keep the release output pristine.
    $publish = Join-Path $scratch 'app'
    Copy-Item -LiteralPath $source -Destination $publish -Recurse
    # The gallery is a folder of its own inside the scratch folder, beside the copy of the application.
    $gallery = $scratch.CreateSubdirectory($scratch.Name).FullName

    # The same 48 by 32 image at the top, in a folder, two folders down and in a second folder called album. A folder
    # without media, a folder whose name starts with $ and a file that is not media must stay out of the index.
    $photo = Join-Path $gallery 'photo.png'
    New-Image $photo '48:32'
    Copy-Item -LiteralPath $photo -Destination (Join-Path $gallery 'Shot.PNG')
    # A 48 by 32 JPEG whose EXIF orientation is a quarter turn, with an IPTC object name and caption.
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/captioned.jpg') -Destination $gallery
    Set-Content -LiteralPath (Join-Path $gallery 'notes.txt') -Value 'Not media.'
    foreach ($folder in 'album', 'outer/inner', 'outer/inner/album', '$hidden') {
        $null = [IO.Directory]::CreateDirectory((Join-Path $gallery $folder))
        Copy-Item -LiteralPath $photo -Destination (Join-Path $gallery "$folder/photo.png")
    }
    $null = [IO.Directory]::CreateDirectory((Join-Path $gallery 'empty'))
    Set-Content -LiteralPath (Join-Path $gallery 'empty/notes.txt') -Value 'Not media.'

    # A folder beside the gallery whose name starts with the gallery's name. Its image carries the streams that the
    # gallery serves, so a request that got out would be answered.
    $sibling = [IO.Directory]::CreateDirectory("${gallery}-sibling").FullName
    Copy-Item -LiteralPath $photo -Destination (Join-Path $sibling 'photo.png')
    foreach ($stream in 'thumbnail.png', 'icon.png', '_meta.json') {
        Set-Content -LiteralPath (Join-Path $sibling 'photo.png') -Stream $stream -Value 'Outside the gallery.'
    }

    $url = Start-Gallery $gallery 'server'

    $index = Read-Json (Get-Answer '/api/dir/')
    $names = @($index.PSObject.Properties.Name)
    if (Compare-Object $names 'album/photo.png', 'captioned.jpg', 'outer/inner/photo.png', 'photo.png', 'Shot.PNG') { throw "Unexpected index entries: $names." }
    $image = $index.'photo.png'
    if ($image.type -ne 'image' -or $image.title -ne 'photo.png' -or $image.width -ne 48 -or $image.height -ne 32) { throw 'The index does not describe the image.' }
    # The thumbnail is the largest 4:3 part of the image, 40 by 30, at Thumbnail:width.
    $thumbnail = Get-Answer '/api/media/thumb/photo.png'
    if ([string]$thumbnail.Headers['Content-Type'] -ne 'image/png' -or "$(Get-PngSize $thumbnail)" -ne '260 195') { throw 'Unexpected image thumbnail.' }
    $original = Get-Answer '/api/media/file/photo.png'
    if ([string]$original.Headers['Content-Type'] -ne 'image/png' -or "$(Get-PngSize $original)" -ne '48 32') { throw 'The original image was not served.' }
    $caption = Get-Answer '/api/media/meta/photo.png'
    if ([string]$caption.Headers['Content-Type'] -notlike 'application/json*' -or 'Caption' -cnotin (Read-Json $caption).PSObject.Properties.Name) { throw 'The image has no caption record.' }
    if ($index.'Shot.PNG'.type -ne 'image' -or [string](Get-Answer '/api/media/thumb/Shot.PNG').Headers['Content-Type'] -ne 'image/png') { throw 'An upper-case extension was not treated as an image.' }
    # A browser turns the original as its EXIF orientation says, so the index gives the turned width and height.
    $captioned = $index.'captioned.jpg'
    if ($captioned.title -cne 'Harbour at dusk' -or $captioned.width -ne 32 -or $captioned.height -ne 48) { throw 'The index does not give the IPTC object name or the turned dimensions.' }
    if ((Read-Json (Get-Answer '/api/media/meta/captioned.jpg')).Caption -cne 'Fishing boats tied up for the night.') { throw 'The IPTC caption was not stored.' }
    $thumbnail = Get-Answer '/api/media/thumb/captioned.jpg'
    if ([string]$thumbnail.Headers['Content-Type'] -ne 'image/jpeg') { throw 'The thumbnail of a JPEG image is not a JPEG image.' }
    # The thumbnail is cut for the shape the browser shows: the 32 by 36 part of the turned image that is 8:9, at
    # Thumbnail:width. It is stored upright, so that the browser has no turn left to make.
    $shape = "$(Get-JpegShape $thumbnail)"
    if ($shape -ne '260 292 1') { throw "The thumbnail of a turned image has width, height and EXIF orientation $shape, not 260 292 1." }
    Write-Host 'Image folder passed.'

    # A folder is listed under the path of its first media file, which also gives it its icon.
    $album = $index.'album/photo.png'
    $nested = $index.'outer/inner/photo.png'
    if ($album.type -ne 'dir' -or $album.title -ne 'album' -or $nested.type -ne 'dir' -or $nested.title -ne 'outer') { throw 'A folder is not listed under its first media file.' }
    $icon = Get-Answer '/api/media/icon/album/photo.png'
    if ([string]$icon.Headers['Content-Type'] -ne 'image/png' -or "$(Get-PngSize $icon)" -ne '100 67') { throw 'The folder icon does not fit Icon:width and Icon:height.' }
    # The page asks for a folder with a slash at the end. Inside a folder, files are listed by name and folders still
    # by their path from the top of the gallery, which is where the page looks for their icons.
    $inside = Read-Json (Get-Answer '/api/dir/album/')
    if ("$($inside.PSObject.Properties.Name)" -ne 'photo.png' -or $inside.'photo.png'.type -ne 'image') { throw 'A folder does not list its own image.' }
    $null = Get-Answer '/api/media/thumb/album/photo.png'
    $inner = (Read-Json (Get-Answer '/api/dir/outer/')).'outer/inner/photo.png'
    if ($inner.type -ne 'dir' -or $inner.title -ne 'inner') { throw 'A folder inside a folder is not listed by its path from the top.' }
    $null = Get-Answer '/api/media/icon/outer/inner/photo.png'
    Write-Host 'Folders passed.'

    # Every request for a folder opens the memory-mapped file that holds the progress of a visit to it. Holding the
    # one of a folder at 50 percent makes the gallery find a visit under way there, without any timing. The other
    # folder called album is not held up, also not by a mapping under the bare name, which both once shared.
    $held = New-Progress (Get-ProgressName (Join-Path $gallery 'outer/inner/album')) 50
    $bare = New-Progress 'album' 50
    try {
        $null = Get-Answer '/api/dir/outer/inner/album/' 409
        if ((Read-Json (Get-Answer '/api/dir/status/outer/inner/album/')).percent -ne 50) { throw 'A folder does not report the progress of the visit under way.' }
        $null = Get-Answer '/api/dir/album/'
        if ((Read-Json (Get-Answer '/api/dir/status/album/')).percent -ne 0) { throw 'A folder reports the progress of another folder with the same name.' }
    } finally {
        $held.Dispose()
        $bare.Dispose()
    }
    if ((Read-Json (Get-Answer '/api/dir/outer/inner/album/')).'photo.png'.type -ne 'image') { throw 'A folder stayed held after its visit ended.' }
    Write-Host 'Progress passed.'

    # The client folds a plain ../ before it sends, so the separators are percent-encoded. A path that leaves a folder
    # and comes back is served, which shows that the server resolves what it is sent: the refusals are the guard's own.
    $null = Get-Answer '/api/media/file/album%5C..%5Cphoto.png'
    $null = Get-Answer '/api/dir/album%5C..%5Calbum'
    $outside = "..%5C$($scratch.Name)-sibling"
    $refused = @(
        '/api/media/file/..%5Capp%5Cappsettings.json'
        "/api/media/file/$([uri]::EscapeDataString((Join-Path $publish 'appsettings.json')))"
        '/api/dir/..%5C'
        '/api/dir/status/..%5C'
        "/api/dir/$outside"
        "/api/dir/status/$outside"
        "/api/dir/$([uri]::EscapeDataString($sibling))"
        '/api/dir/missing'
        '/api/dir/status/missing'
    )
    # A media route with nothing after it names no file.
    foreach ($route in 'file', 'thumb', 'icon', 'meta') {
        $refused += "/api/media/$route/$outside%5Cphoto.png", "/api/media/$route/missing.png", "/api/media/$route/"
    }
    foreach ($path in $refused) { $null = Get-Answer $path 404 }
    Write-Host 'Paths outside the gallery passed.'

    # An index that was cut short, as a full disk or a stopped server leaves it, is built again.
    $stored = Join-Path $gallery 'album/_meta.json'
    Set-Content -LiteralPath $stored -Value (Get-Content -LiteralPath $stored -Raw).Substring(0, 20) -NoNewline
    if ((Read-Json (Get-Answer '/api/dir/album/')).'photo.png'.type -ne 'image') { throw 'A folder with a cut-off index lost its image.' }
    # Throws while the stored index is still cut off.
    $null = Get-Content -LiteralPath $stored -Raw | ConvertFrom-Json
    # The index is written beside itself and moved into place. While another program reads it, it cannot be replaced:
    # a visit with something new to store still answers, the stored index stays whole, and the next visit stores it.
    Copy-Item -LiteralPath $photo -Destination (Join-Path $gallery 'album/second.png')
    $reader = [IO.File]::Open($stored, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ((Read-Json (Get-Answer '/api/dir/album/')).'second.png'.type -ne 'image') { throw 'A folder whose index is being read does not list a new image.' }
    } finally {
        $reader.Dispose()
    }
    if ((Get-Content -LiteralPath $stored -Raw | ConvertFrom-Json).'second.png') { throw 'The index was replaced while another program read it.' }
    $null = Get-Answer '/api/dir/album/'
    if ((Get-Content -LiteralPath $stored -Raw | ConvertFrom-Json).'second.png'.Type -ne 'image') { throw 'The visit after a failed write did not store the index.' }
    if (Test-Path -LiteralPath "$stored.tmp") { throw 'A write of the index left its draft behind.' }
    Write-Host 'Cut-off index passed.'

    # A file that is not an image under an image's name, and one that is empty, as an interrupted copy leaves it.
    # Both are left out, and neither hides the rest of the folder or the folder that holds only such a file.
    Set-Content -LiteralPath (Join-Path $gallery 'broken.png') -Value 'Not an image.'
    [IO.File]::WriteAllBytes((Join-Path $gallery 'zero.png'), [byte[]]::new(0))
    $null = [IO.Directory]::CreateDirectory((Join-Path $gallery 'damaged'))
    Set-Content -LiteralPath (Join-Path $gallery 'damaged/broken.png') -Value 'Not an image.'
    $index = Read-Json (Get-Answer '/api/dir/')
    if ($index.'photo.png'.type -ne 'image' -or $index.'captioned.jpg'.type -ne 'image') { throw 'An unreadable image hid the readable ones.' }
    if ($index.'broken.png' -or $index.'zero.png') { throw 'An unreadable image is listed.' }
    if (@((Read-Json (Get-Answer '/api/dir/damaged/')).PSObject.Properties).Count) { throw 'An unreadable image is listed in its own folder.' }

    # A one-pixel image is smaller than either crop ratio and still gets a thumbnail.
    [IO.File]::WriteAllBytes((Join-Path $gallery 'dot.png'), [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR42mP4z8AAAAMBAQD3A0FDAAAAAElFTkSuQmCC'))
    $dot = (Read-Json (Get-Answer '/api/dir/')).'dot.png'
    if ($dot.type -ne 'image' -or $dot.width -ne 1 -or $dot.height -ne 1) { throw 'A one-pixel image is not listed.' }
    $null = Get-PngSize (Get-Answer '/api/media/thumb/dot.png')
    Write-Host 'Unreadable and tiny images passed.'

    # The page a visitor opens, and every script and style sheet that it or one of its scripts names, must be in the
    # published output. A browser runs a module script only when it is served as JavaScript.
    $files = foreach ($name in 'Default.htm', 'App.js', 'Viewer.js') {
        $text = [Text.Encoding]::UTF8.GetString((Get-Answer "/$name").RawContentStream.ToArray())
        [regex]::Matches($text, '["''](?:\./)?([\w./-]+\.(?:js|css))["'']') | ForEach-Object { $_.Groups[1].Value }
    }
    if ('App.js' -notin $files -or 'Viewer.js' -notin $files) { throw 'The page does not name its scripts in the way this test reads them.' }
    foreach ($file in $files) {
        $type = [string](Get-Answer "/$file").Headers['Content-Type']
        if ($file -like '*.js' -and $type -notlike '*javascript*') { throw "$file is served as $type." }
    }
    Write-Host 'Page files passed.'

    # RegenerateThumbnails reads every file again. Without it, an image replaced under its old name keeps its entry.
    Stop-Gallery
    New-Image $photo '30:40'
    # A video carries a still icon from an earlier visit, here one that is no image. One video is listed itself and
    # the other stands for its folder.
    $clips = 'clip.mp4', 'reel/clip.mp4'
    $null = [IO.Directory]::CreateDirectory((Join-Path $gallery 'reel'))
    foreach ($clip in $clips) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/video.mp4') -Destination (Join-Path $gallery $clip)
        Set-Content -LiteralPath (Join-Path $gallery $clip) -Stream 'icon.png' -Value 'An earlier icon.'
    }
    $url = Start-Gallery $gallery 'regenerate' @{ RegenerateThumbnails = 'true' }
    $image = (Read-Json (Get-Answer '/api/dir/')).'photo.png'
    if ($image.width -ne 30 -or $image.height -ne 40) { throw 'RegenerateThumbnails did not read the replaced image.' }
    # The image is now nearer to 8:9 than to 4:3, so the thumbnail is the 24 by 27 part at Thumbnail:width.
    if ("$(Get-PngSize (Get-Answer '/api/media/thumb/photo.png'))" -ne '260 292') { throw 'RegenerateThumbnails kept the old thumbnail.' }
    foreach ($clip in $clips) {
        $icon = Get-Answer "/api/media/icon/$clip"
        if ([Convert]::ToHexString($icon.RawContentStream.ToArray(), 0, 4) -ne '89504E47') { throw "RegenerateThumbnails kept the old icon of $clip." }
        if ((Get-PngSize $icon)[0] -ne 100) { throw "The new icon of $clip is not as wide as Icon:width." }
    }
    Write-Host 'Regeneration passed.'
} finally {
    Stop-Gallery
    if ($scratch.Parent.FullName.TrimEnd('\') -eq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $scratch.FullName -Recurse -Force
    }
}
