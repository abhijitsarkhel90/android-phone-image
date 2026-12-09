#Requires -Version 5.1
<#
  PhoneImage - back up an Android phone to your PC and restore it to another
  Android phone, over ADB, without root.

  Copies: user-installed apps (all APK parts) and any files/folders you pick
  from internal storage. Can also save a settings snapshot for reference (off by default).
  Cannot copy (Android blocks it without root): private app data such as
  logins, in-app chats, game saves. Use Google's "Copy apps & data" and each
  app's own backup (e.g. WhatsApp) for those.

  Start with Start-PhoneImage.bat (double-click).
#>

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ------------------------------------------------------------------ state
$script:Adb           = $null
$script:Serial        = $null
$script:Devices       = @()
$script:DevInfo       = $null
$script:Busy          = $false
$script:Cancel        = $false
$script:LogFile       = $null
$script:SuppressCheck = $false
$script:BackupApps    = @()
$script:RestoreApps   = @()
$script:DuSizes       = @{}
$script:DuJob         = $null
$script:DuRunning     = $false
$script:LocalSizes    = @{}
$script:RestoreRoot   = $null
$script:Manifest      = $null
$script:DestEdited    = $false

$DefaultFolders = @('DCIM', 'Pictures', 'Movies', 'Music', 'Documents', 'Download', 'Recordings', 'Android/media')
$BlockedFolders = @('Android/data', 'Android/obb')
$BackupBase = Join-Path $env:USERPROFILE 'PhoneBackups'
$PlatformToolsUrl ='https://developer.android.com/tools/releases/platform-tools'

# ------------------------------------------------------------------ helpers
function Format-Size([double]$b) {
    if ($b -lt 0) { return '?' }
    $u = 'B', 'KB', 'MB', 'GB', 'TB'; $i = 0
    while ($b -ge 1024 -and $i -lt 4) { $b /= 1024; $i++ }
    if ($i -eq 0) { return ('{0} B' -f [int64]$b) }
    '{0:N1} {1}' -f $b, $u[$i]
}

# Quote for the phone's shell (sh): wrap in single quotes.
function Quote-Sh([string]$s) { "'" + $s.Replace("'", "'\''") + "'" }

# Quote one argument for a Windows command line.
function Quote-Arg([string]$s) {
    if ($s -eq '') { return '""' }
    if ($s -notmatch '[\s"]') { return $s }
    $t = [regex]::Replace($s, '(\\*)"', [System.Text.RegularExpressions.MatchEvaluator] { param($m) ($m.Groups[1].Value * 2) + '\"' })
    $t = [regex]::Replace($t, '(\\+)$', [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Groups[1].Value * 2 })
    '"' + $t + '"'
}

function Split-Lines([string]$s) {
    if (-not $s) { return @() }
    @($s -split "`r?`n" | Where-Object { $_ -ne '' })
}

function Get-SafeName([string]$s) { ($s -replace '[^\w\-]', '') }

function Write-Log([string]$msg) {
    $line = '{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg
    $txtLog.AppendText($line + [Environment]::NewLine)
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch {}
    }
}

function Show-Info([string]$msg)  { [void][System.Windows.Forms.MessageBox]::Show($form, $msg, 'PhoneImage', 'OK', 'Information') }
function Show-Warn([string]$msg)  { [void][System.Windows.Forms.MessageBox]::Show($form, $msg, 'PhoneImage', 'OK', 'Warning') }
function Confirm-Box([string]$msg) {
    ([System.Windows.Forms.MessageBox]::Show($form, $msg, 'PhoneImage', 'YesNo', 'Question')) -eq 'Yes'
}

# ------------------------------------------------------------------ adb process handling
# adb runs as a child process; we pump the UI while waiting so the window stays responsive.
function Start-AdbProc([string[]]$AdbArgs, [switch]$NoSerial) {
    $all = @()
    if ($script:Serial -and -not $NoSerial) { $all += '-s'; $all += $script:Serial }
    $all += $AdbArgs
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Adb
    $psi.Arguments = (($all | ForEach-Object { Quote-Arg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    [pscustomobject]@{ Proc = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}

function Test-AdbDone($h) { $h.Proc.HasExited -and $h.Out.IsCompleted -and $h.Err.IsCompleted }

function Complete-AdbProc($h) {
    $h.Proc.WaitForExit()
    [pscustomobject]@{ Code = $h.Proc.ExitCode; Out = $h.Out.Result; Err = $h.Err.Result }
}

function Invoke-Adb([string[]]$AdbArgs, [switch]$NoSerial, [switch]$NoCancel) {
    $h = Start-AdbProc $AdbArgs -NoSerial:$NoSerial
    while (-not (Test-AdbDone $h)) {
        [System.Windows.Forms.Application]::DoEvents()
        if ($script:Cancel -and -not $NoCancel -and -not $h.Proc.HasExited) { try { $h.Proc.Kill() } catch {} }
        Start-Sleep -Milliseconds 25
    }
    Complete-AdbProc $h
}

function Invoke-AdbShell([string]$cmd) { (Invoke-Adb @('shell', $cmd) -NoCancel).Out }

function Find-Adb {
    $c = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cands = @(
        (Join-Path $PSScriptRoot 'platform-tools\adb.exe'),
        (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'),
        'C:\platform-tools\adb.exe'
    )
    $wg = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path -LiteralPath $wg) {
        $cands += Get-ChildItem -LiteralPath $wg -Filter adb.exe -Recurse -Depth 3 -ErrorAction SilentlyContinue |
                  Select-Object -First 1 -ExpandProperty FullName
    }
    foreach ($x in $cands) { if ($x -and (Test-Path -LiteralPath $x)) { return $x } }
    $null
}

# ------------------------------------------------------------------ device
function Update-AdbStatus {
    $script:Adb = Find-Adb
    if ($script:Adb) {
        $lblAdb.Text = 'ADB: found'
        Write-Log "Using ADB: $script:Adb"
        $lblAdb.ForeColor = [System.Drawing.Color]::DarkGreen
        $btnGetAdb.Visible = $false
        Update-Devices
    } else {
        $lblAdb.Text = 'ADB: NOT FOUND - click "How to get ADB", install it, then "Re-check".'
        $lblAdb.ForeColor = [System.Drawing.Color]::DarkRed
        $btnGetAdb.Visible = $true
        $tabs.SelectedTab = $tabHelp
    }
}

function Update-Devices {
    if (-not $script:Adb) { return }
    $prev = $script:Serial
    $cboDevice.Items.Clear()
    $script:Devices = @()
    $r = Invoke-Adb @('devices', '-l') -NoSerial -NoCancel
    foreach ($l in Split-Lines $r.Out) {
        if ($l -match '^(\S+)\s+(device|unauthorized|offline|recovery|sideload|no permissions)\b(.*)$') {
            $serial = $Matches[1]; $state = $Matches[2]; $rest = $Matches[3]
            $model = ''
            if ($rest -match 'model:(\S+)') { $model = $Matches[1] }
            $script:Devices += [pscustomobject]@{ Serial = $serial; State = $state; Model = $model }
            $label = if ($state -eq 'device') { "$model  [$serial]" } else { "$model  [$serial]  - $state" }
            [void]$cboDevice.Items.Add($label)
        }
    }
    if ($script:Devices.Count -eq 0) {
        $script:Serial = $null
        $lblDevInfo.Text = 'No phone found. Connect it by USB, turn on USB debugging, unlock it and tap "Allow". Then click Refresh.'
        return
    }
    $idx = 0
    for ($i = 0; $i -lt $script:Devices.Count; $i++) { if ($script:Devices[$i].Serial -eq $prev) { $idx = $i } }
    $cboDevice.SelectedIndex = -1
    $cboDevice.SelectedIndex = $idx   # triggers Select-Device
}

function Get-DeviceInfo {
    $keys = 'ro.product.brand ro.product.model ro.product.marketname ro.vendor.oplus.market.name ro.product.vendor.marketname ro.build.version.release ro.build.version.sdk'
    $out = Invoke-AdbShell "for k in $keys; do echo `$k=`$(getprop `$k); done"
    $h = @{}
    foreach ($l in Split-Lines $out) { $kv = $l.Split('=', 2); if ($kv.Count -eq 2) { $h[$kv[0]] = $kv[1].Trim() } }
    $name = @($h['ro.vendor.oplus.market.name'], $h['ro.product.marketname'], $h['ro.product.vendor.marketname'], $h['ro.product.model']) |
            Where-Object { $_ } | Select-Object -First 1
    if ($name -and $h['ro.product.brand'] -and $name -notmatch [regex]::Escape($h['ro.product.brand'])) {
        $name = (Get-Culture).TextInfo.ToTitleCase($h['ro.product.brand']) + ' ' + $name
    }
    [pscustomobject]@{
        Brand = $h['ro.product.brand']; Model = $h['ro.product.model']; Name = $name
        Android = $h['ro.build.version.release']; Sdk = $h['ro.build.version.sdk']; Serial = $script:Serial
    }
}

function Select-Device {
    if ($script:Busy) { return }
    $idx = $cboDevice.SelectedIndex
    if ($idx -lt 0) { return }
    $d = $script:Devices[$idx]
    $script:Serial = $d.Serial
    Stop-DuScan
    $tvBackup.Nodes.Clear(); $script:BackupApps = @(); Show-AppList $lvBackup $script:BackupApps ''
    if ($d.State -ne 'device') {
        $script:DevInfo = $null
        $lblDevInfo.Text = "This phone is '$($d.State)'. Unlock it and tap 'Allow USB debugging' on its screen, then click Refresh."
        return
    }
    $lblDevInfo.Text = 'Reading phone...'
    $script:DevInfo = Get-DeviceInfo
    $lblDevInfo.Text = "Selected: $($script:DevInfo.Name)  (Android $($script:DevInfo.Android)).   Backup copies FROM this phone.  Restore copies TO this phone."
    if (-not $script:DestEdited) {
        # Local folder on purpose: Documents is often synced to OneDrive.
        $txtDest.Text = Join-Path $BackupBase ('{0}_{1}' -f (Get-SafeName $script:DevInfo.Name), (Get-Date -Format 'yyyyMMdd_HHmm'))
        $script:DestEdited = $false
    }
    Initialize-DeviceTree
    Get-DeviceApps
    Update-RestoreAppStatus
}

# ------------------------------------------------------------------ tree (shared by both tabs)
# Node.Tag: Name, Path (relative, '/' separated), IsDir, Size, Kind (device|local),
#           Loaded, Partial, Disabled, HasDisabled
function New-TreeNode([string]$name, [string]$path, [bool]$isDir, [int64]$size, [string]$kind, [bool]$disabled) {
    $n = New-Object System.Windows.Forms.TreeNode
    $n.Tag = [pscustomobject]@{
        Name = $name; Path = $path; IsDir = $isDir; Size = $size; Kind = $kind
        Loaded = (-not $isDir); Partial = $false; Disabled = $disabled; HasDisabled = $false
    }
    if ($isDir -and -not $disabled) { [void]$n.Nodes.Add((New-Object System.Windows.Forms.TreeNode 'loading...')) }
    if ($disabled) { $n.ForeColor = [System.Drawing.Color]::Gray }
    Set-NodeText $n
    $n
}

function Get-TagSize($t) {
    if ($t.Size -ge 0) { return $t.Size }
    if ($t.Kind -eq 'device' -and $script:DuSizes.ContainsKey($t.Path)) { return $script:DuSizes[$t.Path] }
    -1
}

function Set-NodeText($n) {
    $t = $n.Tag
    $s = Get-TagSize $t
    if ($t.Disabled)        { $sz = 'needs root - skipped' }
    elseif ($s -ge 0)       { $sz = Format-Size $s }
    elseif ($t.Kind -eq 'device' -and $script:DuRunning) { $sz = 'calculating...' }
    else                    { $sz = '?' }
    $txt = '{0}   ({1})' -f $t.Name, $sz
    if ($t.Partial) { $txt += '   [partly selected]' }
    if ($n.Text -ne $txt) { $n.Text = $txt }
    if (-not $t.Disabled) {
        $n.ForeColor = if ($t.Partial) { [System.Drawing.Color]::DarkBlue } else { [System.Drawing.SystemColors]::WindowText }
    }
}

function Update-AllNodeText($nodes) {
    foreach ($n in $nodes) { if ($n.Tag) { Set-NodeText $n; if ($n.Tag.Loaded) { Update-AllNodeText $n.Nodes } } }
}

function Get-DeviceChildren([string]$rel) {
    $dir = if ($rel) { "/sdcard/$rel" } else { '/sdcard' }
    $cmd = 'cd ' + (Quote-Sh $dir) + ' && stat -c ''%F|%s|%n'' * .[!.]* 2>/dev/null'
    $items = foreach ($l in Split-Lines (Invoke-AdbShell $cmd)) {
        $parts = $l.Split('|', 3)
        if ($parts.Count -lt 3) { continue }
        $isDir = ($parts[0] -eq 'directory')
        if (-not $isDir -and $parts[0] -notlike '*regular*') { continue }   # skip symlinks, sockets...
        [pscustomobject]@{ Name = $parts[2]; IsDir = $isDir; Size = [int64]$parts[1] }
    }
    @($items | Sort-Object @{ e = { -not $_.IsDir } }, Name)
}

function Get-LocalChildren([string]$rel) {
    $base = Join-Path $script:RestoreRoot 'storage'
    $dir = if ($rel) { Join-Path $base ($rel -replace '/', '\') } else { $base }
    $items = foreach ($c in Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue) {
        $p = if ($rel) { "$rel/$($c.Name)" } else { $c.Name }
        $size = if ($c.PSIsContainer) { [int64]$script:LocalSizes[$p] } else { [int64]$c.Length }
        [pscustomobject]@{ Name = $c.Name; IsDir = [bool]$c.PSIsContainer; Size = $size }
    }
    @($items | Sort-Object @{ e = { -not $_.IsDir } }, Name)
}

function Expand-NodeChildren($n) {
    $t = $n.Tag
    if (-not $t -or $t.Loaded) { return }
    $kids = if ($t.Kind -eq 'device') { Get-DeviceChildren $t.Path } else { Get-LocalChildren $t.Path }
    $n.TreeView.BeginUpdate()
    $old = $script:SuppressCheck; $script:SuppressCheck = $true
    $n.Nodes.Clear()
    foreach ($k in $kids) {
        $p = if ($t.Path) { "$($t.Path)/$($k.Name)" } else { $k.Name }
        $dis = ($t.Kind -eq 'device' -and $BlockedFolders -contains $p)
        if ($dis) { $t.HasDisabled = $true }
        $size = if ($t.Kind -eq 'device' -and $k.IsDir) { -1 } else { $k.Size }
        $c = New-TreeNode $k.Name $p $k.IsDir $size $t.Kind $dis
        if (-not $dis) { $c.Checked = ($n.Checked -and -not $t.Partial) }
        [void]$n.Nodes.Add($c)
    }
    $t.Loaded = $true
    $script:SuppressCheck = $old
    $n.TreeView.EndUpdate()
}

function Set-Descendants($n, [bool]$state) {
    foreach ($c in $n.Nodes) {
        if (-not $c.Tag -or $c.Tag.Disabled) { continue }
        $c.Checked = $state; $c.Tag.Partial = $false; Set-NodeText $c
        Set-Descendants $c $state
    }
}

function Update-Ancestors($n) {
    $p = $n.Parent
    while ($p) {
        $kids = @($p.Nodes | Where-Object { $_.Tag -and -not $_.Tag.Disabled })
        $on   = @($kids | Where-Object { $_.Checked }).Count
        $part = @($kids | Where-Object { $_.Tag.Partial }).Count
        if ($on -eq 0)                                   { $p.Checked = $false; $p.Tag.Partial = $false }
        elseif ($on -eq $kids.Count -and $part -eq 0)    { $p.Checked = $true;  $p.Tag.Partial = $false }
        else                                             { $p.Checked = $true;  $p.Tag.Partial = $true }
        Set-NodeText $p
        $p = $p.Parent
    }
}

function Set-NodeCheck($n, [bool]$state) {
    $old = $script:SuppressCheck; $script:SuppressCheck = $true
    try {
        $n.Checked = $state; $n.Tag.Partial = $false; Set-NodeText $n
        Set-Descendants $n $state
        Update-Ancestors $n
    } finally { $script:SuppressCheck = $old }
}

function Find-NodeByPath($nodes, [string]$path) {
    $cur = $nodes; $found = $null
    foreach ($seg in $path.Split('/')) {
        $found = $null
        foreach ($x in $cur) { if ($x.Tag -and $x.Tag.Name -eq $seg) { $found = $x; break } }
        if (-not $found) { return $null }
        Expand-NodeChildren $found
        $cur = $found.Nodes
    }
    $found
}

# Returns the Tags of the smallest set of nodes that cover the selection.
function Get-SelectedRoots($nodes) {
    foreach ($n in $nodes) {
        $t = $n.Tag
        if (-not $t -or $t.Disabled -or -not $n.Checked) { continue }
        if ($t.Partial -or $t.HasDisabled) { Get-SelectedRoots $n.Nodes } else { $t }
    }
}

function Add-TreeHandlers($tv) {
    $tv.Add_BeforeExpand({
        param($s, $e)
        if ($e.Node.Tag -and -not $e.Node.Tag.Loaded) {
            $form.Cursor = 'WaitCursor'
            Expand-NodeChildren $e.Node
            $form.Cursor = 'Default'
        }
    })
    $tv.Add_BeforeCheck({
        param($s, $e)
        if (-not $script:SuppressCheck -and (-not $e.Node.Tag -or $e.Node.Tag.Disabled -or $script:Busy)) { $e.Cancel = $true }
    })
    $tv.Add_AfterCheck({
        param($s, $e)
        if ($script:SuppressCheck) { return }
        Set-NodeCheck $e.Node $e.Node.Checked
        Update-Estimates
    })
}

# ------------------------------------------------------------------ folder sizes (background)
function Start-DuScan {
    Stop-DuScan
    $script:DuSizes = @{}
    $script:DuRunning = $true
    $script:DuJob = Start-AdbProc @('shell', 'cd /sdcard && du -k . 2>/dev/null')
    $duTimer.Start()
}

function Stop-DuScan {
    $duTimer.Stop()
    if ($script:DuJob -and -not $script:DuJob.Proc.HasExited) { try { $script:DuJob.Proc.Kill() } catch {} }
    $script:DuJob = $null
    $script:DuRunning = $false
}

function Complete-DuScan {
    if (-not $script:DuJob -or -not (Test-AdbDone $script:DuJob)) { return }
    $duTimer.Stop()
    $r = Complete-AdbProc $script:DuJob
    $script:DuJob = $null
    foreach ($l in Split-Lines $r.Out) {
        if ($l -match '^(\d+)\s+\./(.+)$') { $script:DuSizes[$Matches[2]] = [int64]$Matches[1] * 1024 }
    }
    $script:DuRunning = $false
    $tvBackup.BeginUpdate(); Update-AllNodeText $tvBackup.Nodes; $tvBackup.EndUpdate()
    Update-Estimates
}

function Initialize-DeviceTree {
    $tvBackup.Nodes.Clear()
    $script:DuRunning = $true
    $tvBackup.BeginUpdate()
    $script:SuppressCheck = $true
    foreach ($k in Get-DeviceChildren '') {
        $size = if ($k.IsDir) { -1 } else { $k.Size }
        [void]$tvBackup.Nodes.Add((New-TreeNode $k.Name $k.Name $k.IsDir $size 'device' $false))
    }
    $script:SuppressCheck = $false
    foreach ($f in $DefaultFolders) {
        $node = Find-NodeByPath $tvBackup.Nodes $f
        if ($node) { Set-NodeCheck $node $true }
    }
    $tvBackup.EndUpdate()
    Start-DuScan
    Update-Estimates
}

# ------------------------------------------------------------------ app lists
function Show-AppList($lv, $data, [string]$filter) {
    $old = $script:SuppressCheck; $script:SuppressCheck = $true
    $lv.BeginUpdate()
    $lv.Items.Clear()
    foreach ($a in $data) {
        if ($filter -and $a.Package.IndexOf($filter, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $it = New-Object System.Windows.Forms.ListViewItem($a.Package)
        [void]$it.SubItems.Add((Format-Size $a.Size))
        [void]$it.SubItems.Add([string]$a.Status)
        $it.Tag = $a
        $it.Checked = $a.Selected
        [void]$lv.Items.Add($it)
    }
    $lv.EndUpdate()
    $script:SuppressCheck = $old
}

function Get-DeviceApps {
    $lblAppCount.Text = 'Reading installed apps...'
    $cmd = 'for p in $(cmd package list packages -3 | cut -d: -f2); do s=0; for a in $(cmd package path $p | cut -d: -f2); do s=$((s + $(stat -c %s $a))); done; echo $p''|''$s; done'
    $out = Invoke-AdbShell $cmd
    $list = foreach ($l in Split-Lines $out) {
        $kv = $l.Split('|')
        if ($kv.Count -eq 2 -and $kv[0]) {
            [pscustomobject]@{ Package = $kv[0].Trim(); Size = [int64]("0" + $kv[1].Trim()); Selected = $true; Status = '' }
        }
    }
    $script:BackupApps = @($list | Sort-Object Package)
    Show-AppList $lvBackup $script:BackupApps $txtSearchB.Text
    $lblAppCount.Text = "$($script:BackupApps.Count) user-installed apps"
    Update-Estimates
}

function Update-RestoreAppStatus {
    if (-not $script:RestoreApps.Count) { return }
    $installed = @{}
    if ($script:DevInfo) {
        foreach ($l in Split-Lines (Invoke-AdbShell 'cmd package list packages')) {
            if ($l -like 'package:*') { $installed[$l.Substring(8).Trim()] = $true }
        }
    }
    foreach ($a in $script:RestoreApps) {
        if (-not $script:DevInfo) { $a.Status = '' }
        elseif ($installed.ContainsKey($a.Package)) { $a.Status = 'already installed'; $a.Selected = $false }
        else { $a.Status = 'not installed'; $a.Selected = $true }
    }
    Show-AppList $lvRestore $script:RestoreApps $txtSearchR.Text
    Update-Estimates
}

# ------------------------------------------------------------------ estimates
function Update-Estimates {
    # backup
    $apps = [int64](($script:BackupApps | Where-Object Selected | Measure-Object Size -Sum).Sum)
    $files = [int64]0; $unknown = $false
    foreach ($t in @(Get-SelectedRoots $tvBackup.Nodes)) {
        $s = Get-TagSize $t
        if ($s -ge 0) { $files += $s } else { $unknown = $true }
    }
    $nApps = @($script:BackupApps | Where-Object Selected).Count
    $txt = "Selected: $nApps apps ($(Format-Size $apps)) + files ($(Format-Size $files)"
    if ($unknown) { $txt += ' + still calculating' }
    $lblEstimate.Text = $txt + ')'
    # restore
    if ($script:RestoreRoot) {
        $rApps = [int64](($script:RestoreApps | Where-Object Selected | Measure-Object Size -Sum).Sum)
        $rFiles = [int64]0
        foreach ($t in @(Get-SelectedRoots $tvRestore.Nodes)) { $rFiles += [math]::Max(0, $t.Size) }
        $nR = @($script:RestoreApps | Where-Object Selected).Count
        $lblRestoreEst.Text = "Selected: $nR apps ($(Format-Size $rApps)) + files ($(Format-Size $rFiles)). Identical files on the phone are skipped."
    }
}

# ------------------------------------------------------------------ busy / progress
function Set-Busy([bool]$b) {
    $script:Busy = $b
    $script:Cancel = $false
    $tabs.Enabled = -not $b
    $cboDevice.Enabled = -not $b
    $btnRefresh.Enabled = -not $b
    $btnRecheck.Enabled = -not $b
    $btnCancel.Enabled = $b
    if (-not $b) { $progress.Value = 0; $lblStatus.Text = 'Ready.' }
}

function Set-Progress([double]$done, [double]$total, [string]$text) {
    $v = if ($total -gt 0) { [int][math]::Min(1000, 1000 * $done / $total) } else { 0 }
    $progress.Value = $v
    $lblStatus.Text = '{0}   {1} / {2}  ({3:N0}%)' -f $text, (Format-Size $done), (Format-Size $total), ($v / 10)
    [System.Windows.Forms.Application]::DoEvents()
}

# Splits a list into chunks by item count and total command-line length.
function Split-Batches($items, [scriptblock]$getText, [int]$maxCount = 40, [int]$maxChars = 20000) {
    $batches = New-Object System.Collections.Generic.List[object]
    $cur = New-Object System.Collections.Generic.List[object]; $len = 0
    foreach ($i in $items) {
        $l = (& $getText $i).Length + 3
        if ($cur.Count -gt 0 -and ($cur.Count -ge $maxCount -or $len + $l -gt $maxChars)) {
            $batches.Add($cur.ToArray()); $cur = New-Object System.Collections.Generic.List[object]; $len = 0
        }
        $cur.Add($i); $len += $l
    }
    if ($cur.Count -gt 0) { $batches.Add($cur.ToArray()) }
    , $batches
}

function Get-RemoteFileList([string]$remotePath) {
    # returns hashtable rel -> size for every file under remotePath (file or folder)
    $h = @{}
    $cmd = 'find ' + (Quote-Sh $remotePath) + ' -type f -exec stat -c ''%s|%n'' {} + 2>/dev/null'
    foreach ($l in Split-Lines (Invoke-AdbShell $cmd)) {
        $kv = $l.Split('|', 2)
        if ($kv.Count -eq 2 -and $kv[1].StartsWith('/sdcard/')) { $h[$kv[1].Substring(8)] = [int64]$kv[0] }
    }
    $h
}

# ------------------------------------------------------------------ BACKUP
function Start-Backup {
    if (-not $script:DevInfo) { Show-Warn 'Select a connected, authorised phone first.'; return }
    $dest = $txtDest.Text.Trim()
    if (-not $dest) { Show-Warn 'Choose where to save the backup.'; return }
    $apps = @($script:BackupApps | Where-Object Selected)
    $roots = @(Get-SelectedRoots $tvBackup.Nodes)
    if ($apps.Count -eq 0 -and $roots.Count -eq 0) { Show-Warn 'Nothing is selected.'; return }

    Set-Busy $true
    try {
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        $script:LogFile = Join-Path $dest 'backup.log'
        Write-Log "=== Backup of $($script:DevInfo.Name) (Android $($script:DevInfo.Android)) to $dest"

        # 1. list every selected file on the phone
        $lblStatus.Text = 'Listing selected files on the phone...'
        $files = New-Object System.Collections.Generic.List[object]
        foreach ($r in $roots) {
            if ($script:Cancel) { break }
            if ($r.IsDir) {
                $list = Get-RemoteFileList "/sdcard/$($r.Path)"
                foreach ($k in $list.Keys) { $files.Add([pscustomobject]@{ Rel = $k; Size = $list[$k] }) }
            } else {
                $files.Add([pscustomobject]@{ Rel = $r.Path; Size = $r.Size })
            }
        }
        if ($script:Cancel) { Write-Log 'Cancelled.'; return }
        $fileBytes = [int64](($files | Measure-Object Size -Sum).Sum)
        $appBytes = [int64](($apps | Measure-Object Size -Sum).Sum)
        $total = $fileBytes + $appBytes
        Write-Log ("Selected: {0} apps ({1}), {2} files ({3})" -f $apps.Count, (Format-Size $appBytes), $files.Count, (Format-Size $fileBytes))

        # 2. free space check
        try {
            $root = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $dest).ProviderPath)
            $free = (New-Object System.IO.DriveInfo($root)).AvailableFreeSpace
            if ($total -gt $free) {
                if (-not (Confirm-Box ("The backup needs about {0} but {1} has only {2} free.`n`nContinue anyway?" -f (Format-Size $total), $root, (Format-Size $free)))) { Write-Log 'Stopped: not enough free space.'; return }
            }
        } catch { Write-Log "Could not check free space: $($_.Exception.Message)" }

        $done = [int64]0
        $manifestApps = @()

        # 3. apps
        $appsDir = Join-Path $dest 'apps'
        foreach ($a in $apps) {
            if ($script:Cancel) { break }
            Set-Progress $done $total "App: $($a.Package)"
            $paths = @(Split-Lines (Invoke-AdbShell "cmd package path $($a.Package)") | Where-Object { $_ -like 'package:*' } | ForEach-Object { $_.Substring(8).Trim() })
            $ok = $paths.Count -gt 0
            $pkgDir = Join-Path $appsDir $a.Package
            New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
            foreach ($apk in $paths) {
                $r = Invoke-Adb @('pull', $apk, $pkgDir)
                if ($r.Code -ne 0) { $ok = $false; Write-Log "  FAILED $($a.Package): $($r.Err.Trim())" }
            }
            $manifestApps += [pscustomobject]@{ package = $a.Package; size = $a.Size; ok = $ok }
            $done += $a.Size
            if ($ok) { Write-Log "App saved: $($a.Package)" }
        }

        # 4. files, batched per folder
        $storage = Join-Path $dest 'storage'
        $failed = 0; $skipped = 0
        $todo = New-Object System.Collections.Generic.List[object]
        foreach ($f in $files) {
            $local = Join-Path $storage ($f.Rel -replace '/', '\')
            $fi = Get-Item -LiteralPath $local -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -eq $f.Size) { $skipped++; $done += $f.Size; continue }   # already saved (re-run)
            $f | Add-Member -NotePropertyName Local -NotePropertyValue $local -Force
            $todo.Add($f)
        }
        if ($skipped) { Write-Log "$skipped files already in the backup folder, skipped." }

        $groups = $todo | Group-Object { Split-Path $_.Local -Parent }
        foreach ($g in $groups) {
            if ($script:Cancel) { break }
            New-Item -ItemType Directory -Force -Path $g.Name | Out-Null
            $batches = Split-Batches $g.Group { param($x) $x.Rel }
            foreach ($b in $batches) {
                if ($script:Cancel) { break }
                Set-Progress $done $total "Copying $(Split-Path $b[0].Rel -Parent)"
                $r = Invoke-Adb (@('pull', '-a') + @($b | ForEach-Object { "/sdcard/$($_.Rel)" }) + @($g.Name))
                if ($r.Code -ne 0 -and -not $script:Cancel) {
                    foreach ($x in $b) {   # retry one by one to find the bad file
                        $r1 = Invoke-Adb @('pull', '-a', "/sdcard/$($x.Rel)", $x.Local)
                        if ($r1.Code -ne 0) { $failed++; Write-Log "  FAILED /sdcard/$($x.Rel): $($r1.Err.Trim())" }
                    }
                }
                $done += [int64](($b | Measure-Object Size -Sum).Sum)
            }
        }

        # 5. settings snapshot + manifest
        if ($chkSettings.Checked -and -not $script:Cancel) {
            $setDir = Join-Path $dest 'settings'
            New-Item -ItemType Directory -Force -Path $setDir | Out-Null
            foreach ($ns in 'system', 'secure', 'global') {
                Invoke-AdbShell "settings list $ns" | Out-File -Encoding utf8 (Join-Path $setDir "$ns.txt")
            }
            Invoke-AdbShell 'getprop' | Out-File -Encoding utf8 (Join-Path $setDir 'getprop.txt')
            Write-Log 'Settings snapshot saved (reference only).'
        }
        $manifest = [ordered]@{
            tool = 'PhoneImage'; created = (Get-Date).ToString('s')
            device = $script:DevInfo
            apps = $manifestApps
            files = $files.Count; fileBytes = $fileBytes; failedFiles = $failed
            complete = (-not $script:Cancel)
        }
        $manifest | ConvertTo-Json -Depth 5 | Out-File -Encoding utf8 (Join-Path $dest 'manifest.json')

        if ($script:Cancel) { Write-Log 'Backup cancelled. Run it again to the same folder to continue where it stopped.'; return }
        $failedApps = @($manifestApps | Where-Object { -not $_.ok }).Count
        Write-Log "=== Backup finished. Apps: $($manifestApps.Count) ($failedApps failed). Files: $($files.Count) ($failed failed)."
        Show-Info ("Backup finished.`n`nApps: {0} ({1} failed)`nFiles: {2} ({3} failed)`n`nSaved to:`n{4}" -f $manifestApps.Count, $failedApps, $files.Count, $failed, $dest)
    } finally {
        $script:LogFile = $null
        Set-Busy $false
    }
}

# ------------------------------------------------------------------ RESTORE
function Import-Backup([string]$folder) {
    if (-not (Test-Path -LiteralPath (Join-Path $folder 'manifest.json'))) {
        if (-not ((Test-Path -LiteralPath (Join-Path $folder 'apps')) -or (Test-Path -LiteralPath (Join-Path $folder 'storage')))) {
            Show-Warn 'That folder is not a PhoneImage backup (no manifest.json, apps or storage folder).'; return
        }
    }
    $form.Cursor = 'WaitCursor'
    $script:RestoreRoot = $folder
    $script:Manifest = $null
    try { $script:Manifest = Get-Content -LiteralPath (Join-Path $folder 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
    $srcName = if ($script:Manifest -and $script:Manifest.device.Name) { $script:Manifest.device.Name } else { 'OldPhone' }
    $txtSuffix.Text = Get-SafeName $srcName
    $lblBackupInfo.Text = if ($script:Manifest) { "Backup of $srcName, made $($script:Manifest.created)" + $(if (-not $script:Manifest.complete) { '  (INCOMPLETE - was cancelled)' } else { '' }) } else { 'Backup loaded (no manifest).' }

    # apps
    $list = foreach ($d in Get-ChildItem -LiteralPath (Join-Path $folder 'apps') -Directory -ErrorAction SilentlyContinue) {
        $apks = @(Get-ChildItem -LiteralPath $d.FullName -Filter *.apk -File)
        if ($apks.Count) {
            [pscustomobject]@{ Package = $d.Name; Size = [int64](($apks | Measure-Object Length -Sum).Sum); Selected = $true; Status = '' }
        }
    }
    $script:RestoreApps = @($list | Sort-Object Package)

    # folder sizes
    $script:LocalSizes = @{}
    $storage = Join-Path $folder 'storage'
    if (Test-Path -LiteralPath $storage) {
        foreach ($f in Get-ChildItem -LiteralPath $storage -Recurse -File -Force -ErrorAction SilentlyContinue) {
            $relDir = $f.DirectoryName.Substring($storage.Length).TrimStart('\') -replace '\\', '/'
            while ($true) {
                $script:LocalSizes[$relDir] = [int64]$script:LocalSizes[$relDir] + $f.Length
                if ($relDir -eq '') { break }
                $i = $relDir.LastIndexOf('/')
                $relDir = if ($i -lt 0) { '' } else { $relDir.Substring(0, $i) }
            }
        }
    }

    # tree: everything ticked by default
    $tvRestore.BeginUpdate()
    $tvRestore.Nodes.Clear()
    $script:SuppressCheck = $true
    if (Test-Path -LiteralPath $storage) {
        foreach ($k in Get-LocalChildren '') {
            $n = New-TreeNode $k.Name $k.Name $k.IsDir $k.Size 'local' $false
            $n.Checked = $true
            [void]$tvRestore.Nodes.Add($n)
        }
    }
    $script:SuppressCheck = $false
    $tvRestore.EndUpdate()

    Show-AppList $lvRestore $script:RestoreApps $txtSearchR.Text
    Update-RestoreAppStatus
    Update-Estimates
    $form.Cursor = 'Default'
}

function Start-Restore {
    if (-not $script:DevInfo) { Show-Warn 'Select the NEW phone (connected and authorised) at the top first.'; return }
    if (-not $script:RestoreRoot) { Show-Warn 'Load a backup folder first.'; return }
    $suffix = Get-SafeName $txtSuffix.Text
    if (-not $suffix) { Show-Warn 'Enter a name suffix for files that clash (e.g. OnePlus15).'; return }
    $apps = @($script:RestoreApps | Where-Object Selected)
    $roots = @(Get-SelectedRoots $tvRestore.Nodes)
    if ($apps.Count -eq 0 -and $roots.Count -eq 0) { Show-Warn 'Nothing is selected.'; return }
    if ($script:Manifest -and $script:Manifest.device.Serial -eq $script:Serial) {
        if (-not (Confirm-Box "The selected phone is the SAME phone this backup came from.`n`nRestore to it anyway?")) { return }
    }

    Set-Busy $true
    try {
        $script:LogFile = Join-Path $script:RestoreRoot ('restore_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        Write-Log "=== Restore to $($script:DevInfo.Name) (Android $($script:DevInfo.Android)) from $script:RestoreRoot"
        $storage = Join-Path $script:RestoreRoot 'storage'

        # 1. plan file copies
        $lblStatus.Text = 'Comparing backup with the phone...'
        $plain = New-Object System.Collections.Generic.List[object]
        $renamed = New-Object System.Collections.Generic.List[object]
        $same = 0
        foreach ($r in $roots) {
            if ($script:Cancel) { break }
            $local = Join-Path $storage ($r.Path -replace '/', '\')
            $remote = Get-RemoteFileList "/sdcard/$($r.Path)"
            $localFiles = if ($r.IsDir) { Get-ChildItem -LiteralPath $local -Recurse -File -Force -ErrorAction SilentlyContinue } else { @(Get-Item -LiteralPath $local) }
            foreach ($f in $localFiles) {
                $rel = $f.FullName.Substring($storage.Length + 1) -replace '\\', '/'
                $item = [pscustomobject]@{ Local = $f.FullName; Rel = $rel; Size = [int64]$f.Length; Target = $rel }
                if (-not $remote.ContainsKey($rel)) { $plain.Add($item); continue }
                if ($remote[$rel] -eq $f.Length) { $same++; continue }
                # name clash with a different file: keep both, add suffix
                $dir = if ($rel.Contains('/')) { $rel.Substring(0, $rel.LastIndexOf('/') + 1) } else { '' }
                $base = [IO.Path]::GetFileNameWithoutExtension($f.Name); $ext = [IO.Path]::GetExtension($f.Name)
                $n = 1; $skip = $false
                while ($true) {
                    $cand = if ($n -eq 1) { "$dir${base}_$suffix$ext" } else { "$dir${base}_${suffix}_$n$ext" }
                    if (-not $remote.ContainsKey($cand)) { break }
                    if ($remote[$cand] -eq $f.Length) { $skip = $true; break }   # renamed copy already there
                    $n++
                }
                if ($skip) { $same++ } else { $item.Target = $cand; $renamed.Add($item) }
            }
        }
        if ($script:Cancel) { Write-Log 'Cancelled.'; return }
        $fileBytes = [int64](($plain | Measure-Object Size -Sum).Sum) + [int64](($renamed | Measure-Object Size -Sum).Sum)
        $appBytes = [int64](($apps | Measure-Object Size -Sum).Sum)
        $total = $fileBytes + $appBytes
        Write-Log ("To copy: {0} new files, {1} renamed (_{2}), {3} identical skipped, {4} apps. Total {5}." -f $plain.Count, $renamed.Count, $suffix, $same, $apps.Count, (Format-Size $total))

        # 2. free space on the phone
        $df = Split-Lines (Invoke-AdbShell 'df -k /sdcard') | Select-Object -Last 1
        $cols = if ($df) { $df -split '\s+' } else { @() }
        if ($cols.Count -ge 4 -and $cols[3] -match '^\d+$') {
            $free = [int64]$cols[3] * 1024
            if ($total -gt $free) {
                if (-not (Confirm-Box ("The restore needs about {0} but the phone has only {1} free.`n`nContinue anyway?" -f (Format-Size $total), (Format-Size $free)))) { Write-Log 'Stopped: not enough space on the phone.'; return }
            }
        }

        $done = [int64]0
        $appOk = 0; $appFail = 0

        # 3. apps
        $usePlay = $rbPlay.Checked
        foreach ($a in $apps) {
            if ($script:Cancel) { break }
            Set-Progress $done $total "App: $($a.Package)"
            if ($usePlay) {
                [void](Invoke-AdbShell ('am start -a android.intent.action.VIEW -d ' + (Quote-Sh "market://details?id=$($a.Package)")))
                $ans = [System.Windows.Forms.MessageBox]::Show($form, "The Play Store page for`n`n$($a.Package)`n`nis open on the phone. Tap Install there, then click OK for the next app (Cancel stops).", 'PhoneImage', 'OKCancel', 'Information')
                if ($ans -ne 'OK') { $script:Cancel = $true; break }
                $appOk++
            } else {
                $apks = @(Get-ChildItem -LiteralPath (Join-Path (Join-Path $script:RestoreRoot 'apps') $a.Package) -Filter *.apk -File | ForEach-Object FullName)
                $r = if ($apks.Count -eq 1) { Invoke-Adb (@('install', '-r') + $apks) } else { Invoke-Adb (@('install-multiple', '-r') + $apks) }
                if ($r.Code -eq 0 -and $r.Out -match 'Success') { $appOk++; Write-Log "Installed: $($a.Package)" }
                else { $appFail++; Write-Log ("  FAILED to install {0}: {1}" -f $a.Package, (($r.Out + ' ' + $r.Err).Trim() -replace '\s+', ' ')) }
            }
            $done += $a.Size
        }

        # 4. create folders on the phone
        $dirs = @($plain | ForEach-Object { if ($_.Target.Contains('/')) { '/sdcard/' + $_.Target.Substring(0, $_.Target.LastIndexOf('/')) } } | Sort-Object -Unique)
        foreach ($b in (Split-Batches $dirs { param($x) $x } 200 3000)) {
            if ($script:Cancel) { break }
            [void](Invoke-AdbShell ('mkdir -p ' + (($b | ForEach-Object { Quote-Sh $_ }) -join ' ')))
        }

        # 5. new files, batched per folder
        $failed = 0
        $groups = $plain | Group-Object { if ($_.Target.Contains('/')) { $_.Target.Substring(0, $_.Target.LastIndexOf('/')) } else { '' } }
        foreach ($g in $groups) {
            if ($script:Cancel) { break }
            $remoteDir = if ($g.Name) { "/sdcard/$($g.Name)/" } else { '/sdcard/' }
            foreach ($b in (Split-Batches $g.Group { param($x) $x.Local })) {
                if ($script:Cancel) { break }
                Set-Progress $done $total "Copying $($g.Name)"
                $r = Invoke-Adb (@('push') + @($b | ForEach-Object { $_.Local }) + @($remoteDir))
                if ($r.Code -ne 0 -and -not $script:Cancel) {
                    foreach ($x in $b) {
                        $r1 = Invoke-Adb @('push', $x.Local, "/sdcard/$($x.Target)")
                        if ($r1.Code -ne 0) { $failed++; Write-Log "  FAILED $($x.Rel): $($r1.Err.Trim())" }
                    }
                }
                $done += [int64](($b | Measure-Object Size -Sum).Sum)
            }
        }

        # 6. clashing files, copied with the suffix
        foreach ($x in $renamed) {
            if ($script:Cancel) { break }
            Set-Progress $done $total "Copying (renamed) $($x.Target)"
            $r = Invoke-Adb @('push', $x.Local, "/sdcard/$($x.Target)")
            if ($r.Code -ne 0) { $failed++; Write-Log "  FAILED $($x.Rel): $($r.Err.Trim())" }
            else { Write-Log "Name clash: $($x.Rel) copied as $($x.Target)" }
            $done += $x.Size
        }

        if ($script:Cancel) { Write-Log 'Restore cancelled. Run it again: files already copied will be skipped.'; return }
        Write-Log "=== Restore finished. Apps: $appOk ok, $appFail failed. Files: $($plain.Count + $renamed.Count - $failed) copied, $same identical skipped, $failed failed."
        Update-RestoreAppStatus
        Show-Info ("Restore finished.`n`nApps: {0} ok, {1} failed`nFiles copied: {2} ({3} renamed with _{4})`nIdentical files skipped: {5}`nFiles failed: {6}`n`nRestart the phone so the Gallery and music apps pick up the restored files.`nDetails are in the log." -f $appOk, $appFail, ($plain.Count + $renamed.Count - $failed), $renamed.Count, $suffix, $same, $failed)
    } finally {
        $script:LogFile = $null
        Set-Busy $false
    }
}

# ================================================================== UI
$font = New-Object System.Drawing.Font('Segoe UI', 9)
$form = New-Object System.Windows.Forms.Form
$form.Text = 'PhoneImage - Android backup & restore (no root)'
$form.Size = New-Object System.Drawing.Size(1150, 820)
$form.MinimumSize = New-Object System.Drawing.Size(900, 650)
$form.StartPosition = 'CenterScreen'
$form.Font = $font

function New-Ctl([string]$type, [hashtable]$props) {
    $c = New-Object "System.Windows.Forms.$type"
    foreach ($k in $props.Keys) { $c.$k = $props[$k] }
    $c
}
function New-Pt($x, $y) { New-Object System.Drawing.Point($x, $y) }
function New-Sz($w, $h) { New-Object System.Drawing.Size($w, $h) }

# ---- top: ADB + device
$pnlTop = New-Ctl Panel @{ Width = 1134; Dock = 'Top'; Height = 72 }
$lblAdb = New-Ctl Label @{ Location = (New-Pt 10 8); AutoSize = $true; Text = 'ADB: checking...' }
$btnRecheck = New-Ctl Button @{ Text = 'Re-check ADB'; Location = (New-Pt 760 3); Size = (New-Sz 110 26) }
$btnGetAdb = New-Ctl Button @{ Text = 'How to get ADB'; Location = (New-Pt 875 3); Size = (New-Sz 120 26); Visible = $false }
$lblPhone = New-Ctl Label @{ Text = 'Phone:'; Location = (New-Pt 10 40); AutoSize = $true }
$cboDevice = New-Ctl ComboBox @{ DropDownStyle = 'DropDownList'; Location = (New-Pt 60 36); Width = 330 }
$btnRefresh = New-Ctl Button @{ Text = 'Refresh'; Location = (New-Pt 395 35); Size = (New-Sz 80 26) }
$lblDevInfo = New-Ctl Label @{ Location = (New-Pt 485 40); AutoSize = $true; Text = '' }
$pnlTop.Controls.AddRange(@($lblAdb, $btnRecheck, $btnGetAdb, $lblPhone, $cboDevice, $btnRefresh, $lblDevInfo))

# ---- bottom: progress + log
$pnlBottom = New-Ctl Panel @{ Width = 1134; Dock = 'Bottom'; Height = 200 }
$txtLog = New-Ctl TextBox @{ Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Dock = 'Fill'; Font = (New-Object System.Drawing.Font('Consolas', 9)); BackColor = [System.Drawing.Color]::White }
$pnlStatus = New-Ctl Panel @{ Width = 1134; Dock = 'Top'; Height = 30 }
$lblStatus = New-Ctl Label @{ Text = 'Ready.'; Location = (New-Pt 10 7); AutoSize = $true }
$btnCancel = New-Ctl Button @{ Text = 'Cancel'; Size = (New-Sz 90 26); Location = (New-Pt 1030 2); Enabled = $false }
$pnlStatus.Controls.AddRange(@($lblStatus, $btnCancel))
$progress = New-Ctl ProgressBar @{ Dock = 'Top'; Height = 18; Maximum = 1000 }
$pnlBottom.Controls.Add($txtLog); $pnlBottom.Controls.Add($pnlStatus); $pnlBottom.Controls.Add($progress)

# ---- tabs
$tabs = New-Ctl TabControl @{ Dock = 'Fill' }
$tabBackup = New-Ctl TabPage @{ Text = '  1. Backup (old phone -> PC)  ' }
$tabRestore = New-Ctl TabPage @{ Text = '  2. Restore (PC -> new phone)  ' }
$tabHelp = New-Ctl TabPage @{ Text = '  Help  ' }
$tabs.TabPages.AddRange(@($tabBackup, $tabRestore, $tabHelp))

function New-AppPanel([string]$title, [bool]$withStatus) {
    $grp = New-Ctl GroupBox @{ Text = $title; Dock = 'Fill' }
    $lv = New-Ctl ListView @{ View = 'Details'; CheckBoxes = $true; FullRowSelect = $true; Dock = 'Fill' }
    [void]$lv.Columns.Add('Package', 280)
    [void]$lv.Columns.Add('Size', 80)
    if ($withStatus) { [void]$lv.Columns.Add('On phone', 110) }
    $bar = New-Ctl Panel @{ Dock = 'Top'; Height = 32 }
    $search = New-Ctl TextBox @{ Location = (New-Pt 5 5); Width = 180 }
    $lblS = New-Ctl Label @{ Text = 'Search'; Location = (New-Pt 190 8); AutoSize = $true; ForeColor = [System.Drawing.Color]::Gray }
    $all = New-Ctl Button @{ Text = 'Select all'; Location = (New-Pt 240 3); Size = (New-Sz 75 25) }
    $none = New-Ctl Button @{ Text = 'Select none'; Location = (New-Pt 318 3); Size = (New-Sz 85 25) }
    $bar.Controls.AddRange(@($search, $lblS, $all, $none))
    $grp.Controls.Add($lv); $grp.Controls.Add($bar)
    [pscustomobject]@{ Group = $grp; List = $lv; Search = $search; All = $all; None = $none }
}

# ---- Backup tab
$pnlB = New-Ctl Panel @{ Width = 1126; Dock = 'Bottom'; Height = 78 }
$lblDest = New-Ctl Label @{ Text = 'Save to:'; Location = (New-Pt 8 12); AutoSize = $true }
$txtDest = New-Ctl TextBox @{ Location = (New-Pt 65 9); Width = 620 }
$btnDest = New-Ctl Button @{ Text = 'Browse...'; Location = (New-Pt 690 7); Size = (New-Sz 80 26) }
$chkSettings = New-Ctl CheckBox @{ Text = 'Also save settings snapshot (reference only; contains device IDs)'; Location = (New-Pt 65 40); AutoSize = $true; Checked = $false }
$lblEstimate = New-Ctl Label @{ Location = (New-Pt 500 42); AutoSize = $true; Text = '' }
$btnBackup = New-Ctl Button @{ Text = 'Start BACKUP'; Location = (New-Pt 785 7); Size = (New-Sz 150 60); Font = (New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)) }
$pnlB.Controls.AddRange(@($lblDest, $txtDest, $btnDest, $chkSettings, $lblEstimate, $btnBackup))

$splitB = New-Ctl SplitContainer @{ Dock = 'Fill' }
$appB = New-AppPanel 'Apps installed on the phone (APK files are saved)' $false
$lvBackup = $appB.List; $txtSearchB = $appB.Search
$lblAppCount = New-Ctl Label @{ Dock = 'Bottom'; Height = 20; Text = '' }
$appB.Group.Controls.Add($lblAppCount)
$splitB.Panel1.Controls.Add($appB.Group)
$grpTreeB = New-Ctl GroupBox @{ Text = 'Phone storage - tick what to copy (expand folders to pick single files)'; Dock = 'Fill' }
$tvBackup = New-Ctl TreeView @{ CheckBoxes = $true; Dock = 'Fill' }
$grpTreeB.Controls.Add($tvBackup)
$splitB.Panel2.Controls.Add($grpTreeB)
$tabBackup.Controls.Add($splitB); $tabBackup.Controls.Add($pnlB)

# ---- Restore tab
$pnlRTop = New-Ctl Panel @{ Width = 1126; Dock = 'Top'; Height = 58 }
$lblSrc = New-Ctl Label @{ Text = 'Backup folder:'; Location = (New-Pt 8 10); AutoSize = $true }
$txtSrc = New-Ctl TextBox @{ Location = (New-Pt 100 7); Width = 580 }
$btnSrc = New-Ctl Button @{ Text = 'Browse...'; Location = (New-Pt 690 5); Size = (New-Sz 80 26) }
$btnLoad = New-Ctl Button @{ Text = 'Load'; Location = (New-Pt 775 5); Size = (New-Sz 70 26) }
$lblBackupInfo = New-Ctl Label @{ Location = (New-Pt 100 36); AutoSize = $true; Text = 'No backup loaded.' }
$pnlRTop.Controls.AddRange(@($lblSrc, $txtSrc, $btnSrc, $btnLoad, $lblBackupInfo))

$pnlRBot = New-Ctl Panel @{ Width = 1126; Dock = 'Bottom'; Height = 78 }
$rbApk = New-Ctl RadioButton @{ Text = 'Install apps from the backed-up APKs'; Location = (New-Pt 8 6); AutoSize = $true; Checked = $true }
$rbPlay = New-Ctl RadioButton @{ Text = 'Open each app''s Play Store page instead'; Location = (New-Pt 8 28); AutoSize = $true }
$lblSuffix = New-Ctl Label @{ Text = 'Suffix for name clashes:'; Location = (New-Pt 300 9); AutoSize = $true }
$txtSuffix = New-Ctl TextBox @{ Location = (New-Pt 445 6); Width = 140 }
$lblSuffixEx = New-Ctl Label @{ Text = 'e.g. IMG_1.jpg -> IMG_1_OnePlus15.jpg'; Location = (New-Pt 590 9); AutoSize = $true; ForeColor = [System.Drawing.Color]::Gray }
$lblRestoreEst = New-Ctl Label @{ Location = (New-Pt 300 40); AutoSize = $true; Text = '' }
$btnRestore = New-Ctl Button @{ Text = 'Start RESTORE'; Location = (New-Pt 785 7); Size = (New-Sz 150 60); Font = (New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)) }
$pnlRBot.Controls.AddRange(@($rbApk, $rbPlay, $lblSuffix, $txtSuffix, $lblSuffixEx, $lblRestoreEst, $btnRestore))

$splitR = New-Ctl SplitContainer @{ Dock = 'Fill' }
$appR = New-AppPanel 'Apps in the backup (already-installed ones are unticked)' $true
$lvRestore = $appR.List; $txtSearchR = $appR.Search
$splitR.Panel1.Controls.Add($appR.Group)
$grpTreeR = New-Ctl GroupBox @{ Text = 'Files in the backup - tick what to copy to the phone'; Dock = 'Fill' }
$tvRestore = New-Ctl TreeView @{ CheckBoxes = $true; Dock = 'Fill' }
$grpTreeR.Controls.Add($tvRestore)
$splitR.Panel2.Controls.Add($grpTreeR)
$tabRestore.Controls.Add($splitR); $tabRestore.Controls.Add($pnlRBot); $tabRestore.Controls.Add($pnlRTop)

# ---- Help tab
$helpText = @'
HOW TO MOVE TO A NEW PHONE (recommended order)
==============================================
1. BACKUP   Connect the OLD phone, select it at the top, go to tab 1, tick what you want, click Start BACKUP.
2. GOOGLE   Set up the NEW phone with Google's "Copy apps & data" (cable). This brings logins and app data
            that this tool cannot copy (Android blocks it without root).
            Before that, back up WhatsApp (Settings > Chats > Chat backup) and export Google Authenticator codes.
3. RESTORE  Connect the NEW phone, select it at the top, go to tab 2, load the backup folder, tick what you
            want, click Start RESTORE. Apps already on the phone are unticked; identical files are skipped;
            a file with the same name but different content is copied as name_<suffix>.ext.
            Restart the phone afterwards so the Gallery picks up the restored photos.

GET ADB (one time, on this PC)
==============================
Option A: open PowerShell and run:   winget install Google.PlatformTools
Option B: download "SDK Platform-Tools for Windows" from Google:
          https://developer.android.com/tools/releases/platform-tools
          and unzip it so this file exists:  <folder of PhoneImage>\platform-tools\adb.exe
Then click "Re-check ADB".

TURN ON USB DEBUGGING (on each phone)
=====================================
OnePlus:   Settings > About device > Version > tap "Build number" 7 times.
           Then Settings > System & updates (or Additional settings) > Developer options > USB debugging ON.
Motorola:  Settings > About phone > tap "Build number" 7 times.
           Then Settings > System > Developer options > USB debugging ON.
Connect by USB, unlock the phone, tap "Allow" on the "Allow USB debugging?" prompt, click Refresh here.
You can turn USB debugging off again when you are done.

WHAT IS AND IS NOT COPIED
=========================
Copied:      user-installed apps (all APK parts), any files/folders you tick in internal storage
             (photos, videos, music, downloads, documents, recordings, WhatsApp media in Android/media...).
Optional:    a text snapshot of your settings (tick the box on the Backup tab). Not applied automatically.
NOT copied:  app logins and private app data, game saves, Android/data and Android/obb (need root),
             SMS / contacts / call log (use Google sync and Google Messages backup),
             Wi-Fi passwords, banking/UPI registrations (must be set up again).

TIPS
====
- If a backup or restore is cancelled, run it again: files already copied are skipped.
- Logs are saved in the backup folder (backup.log, restore_*.log).
'@
$txtHelp = New-Ctl TextBox @{ Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Dock = 'Fill'; Text = ($helpText -replace "`r?`n", "`r`n"); Font = (New-Object System.Drawing.Font('Consolas', 10)); BackColor = [System.Drawing.Color]::White }
$tabHelp.Controls.Add($txtHelp)

$form.Controls.Add($tabs); $form.Controls.Add($pnlBottom); $form.Controls.Add($pnlTop)

# Right-aligned controls are positioned here (more reliable than anchors for code-built forms).
function Update-Layout {
    $w = $pnlTop.ClientSize.Width
    $btnGetAdb.Left = $w - 130; $btnRecheck.Left = $w - 245
    $btnCancel.Left = $pnlStatus.ClientSize.Width - 100
    $w = $pnlB.ClientSize.Width
    $btnBackup.Left = $w - 160; $btnDest.Left = $w - 250; $txtDest.Width = [math]::Max(100, $btnDest.Left - 70)
    $w = $pnlRTop.ClientSize.Width
    $btnLoad.Left = $w - 85; $btnSrc.Left = $w - 170; $txtSrc.Width = [math]::Max(100, $btnSrc.Left - 105)
    $btnRestore.Left = $pnlRBot.ClientSize.Width - 160
}
foreach ($p in @($pnlTop, $pnlStatus, $pnlB, $pnlRTop, $pnlRBot)) { $p.Add_Resize({ Update-Layout }) }

# ---- timers
$duTimer = New-Object System.Windows.Forms.Timer
$duTimer.Interval = 700
$duTimer.Add_Tick({ Complete-DuScan })

# ---- events
$btnRecheck.Add_Click({ Update-AdbStatus })
$btnGetAdb.Add_Click({ $tabs.SelectedTab = $tabHelp; Start-Process $PlatformToolsUrl })
$btnRefresh.Add_Click({ Update-Devices })
$cboDevice.Add_SelectedIndexChanged({ Select-Device })
$btnCancel.Add_Click({ $script:Cancel = $true; Write-Log 'Cancelling... (finishing the current step)' })

Add-TreeHandlers $tvBackup
Add-TreeHandlers $tvRestore

foreach ($pair in @(@($appB, 'B'), @($appR, 'R'))) {
    $p = $pair[0]
    $p.List.Add_ItemChecked({
        param($s, $e)
        if ($script:SuppressCheck -or -not $e.Item.Tag) { return }
        $e.Item.Tag.Selected = $e.Item.Checked
        Update-Estimates
    })
}
$txtSearchB.Add_TextChanged({ Show-AppList $lvBackup $script:BackupApps $txtSearchB.Text })
$txtSearchR.Add_TextChanged({ Show-AppList $lvRestore $script:RestoreApps $txtSearchR.Text })
function Set-VisibleApps($lv, [bool]$state) {
    foreach ($it in $lv.Items) { $it.Tag.Selected = $state }
    $old = $script:SuppressCheck; $script:SuppressCheck = $true
    foreach ($it in $lv.Items) { $it.Checked = $state }
    $script:SuppressCheck = $old
    Update-Estimates
}
$appB.All.Add_Click({ Set-VisibleApps $lvBackup $true })
$appB.None.Add_Click({ Set-VisibleApps $lvBackup $false })
$appR.All.Add_Click({ Set-VisibleApps $lvRestore $true })
$appR.None.Add_Click({ Set-VisibleApps $lvRestore $false })

$txtDest.Add_KeyPress({ $script:DestEdited = $true })
$btnDest.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Choose a folder (a sub-folder named after the phone and date will be created inside it)'
    if ($dlg.ShowDialog($form) -eq 'OK') {
        $name = if ($script:DevInfo) { Get-SafeName $script:DevInfo.Name } else { 'Phone' }
        $txtDest.Text = Join-Path $dlg.SelectedPath ('{0}_{1}' -f $name, (Get-Date -Format 'yyyyMMdd_HHmm'))
        $script:DestEdited = $true
    }
})
$btnSrc.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Choose the backup folder (the one that contains manifest.json)'
    if (Test-Path -LiteralPath $BackupBase) { $dlg.SelectedPath = $BackupBase }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtSrc.Text = $dlg.SelectedPath; Import-Backup $dlg.SelectedPath }
})
$btnLoad.Add_Click({ if ($txtSrc.Text.Trim()) { Import-Backup $txtSrc.Text.Trim() } })
$btnBackup.Add_Click({ Start-Backup })
$btnRestore.Add_Click({ Start-Restore })

$form.Add_Shown({
    try { $splitB.SplitterDistance = [int]($splitB.Width * 0.42); $splitR.SplitterDistance = [int]($splitR.Width * 0.48) } catch {}
    Write-Log 'PhoneImage started. See the Help tab for the step-by-step guide.'
    Update-AdbStatus
})
$form.Add_FormClosing({
    param($s, $e)
    if ($script:Busy) {
        if (-not (Confirm-Box 'A backup/restore is running. Stop it and close?')) { $e.Cancel = $true; return }
        $script:Cancel = $true
    }
    Stop-DuScan
})

[void]$form.ShowDialog()
