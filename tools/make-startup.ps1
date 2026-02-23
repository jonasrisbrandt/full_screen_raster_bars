# create s dir
New-Item -ItemType Directory -Force "$PSScriptRoot\..\uae\dh0\s" | Out-Null

# write amiga startup-sequence as ascii + lf
$path = Join-Path $PSScriptRoot "..\uae\dh0\s\startup-sequence"
[System.IO.File]::WriteAllBytes(
    $path,
    [System.Text.Encoding]::ASCII.GetBytes("DH0:demo`n")
)