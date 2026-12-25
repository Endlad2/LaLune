# SPDX-License-Identifier: Apache-2.0
param([Parameter(Mandatory = $true)][string]$Manifest)
$ErrorActionPreference = 'Stop'
$work = Split-Path -Parent $Manifest
$ready = $false
$managerInstalled = $false

function Move-WithRetry([string]$Source, [string]$Destination) {
    for ($attempt = 0; ; $attempt++) {
        try {
            Move-Item -LiteralPath $Source -Destination $Destination
            return
        } catch {
            if ($attempt -ge 24) { throw }
            Start-Sleep -Milliseconds 250
        }
    }
}

try {
    $request = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    $appPid = [int]$request.appPid
    $target = [string]$request.target
    $payload = [string]$request.payload
    $executable = [string]$request.executable
    $backend = [string]$request.backend
    $manager = [string]$request.manager
    if ($appPid -le 0 -or !(Test-Path -LiteralPath $executable -PathType Leaf) -or
        !(Test-Path -LiteralPath $payload -PathType Container) -or
        !(Test-Path -LiteralPath $backend -PathType Leaf) -or [string]::IsNullOrWhiteSpace($manager)) {
        throw 'Invalid LaLune update manifest.'
    }
    # Confirm the hand-off before the (potentially slow) Authenticode checks.
    # LaLune waits only a short time for this marker; keeping it after the
    # signature probes made updater launches time out on machines with a large
    # certificate store or a slow antivirus.
    $backup = "$payload.previous"
    $merged = "$payload.ready"
    $managerBackup = "$manager.$appPid.previous"
    $managerStaged = "$manager.$appPid.pending"
    [System.IO.File]::WriteAllText((Join-Path $work 'update-ready'), 'ready')
    $ready = $true
    # Pin updates to the existing installation's signer and require a valid
    # Authenticode chain. Never install stock unsigned portable executables.
    $oldSignature = Get-AuthenticodeSignature -LiteralPath $executable
    $newSignature = Get-AuthenticodeSignature -LiteralPath (Join-Path $payload 'LaLune.exe')
    $backendSignature = Get-AuthenticodeSignature -LiteralPath $backend
    if ($oldSignature.Status -ne 'Valid' -or
        $newSignature.Status -ne 'Valid' -or
        $backendSignature.Status -ne 'Valid' -or
        $newSignature.SignerCertificate.Thumbprint -ne $oldSignature.SignerCertificate.Thumbprint -or
        $backendSignature.SignerCertificate.Thumbprint -ne $oldSignature.SignerCertificate.Thumbprint) {
        throw 'LaLune update does not match the installed Authenticode signer.'
    }
    $process = Get-Process -Id $AppPid -ErrorAction SilentlyContinue
    if ($process -and !$process.WaitForExit(30000)) { throw 'LaLune did not exit.' }
    robocopy.exe $Target $merged /E /SL /SJ /R:1 /W:1 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Could not stage the existing installation.' }
    robocopy.exe $Payload $merged /E /IS /IT /R:1 /W:1 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'Could not stage the new files.' }
    [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $manager))
    Copy-Item -LiteralPath $Backend -Destination $managerStaged
    Move-WithRetry $target $backup
    try {
        Move-Item -LiteralPath $merged -Destination $Target
        if (Test-Path -LiteralPath $manager) {
            Move-WithRetry $manager $managerBackup
        }
        Move-Item -LiteralPath $managerStaged -Destination $manager
        $managerInstalled = $true
        Start-Process -FilePath $Executable -WorkingDirectory $Target
    } catch {
        if ($managerInstalled) {
            Move-Item -LiteralPath $manager -Destination $managerStaged
        }
        if (Test-Path -LiteralPath $managerBackup) {
            Move-Item -LiteralPath $managerBackup -Destination $manager
        }
        if (Test-Path -LiteralPath $Target) {
            Move-Item -LiteralPath $Target -Destination $merged
        }
        Move-Item -LiteralPath $backup -Destination $Target
        throw
    }
} catch {
    $failure = $_
    [System.IO.File]::WriteAllText((Join-Path $work 'update-error.log'), "$failure")
    if ($ready) {
        if ((Test-Path -LiteralPath $executable) -and !(Get-Process -Id $appPid -ErrorAction SilentlyContinue)) {
            Start-Process -FilePath $executable -WorkingDirectory $target
        }
        Add-Type -AssemblyName System.Windows.Forms
        [void][System.Windows.Forms.MessageBox]::Show($failure.Exception.Message, 'LaLune')
    }
    exit 1
}
