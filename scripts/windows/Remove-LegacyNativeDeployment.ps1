<#
.SYNOPSIS
Decommissions the obsolete native Windows DeyPay deployment (DeyPayAuthDev).

.DESCRIPTION
The Docker deployment replaced the native backend, its two Windows service
identities and its dedicated PostgreSQL 18 data directory. This script removes
only resources it can prove belong to that environment:

  * Local accounts DeyPayDevAPI and DeyPayDevAuth, when their SIDs equal the
    SIDs the legacy installer recorded under admin\<name>.sid, and their profiles.
  * Scheduled tasks and services that run as those accounts or start programs
    from the legacy directory, and processes started from it (including a
    postgres.exe serving the legacy pgdata directory).
  * The legacy browser certificate, matched by the thumbprint of the legacy
    ingress\browser.crt, from the current user's and machine's Root stores.
  * The legacy directory itself (configuration, credentials, outbox, backups,
    binaries and the PostgreSQL 18 data directory). Customer data is not migrated.

It never touches the shared PostgreSQL installation or its service, other
databases, Docker, the "DeyPay local CA" used by the Docker deployment, Git
worktrees or any other account.

Without -Execute it only prints the inventory (dry run). Removing accounts and
profiles requires an elevated PowerShell started by the same Windows user who
owns the legacy directory. Windows asks for confirmation before deleting a
certificate from the current user's Root store.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1
powershell -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1 -Execute
#>
[CmdletBinding()]
param(
    [switch]$Execute,
    [string]$LegacyRoot = (Join-Path $env:LOCALAPPDATA 'DeyPayAuthDev'),
    [string]$Repository = (Join-Path $env:USERPROFILE 'Desktop\Projects\DeyPay')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Accounts = @('DeyPayDevAPI', 'DeyPayDevAuth')
$mode = if ($Execute) { 'EXECUTE' } else { 'DRY RUN' }
function Write-Step([string]$Message) { Write-Host "[$mode] $Message" }
function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---- Preflight: prove what the legacy environment is ----------------------------
$root = $null
if (Test-Path -LiteralPath $LegacyRoot -PathType Container) {
    $root = (Resolve-Path -LiteralPath $LegacyRoot).ProviderPath
    foreach ($marker in 'RUNBOOK.txt', 'admin\services.py', 'pgdata\PG_VERSION') {
        if (-not (Test-Path -LiteralPath (Join-Path $root $marker))) {
            throw "$root lacks $marker; refusing to treat it as the legacy DeyPay environment."
        }
    }
    if ($root -notlike "$env:LOCALAPPDATA\*") { throw "The legacy directory must be inside the current user's LOCALAPPDATA." }
    Write-Step "Legacy directory: $root"
} else {
    Write-Step "Legacy directory not present: $LegacyRoot"
}
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($Accounts -contains ($me.Name -split '\\')[-1]) { throw 'Run this as the primary Windows user, not a legacy service identity.' }

$targets = @()
foreach ($name in $Accounts) {
    $user = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
    if (-not $user) { Write-Step "Account $name not present."; continue }
    $recorded = if ($root) { Join-Path $root "admin\$name.sid" } else { $null }
    if (-not $recorded -or -not (Test-Path -LiteralPath $recorded)) { throw "No recorded SID for $name; refusing to remove an unverified account." }
    $expected = (Get-Content -LiteralPath $recorded -Raw).Trim()
    if ($user.SID.Value -ne $expected) { throw "Account $name SID does not match the legacy record; refusing." }
    $admins = Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | Where-Object { $_.SID -eq $user.SID }
    if ($admins) { throw "Account $name is an administrator; refusing automatic removal." }
    $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$($user.SID.Value)'" -ErrorAction SilentlyContinue
    $targets += [pscustomobject]@{ Name = $name; Sid = $user.SID.Value; Profile = $profile }
    Write-Step ("Account {0} {1}; profile {2}" -f $name, $user.SID.Value, $(if ($profile) { $profile.LocalPath } else { 'none' }))
}
$sids = @($targets | ForEach-Object Sid)

$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
    $principal = $_.Principal.UserId
    ($Accounts | Where-Object { $principal -like "*$_" }) -or
    ($root -and (($_.Actions | Format-List * | Out-String) -like "*$root*"))
})
$tasks | ForEach-Object { Write-Step "Scheduled task $($_.TaskPath)$($_.TaskName)" }
$services = @(Get-CimInstance Win32_Service | Where-Object {
    $start = "$($_.StartName)"
    ($Accounts | Where-Object { $start -like "*$_" }) -or ($root -and "$($_.PathName)" -like "*$root*")
})
$services | ForEach-Object { Write-Step "Service $($_.Name) ($($_.State))" }
$processes = @(Get-CimInstance Win32_Process | Where-Object {
    ($root -and ("$($_.CommandLine) $($_.ExecutablePath)" -like "*$root*")) -or
    ($sids -and ($owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid -ErrorAction SilentlyContinue) -and $sids -contains $owner.Sid)
})
$processes | ForEach-Object { Write-Step "Process $($_.ProcessId) $($_.Name)" }

$certificates = @()
if ($root -and (Test-Path -LiteralPath (Join-Path $root 'ingress\browser.crt'))) {
    $legacy = New-Object Security.Cryptography.X509Certificates.X509Certificate2((Join-Path $root 'ingress\browser.crt'))
    foreach ($store in 'Cert:\CurrentUser\Root', 'Cert:\LocalMachine\Root') {
        $certificates += @(Get-ChildItem $store | Where-Object Thumbprint -eq $legacy.Thumbprint |
            ForEach-Object { [pscustomobject]@{ Path = "$store\$($_.Thumbprint)"; Subject = $_.Subject } })
    }
}
$certificates | ForEach-Object { Write-Step "Trusted legacy certificate $($_.Subject) at $($_.Path)" }

$sharedPostgres = @(Get-Service -Name 'postgresql*' -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Status)" })
$worktrees = if (Test-Path -LiteralPath $Repository) { @(git -C $Repository worktree list --porcelain | Where-Object { $_ -like 'worktree *' }).Count } else { $null }
Write-Step "Preserved: shared PostgreSQL services [$($sharedPostgres -join ', ')], $worktrees Git worktrees, Docker resources, DeyPay local CA."

if (-not $Execute) { Write-Step 'No changes made. Re-run with -Execute in an elevated PowerShell to remove the items above.'; return }
if ($targets -and -not (Test-Elevated)) { throw 'Removing accounts and profiles requires an elevated PowerShell for the same user.' }

# ---- Removal, in dependency order ---------------------------------------------------
foreach ($task in $tasks) { Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false; Write-Step "Removed task $($task.TaskName)" }
foreach ($service in $services) {
    if ($service.State -ne 'Stopped') { Stop-Service -Name $service.Name -Force }
    & sc.exe delete $service.Name | Out-Null; Write-Step "Removed service $($service.Name)"
}
$pgCtl = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\pg_ctl.exe' -ErrorAction SilentlyContinue | Select-Object -Last 1
if ($root -and $pgCtl -and ($processes | Where-Object Name -eq 'postgres.exe')) {
    & $pgCtl.FullName stop -D (Join-Path $root 'pgdata') -m fast -w | Out-Null
}
foreach ($process in $processes) { Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue }
foreach ($target in $targets) {
    if ($target.Profile) { $target.Profile | Remove-CimInstance; Write-Step "Removed profile $($target.Profile.LocalPath)" }
    Remove-LocalUser -SID $target.Sid; Write-Step "Removed account $($target.Name)"
}
foreach ($certificate in $certificates) { Remove-Item -LiteralPath $certificate.Path; Write-Step "Removed trust for $($certificate.Subject)" }
if ($root) {
    try { Remove-Item -LiteralPath $root -Recurse -Force }
    catch {
        # Files created by the service identities can deny the owner; reclaim and retry.
        & takeown.exe /F $root /R /D Y | Out-Null
        & icacls.exe $root /grant "*$($me.User.Value):(OI)(CI)F" /T /C /Q | Out-Null
        Remove-Item -LiteralPath $root -Recurse -Force
    }
    Write-Step "Removed $root"
}

# ---- Verification -------------------------------------------------------------------
$left = @($Accounts | Where-Object { Get-LocalUser -Name $_ -ErrorAction SilentlyContinue })
if ($left) { throw "Accounts remain: $($left -join ', ')" }
if ($root -and (Test-Path -LiteralPath $root)) { throw "$root remains" }
$after = @(Get-Service -Name 'postgresql*' -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Status)" })
if (($after -join ',') -ne ($sharedPostgres -join ',')) { throw 'Shared PostgreSQL service state changed unexpectedly.' }
if ($null -ne $worktrees -and @(git -C $Repository worktree list --porcelain | Where-Object { $_ -like 'worktree *' }).Count -ne $worktrees) { throw 'Git worktree count changed.' }
Write-Step 'Legacy native deployment removed; shared PostgreSQL, Git worktrees and Docker were preserved.'
