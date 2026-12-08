<#
.SYNOPSIS
Decommissions the obsolete native Windows DeyPay deployment (DeyPayAuthDev).

.DESCRIPTION
The Docker deployment replaced the native backend, its two Windows service
identities and its dedicated PostgreSQL data directory. This script removes only
resources it can prove belong to that environment:

  * Local accounts DeyPayDevAPI and DeyPayDevAuth, when their SIDs equal the SIDs
    the legacy installer recorded under admin\<name>.sid and belong to this
    machine, and their profiles (only directly under the profiles directory).
  * Scheduled tasks and services whose principal resolves to exactly one of those
    SIDs, or whose program or PostgreSQL data directory is inside the legacy
    directory (an exact path-prefix check, never a name or suffix match).
  * Processes running as those SIDs or from the legacy directory, and a
    PostgreSQL server for the legacy data directory, which is stopped with
    pg_ctl and verified stopped before any data is deleted. This script's own
    process and its parent chain are never stopped.
  * The legacy browser certificate, matched by the thumbprint of the legacy
    ingress\browser.crt, from the current user's and machine's Root stores.
  * The legacy directory %LOCALAPPDATA%\DeyPayAuthDev (configuration, credentials,
    outbox, backups, binaries and PostgreSQL data). Customer data is not migrated.

It never touches the shared PostgreSQL installation or its services, other
databases, Docker, the "DeyPay local CA" used by the Docker deployment, Git
worktrees or any other account. Junctions, symbolic links and other reparse
points inside the legacy directory abort the run before anything is changed.

Without -Execute it only prints the inventory (dry run). -Execute requires a
PowerShell that the same Windows user started with "Run as administrator"; the
script never requests elevation itself. Every step is verified and the run stops
at the first failure, listing what was completed. Re-running is safe: completed
steps are skipped, and a directory removal that was interrupted resumes from its
staging name (DeyPayAuthDev.removing).

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Remove-LegacyNativeDeployment.ps1 -Execute
#>
[CmdletBinding()]
param(
    [switch]$Execute,
    [string]$Repository = (Join-Path $env:USERPROFILE 'Desktop\Projects\DeyPay')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Accounts = @('DeyPayDevAPI', 'DeyPayDevAuth')
$mode = if ($Execute) { 'EXECUTE' } else { 'DRY RUN' }
$StampName = '.deypay-decommission.json'
function Write-Step([string]$Message) { Write-Host "[$mode] $Message" }
function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Get-FullPath([string]$Path) { [IO.Path]::GetFullPath($Path).TrimEnd('\') }
function Test-SamePath([string]$A, [string]$B) { [string]::Equals((Get-FullPath $A), (Get-FullPath $B), [StringComparison]::OrdinalIgnoreCase) }
# True only for the directory itself or a path strictly inside it.
function Test-Under([string]$Path, [string]$Directory) {
    if (-not $Path -or -not $Directory) { return $false }
    try { $full = Get-FullPath $Path } catch { return $false }
    $full.Equals($Directory, [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($Directory + '\', [StringComparison]::OrdinalIgnoreCase)
}
function Test-ReparsePoint([string]$Path) {
    ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0
}
# The path and each of its ancestors must be ordinary directories.
function Assert-NoReparseAncestry([string]$Path) {
    $cursor = Get-FullPath $Path
    while ($cursor) {
        if ((Test-Path -LiteralPath $cursor) -and (Test-ReparsePoint $cursor)) {
            throw "$cursor is a junction, symbolic link or other reparse point; refusing."
        }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
}
# Walks a tree without following links: reports reparse points and unreadable directories.
function Get-TreeHazards([string]$Directory) {
    $links = New-Object System.Collections.Generic.List[string]
    $unreadable = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($Directory)
    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        try { $entries = [IO.Directory]::GetFileSystemEntries($current) } catch { $unreadable.Add($current); continue }
        foreach ($entry in $entries) {
            $attributes = [IO.File]::GetAttributes($entry)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) { $links.Add($entry) }
            elseif ($attributes -band [IO.FileAttributes]::Directory) { $pending.Push($entry) }
        }
    }
    [pscustomobject]@{ Links = @($links); Unreadable = @($unreadable) }
}
function Invoke-Native([string]$Description, [scriptblock]$Command) {
    $output = & $Command 2>&1
    if ($LASTEXITCODE -ne 0) { throw "$Description failed (exit code $LASTEXITCODE): $($output | Out-String)".Trim() }
    $output
}
function Resolve-Sid([string]$Account) {
    if (-not $Account) { return $null }
    if ($Account -match '^S-1-[0-9-]+$') { return $Account }
    $name = $Account -replace '^\.\\', "$env:COMPUTERNAME\"
    try { ([Security.Principal.NTAccount]$name).Translate([Security.Principal.SecurityIdentifier]).Value } catch { $null }
}
# The program a command line starts: the quoted first token, or the first token.
function Get-CommandProgram([string]$CommandLine) {
    if (-not $CommandLine) { return $null }
    if ($CommandLine -match '^\s*"([^"]+)"') { return $Matches[1] }
    if ($CommandLine -match '^\s*(\S+)') { return $Matches[1] }
    $null
}
function Get-WorktreeCount {
    if (-not (Test-Path -LiteralPath $Repository -PathType Container)) { return $null }
    $lines = Invoke-Native 'git worktree list' { git -C $Repository worktree list --porcelain }
    @($lines | Where-Object { "$_" -like 'worktree *' }).Count
}
function Get-SharedPostgres { @(Get-Service -Name 'postgresql*' -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Status)" }) }

# ---- Preflight: prove what the legacy environment is (read-only) ------------------
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($Accounts -contains ($me.Name -split '\\')[-1]) { throw 'Run this as the primary Windows user, not a legacy service identity.' }
$appData = Get-FullPath $env:LOCALAPPDATA
$root = Join-Path $appData 'DeyPayAuthDev'
$staging = Join-Path $appData 'DeyPayAuthDev.removing'
Assert-NoReparseAncestry $appData
$stamp = $null
$dir = $null
if ((Test-Path -LiteralPath $root) -and (Test-Path -LiteralPath $staging)) {
    throw "Both $root and $staging exist; review them manually before re-running."
}
if (Test-Path -LiteralPath $root) {
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "$root is not a directory; refusing." }
    Assert-NoReparseAncestry $root
    foreach ($marker in 'RUNBOOK.txt', 'admin\services.py', 'pgdata\PG_VERSION') {
        $path = Join-Path $root $marker
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Test-ReparsePoint $path)) {
            throw "$root lacks the ordinary file $marker; refusing to treat it as the legacy DeyPay environment."
        }
    }
    $dir = $root
    Write-Step "Legacy directory: $root"
} elseif (Test-Path -LiteralPath $staging) {
    # An earlier -Execute run staged the directory for removal and was interrupted.
    Assert-NoReparseAncestry $staging
    $stampPath = Join-Path $staging $StampName
    if (Test-Path -LiteralPath $stampPath -PathType Leaf) {
        $stamp = Get-Content -LiteralPath $stampPath -Raw | ConvertFrom-Json
        if (-not (Test-SamePath $stamp.root $root)) { throw "$stampPath does not describe $root; refusing." }
    } elseif (@(Get-ChildItem -LiteralPath $staging -Force).Count -gt 0) {
        throw "$staging has content but no decommission record; review it manually."
    }
    $dir = $staging
    Write-Step "Interrupted removal found: $staging"
} else {
    Write-Step "Legacy directory not present: $root"
}

$hazards = $null
if ($dir) {
    $hazards = Get-TreeHazards $dir
    if ($hazards.Links.Count -gt 0) {
        throw "Reparse points inside $dir; refusing to remove anything:`n  $($hazards.Links -join "`n  ")"
    }
    if ($hazards.Unreadable.Count -gt 0) {
        Write-Step "$($hazards.Unreadable.Count) directories are readable only by the legacy identities; -Execute reclaims them one directory at a time (no link is followed)."
    }
}

# Account SIDs recorded by the legacy installer (or by the interrupted run's stamp).
$machineDomain = (Get-LocalUser | Where-Object { $_.SID.Value -like 'S-1-5-21-*-500' } | Select-Object -First 1).SID.AccountDomainSid
$recorded = @{}
foreach ($name in $Accounts) {
    $value = $null
    if ($stamp) { $value = $stamp.accounts.$name }
    elseif ($root -and $dir -eq $root) {
        $file = Join-Path $root "admin\$name.sid"
        if (Test-Path -LiteralPath $file -PathType Leaf) { $value = (Get-Content -LiteralPath $file -Raw).Trim() }
    }
    if ($value) {
        if ($value -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw "The recorded SID for $name is malformed; refusing." }
        $recorded[$name] = $value
    }
}
$targets = @()
foreach ($name in $Accounts) {
    $user = Get-LocalUser -Name $name -ErrorAction SilentlyContinue
    if (-not $user) { Write-Step "Account $name not present."; continue }
    if (-not $recorded.ContainsKey($name)) { throw "No recorded SID for $name; refusing to remove an unverified account." }
    if ($user.SID.Value -ne $recorded[$name]) { throw "Account $name SID does not match the legacy record; refusing." }
    if ("$($user.PrincipalSource)" -ne 'Local' -or $user.SID.AccountDomainSid -ne $machineDomain) { throw "Account $name is not a local account of this machine; refusing." }
    try { $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Where-Object { $_.SID -eq $user.SID }) }
    catch { throw "Cannot verify the Administrators group membership of $name; refusing: $($_.Exception.Message)" }
    if ($admins.Count -gt 0) { throw "Account $name is an administrator; refusing automatic removal." }
    $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$($user.SID.Value)'" -ErrorAction SilentlyContinue
    if ($profile) {
        $profiles = Get-FullPath ([Environment]::ExpandEnvironmentVariables((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList').ProfilesDirectory))
        $local = Get-FullPath $profile.LocalPath
        if (-not (Test-SamePath ([IO.Path]::GetDirectoryName($local)) $profiles) -or
            [IO.Path]::GetFileName($local) -notmatch ('^' + [regex]::Escape($name) + '(\.[A-Za-z0-9_-]+)?$')) {
            throw "Profile $local for $name is not $profiles\$name; refusing."
        }
        if ($profile.Special) { throw "Profile $local is a special profile; refusing." }
        if ((Test-Path -LiteralPath $local) -and (Test-ReparsePoint $local)) { throw "Profile $local is a reparse point; refusing." }
    }
    $targets += [pscustomobject]@{ Name = $name; Sid = $user.SID.Value; Profile = $profile }
    Write-Step ("Account {0} {1}; profile {2}" -f $name, $user.SID.Value, $(if ($profile) { $profile.LocalPath } else { 'none' }))
}
$sids = @($recorded.Values)

# Data-directory argument for the legacy cluster, at either directory name.
function Test-LegacyDataArgument([string]$CommandLine) {
    if (-not $CommandLine) { return $false }
    foreach ($base in $root, $staging) {
        if ($CommandLine -match ('(?i)(^|\s)-D\s*"?' + [regex]::Escape("$base\pgdata") + '\\?"?(\s|$)')) { return $true }
    }
    $false
}
function Test-LegacyProgram([string]$Path) { (Test-Under $Path $root) -or (Test-Under $Path $staging) }

function Find-Tasks {
    @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $task = $_
        ($sids -contains (Resolve-Sid $task.Principal.UserId)) -or
        @($task.Actions | Where-Object {
            $action = $_
            $execute = if ($action.PSObject.Properties['Execute']) { [Environment]::ExpandEnvironmentVariables("$($action.Execute)") } else { $null }
            $workdir = if ($action.PSObject.Properties['WorkingDirectory']) { [Environment]::ExpandEnvironmentVariables("$($action.WorkingDirectory)") } else { $null }
            (Test-LegacyProgram $execute) -or (Test-LegacyProgram $workdir)
        }).Count -gt 0
    })
}
function Find-Services {
    @(Get-CimInstance Win32_Service | Where-Object {
        ($sids -contains (Resolve-Sid "$($_.StartName)")) -or
        (Test-LegacyProgram (Get-CommandProgram "$($_.PathName)")) -or (Test-LegacyDataArgument "$($_.PathName)")
    })
}
# Never this script's process or any of its ancestors.
$protected = @{}
$cursor = $PID
while ($cursor -and -not $protected.ContainsKey([int]$cursor)) {
    $protected[[int]$cursor] = $true
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$cursor" -ErrorAction SilentlyContinue
    $cursor = if ($parent) { $parent.ParentProcessId } else { $null }
}
function Find-Processes {
    @(Get-CimInstance Win32_Process | Where-Object {
        $process = $_
        if ($protected.ContainsKey([int]$process.ProcessId)) { return $false }
        if (Test-LegacyProgram "$($process.ExecutablePath)") { return $true }
        if ($process.Name -in 'postgres.exe', 'pg_ctl.exe' -and (Test-LegacyDataArgument "$($process.CommandLine)")) { return $true }
        if ($sids.Count -gt 0) {
            $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
            if ($owner -and $owner.ReturnValue -eq 0 -and $sids -contains $owner.Sid) { return $true }
        }
        $false
    })
}
$tasks = Find-Tasks
$tasks | ForEach-Object { Write-Step "Scheduled task $($_.TaskPath)$($_.TaskName) ($($_.Principal.UserId))" }
$services = Find-Services
$services | ForEach-Object { Write-Step "Service $($_.Name) ($($_.State), $($_.StartName))" }
$processes = Find-Processes
$processes | ForEach-Object { Write-Step "Process $($_.ProcessId) $($_.Name)" }

$thumbprint = $null
if ($stamp) { $thumbprint = $stamp.thumbprint }
elseif ($dir -and (Test-Path -LiteralPath (Join-Path $dir 'ingress\browser.crt') -PathType Leaf)) {
    $thumbprint = (New-Object Security.Cryptography.X509Certificates.X509Certificate2((Join-Path $dir 'ingress\browser.crt'))).Thumbprint
}
function Find-Certificates {
    if (-not $thumbprint) { return @() }
    @(foreach ($store in 'Cert:\CurrentUser\Root', 'Cert:\LocalMachine\Root') {
        Get-ChildItem $store | Where-Object Thumbprint -eq $thumbprint |
            ForEach-Object { [pscustomobject]@{ Path = "$store\$($_.Thumbprint)"; Subject = $_.Subject } }
    })
}
$certificates = Find-Certificates
$certificates | ForEach-Object { Write-Step "Trusted legacy certificate $($_.Subject) at $($_.Path)" }

$pgdata = if ($dir) { Join-Path $dir 'pgdata' } else { $null }
$postgresRunning = @($processes | Where-Object { $_.Name -eq 'postgres.exe' }).Count -gt 0
if ($pgdata -and (Test-Path -LiteralPath $pgdata)) {
    Write-Step ("Legacy PostgreSQL data directory {0}: server {1}" -f $pgdata, $(if ($postgresRunning) { 'running' } else { 'not running' }))
}
$sharedPostgres = Get-SharedPostgres
$worktrees = Get-WorktreeCount
Write-Step "Preserved: shared PostgreSQL services [$($sharedPostgres -join ', ')], $worktrees Git worktrees, Docker resources, DeyPay local CA."

if (-not $Execute) {
    Write-Step 'No changes made. To remove the items above, re-run with -Execute from a PowerShell started with "Run as administrator" by this same Windows user.'
    return
}
if (-not (Test-Elevated)) {
    throw 'No changes made: -Execute must run in a PowerShell that this same Windows user started with "Run as administrator". This script never requests elevation itself.'
}

# ---- Removal, in dependency order; stops at the first failure ---------------------
$done = New-Object System.Collections.Generic.List[string]
function Invoke-Step([string]$Description, [scriptblock]$Action) {
    try { & $Action }
    catch {
        Write-Host "[$mode] FAILED: $Description"
        Write-Host "[$mode]   $($_.Exception.Message)"
        if ($done.Count -gt 0) {
            Write-Host "[$mode] Completed before the failure:"
            $done | ForEach-Object { Write-Host "[$mode]   - $_" }
        } else {
            Write-Host "[$mode] No changes were made."
        }
        Write-Host "[$mode] Nothing further was attempted. Resolve the cause and re-run; completed steps are skipped."
        exit 1
    }
    $done.Add($Description)
    Write-Step "Done: $Description"
}

foreach ($task in $tasks) {
    Invoke-Step "Remove scheduled task $($task.TaskPath)$($task.TaskName)" {
        Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false
        if (Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue) { throw 'The task still exists.' }
    }
}
foreach ($service in $services) {
    Invoke-Step "Stop and delete service $($service.Name)" {
        if ((Get-Service -Name $service.Name).Status -ne 'Stopped') {
            Stop-Service -Name $service.Name -Force
            (Get-Service -Name $service.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
        }
        Invoke-Native "sc.exe delete $($service.Name)" { sc.exe delete $service.Name } | Out-Null
    }
}
if ($pgdata -and (Test-Path -LiteralPath $pgdata)) {
    Invoke-Step "Stop the legacy PostgreSQL server and verify it is stopped" {
        $running = @(Find-Processes | Where-Object { $_.Name -eq 'postgres.exe' })
        if ($running.Count -gt 0) {
            $version = (Get-Content -LiteralPath (Join-Path $pgdata 'PG_VERSION') -Raw).Trim()
            if ($version -notmatch '^\d+$') { throw 'PG_VERSION is malformed.' }
            $pgCtl = Join-Path $env:ProgramFiles "PostgreSQL\$version\bin\pg_ctl.exe"
            if (-not (Test-Path -LiteralPath $pgCtl -PathType Leaf)) { throw "$pgCtl is required to stop the legacy server cleanly." }
            Invoke-Native 'pg_ctl stop' { & $pgCtl stop -D $pgdata -m fast -w -t 60 } | Out-Null
        }
        if (@(Find-Processes | Where-Object { $_.Name -eq 'postgres.exe' }).Count -gt 0) { throw 'A PostgreSQL server for the legacy data directory is still running.' }
        $pidFile = Join-Path $pgdata 'postmaster.pid'
        if (Test-Path -LiteralPath $pidFile) {
            $postmaster = (Get-Content -LiteralPath $pidFile -TotalCount 1).Trim()
            if ($postmaster -match '^\d+$' -and (Get-Process -Id ([int]$postmaster) -ErrorAction SilentlyContinue | Where-Object ProcessName -eq 'postgres')) {
                throw "PostgreSQL process $postmaster from postmaster.pid is still running."
            }
        }
    }
}
foreach ($process in @(Find-Processes)) {
    Invoke-Step "Stop process $($process.ProcessId) $($process.Name)" {
        if ($protected.ContainsKey([int]$process.ProcessId)) { throw 'Refusing to stop this script or its parent.' }
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $process.ProcessId -Timeout 30 -ErrorAction SilentlyContinue
        if (Get-Process -Id $process.ProcessId -ErrorAction SilentlyContinue) { throw 'The process is still running.' }
    }
}
if ($dir -eq $root) {
    Invoke-Step "Record the verified identities and stage $root for removal" {
        $record = [ordered]@{ root = $root; accounts = $recorded; thumbprint = $thumbprint; staged_utc = [DateTime]::UtcNow.ToString('o') }
        $record | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root $StampName) -Encoding UTF8
        Rename-Item -LiteralPath $root -NewName (Split-Path -Leaf $staging)
        if ((Test-Path -LiteralPath $root) -or -not (Test-Path -LiteralPath $staging)) { throw 'The legacy directory was not staged.' }
    }
    $dir = $staging
}
foreach ($target in $targets) {
    if ($target.Profile) {
        Invoke-Step "Remove profile $($target.Profile.LocalPath)" {
            $current = Get-CimInstance Win32_UserProfile -Filter "SID='$($target.Sid)'" -ErrorAction SilentlyContinue
            if ($current) {
                if ($current.Loaded) { throw 'The profile is loaded; sign the account out or restart, then re-run.' }
                $current | Remove-CimInstance
            }
            if (Get-CimInstance Win32_UserProfile -Filter "SID='$($target.Sid)'" -ErrorAction SilentlyContinue) { throw 'The profile still exists.' }
        }
    }
    Invoke-Step "Remove account $($target.Name) ($($target.Sid))" {
        Remove-LocalUser -SID $target.Sid
        if (Get-LocalUser -SID $target.Sid -ErrorAction SilentlyContinue) { throw 'The account still exists.' }
    }
}
foreach ($certificate in $certificates) {
    Invoke-Step "Remove trust for $($certificate.Subject) from $($certificate.Path)" {
        Remove-Item -LiteralPath $certificate.Path
        if (Test-Path -LiteralPath $certificate.Path) { throw 'The certificate is still trusted (removal declined?).' }
    }
}
if ($dir) {
    Invoke-Step "Reclaim directories readable only by the legacy identities" {
        for ($round = 0; $round -lt 64; $round++) {
            $scan = Get-TreeHazards $dir
            if ($scan.Links.Count -gt 0) { throw "Reparse points appeared inside ${dir}: $($scan.Links -join ', ')" }
            if ($scan.Unreadable.Count -eq 0) { return }
            foreach ($locked in $scan.Unreadable) {
                Invoke-Native "takeown $locked" { takeown.exe /F $locked /A /D Y } | Out-Null
                Invoke-Native "icacls $locked" { icacls.exe $locked /grant "*$($me.User.Value):(OI)(CI)F" /L /C /Q } | Out-Null
            }
        }
        throw 'Some directories remain unreadable after reclaiming ownership.'
    }
    Invoke-Step "Delete $dir" {
        $stampPath = Join-Path $dir $StampName
        Get-ChildItem -LiteralPath $dir -Force | Where-Object { $_.Name -ne $StampName } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
        if (Test-Path -LiteralPath $stampPath) { Remove-Item -LiteralPath $stampPath -Force }
        Remove-Item -LiteralPath $dir -Force
        if (Test-Path -LiteralPath $dir) { throw "$dir still exists." }
    }
}

# ---- Verification: any difference fails the run ----------------------------------
$problems = @()
foreach ($name in $Accounts) {
    if ($recorded.ContainsKey($name) -and (Get-LocalUser -SID $recorded[$name] -ErrorAction SilentlyContinue)) { $problems += "account $name remains" }
    if ($recorded.ContainsKey($name) -and (Get-CimInstance Win32_UserProfile -Filter "SID='$($recorded[$name])'" -ErrorAction SilentlyContinue)) { $problems += "profile of $name remains" }
}
foreach ($path in $root, $staging) { if (Test-Path -LiteralPath $path) { $problems += "$path remains" } }
if (@(Find-Tasks).Count -gt 0) { $problems += 'legacy scheduled tasks remain' }
if (@(Find-Services).Count -gt 0) { $problems += 'legacy services remain' }
if (@(Find-Processes).Count -gt 0) { $problems += 'legacy processes remain' }
if (@(Find-Certificates).Count -gt 0) { $problems += 'the legacy certificate is still trusted' }
if (((Get-SharedPostgres) -join ',') -ne ($sharedPostgres -join ',')) { $problems += 'shared PostgreSQL service state changed' }
if ((Get-WorktreeCount) -ne $worktrees) { $problems += 'Git worktree count changed' }
if ($problems.Count -gt 0) {
    Write-Host "[$mode] VERIFICATION FAILED: $($problems -join '; ')"
    Write-Host "[$mode] Completed steps: $($done -join '; ')"
    exit 1
}
Write-Step 'Legacy native deployment removed and verified; shared PostgreSQL, Git worktrees and Docker were preserved.'
