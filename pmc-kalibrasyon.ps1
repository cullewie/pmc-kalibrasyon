# pmc-kalibrasyon.ps1 v3 - WPR PMC calibration: TotalCycles and InstructionRetired on CSwitch.
# Purpose: check whether WPR hardware PMC counters produce data while VBS/HVCI is active, and collect experimental
# evidence about the TotalCycles counter on AMD Ryzen 7 9800X3D (Family 1Ah, Model 44h).
# The output is measurement evidence for Model 44h. It is not a diagnosis of the counter type.
#
# Changes no BIOS, Windows, registry, power plan, service, driver or security setting. Installs nothing.
# Only temporary change: the script pins its OWN process to one logical processor for a moment, so the load process
# inherits that affinity at creation. The script restores its own affinity at once and again in cleanup.
#
# Use (administrator Windows PowerShell 5.1, FACEIT and games closed):
#   .\pmc-kalibrasyon.ps1 -CheckOnly   Read-only checks. Creates no folder, writes no file and no profile,
#                                      starts no recording. Console output only.
#   .\pmc-kalibrasyon.ps1              Checks, then one calibration recording in a NEW unique run folder:
#                                      <Desktop>\pmc-kalibrasyon\run-yyyyMMdd-HHmmss-fff-<8 hex>. Aborts if it exists.
#
# Recording sequence: idle IdleSec, single-thread busy loop LoadSec (process affinity = LP), idle IdleSec.
# Phase boundaries: 4 WPR markers (exit code of each is checked, failures are counted) and QPC timestamps
# (script: directly before and after each marker; load process: its own qpcStart and qpcEnd).
#
# Status flags (all logged):
#   recordingStarted        wpr -start exit 0 AND own instance status 'recording' directly after the start.
#   loadSucceeded           load process exit 0, all load-info.txt checks passed, second idle phase completed.
#   recordingStopSucceeded  wpr -stop exit 0.
#   etlValidated            stop target is pmc-cal.etl, the file exists and its size is greater than 0.
#   captureSucceeded        recordingStarted AND loadSucceeded AND recordingStopSucceeded AND etlValidated.
#   cleanupSucceeded        affinity restored, load process gone, own WPR instance 'not recording' (wpr -status
#                           -instancename), NT Kernel Logger stopped, and the logman session diff is not 'left'.
#                           The logman diff is 'cleared', 'left' or 'unverified' (no own session name identified).
#   markerFailures          number of wpr -marker calls with an exit code other than 0.
# Result: OK only if captureSucceeded AND cleanupSucceeded. CAPTURE_OK_CLEANUP_UNCONFIRMED if only the capture
# succeeded (the ETL is kept). FAILED otherwise. A failed stop can never give captureSucceeded.
# xperf runs only if captureSucceeded. xperf errors do not change any status.
#
# WPR session ownership: the recording uses a unique WPR instance name (-instancename PmcCal-<8 hex>).
# The script stops or cancels only this instance. It never stops or cancels another WPR instance or ETW session.
# -instancename is always the last parameter (wpr -help advanced). Before the start the own instance must report
# exactly 'WPR is not recording' and wpr -pmcsessions must report exactly 'No PMC profile sources are being used.'
# (texts verified on build 26300, English UI; other text or UI language: no recording).
#
# Analysis rules (after the run, outside this script; this script calculates no frequency):
#   1. Prove that both counters have data: non-zero TotalCycles and InstructionRetired values on CSwitch events.
#   2. Prove if values are cumulative or delta: compare consecutive CSwitch events on the SAME logical processor.
#      Check for counter reset, overflow (wrap) and missing events. No frequency calculation before this is proven.
#   3. Attribution HYPOTHESIS (not documented, not verified): the counter interval between two consecutive CSwitch
#      events on one logical processor belongs to the thread switched OUT at the second event (OldThreadId).
#      Test it in the ETL/WPA data with the known load TID from load-info.txt (busy phase vs idle phases).
#      If the test fails or is not clear, do not continue to step 6.
#   4. Process affinity (checked here) is not proof of placement. Verify in the ETL that the load TID ran only on
#      LP during the load phase (CPU number of the CSwitch events of the load TID).
#   5. On-CPU time of the load TID: sum of its CSwitch intervals (with the attribution confirmed in step 3).
#      Do not use wall clock time for this.
#   6. Only after 1 to 5: cycles / on-CPU time. 4700 MHz and 5.2 to 5.4 GHz are expectations for comparison only,
#      not thresholds for a diagnosis. HWiNFO Core Effective Clock is only a coarse cross-check.
#   7. If markers are missing in the ETL, use the QPC values in this log and in load-info.txt as time reference.
# ASCII only (PowerShell 5.1).
param(
  [switch]$CheckOnly,
  [ValidateRange(1, 15)][int]$LP = 2,          # LP 2 = core 1, CPPC rank 137 (Event 55). LP 0 excluded (interrupt load).
  [ValidateRange(5, 30)][int]$LoadSec = 10,
  [ValidateRange(1, 10)][int]$IdleSec = 3
)
$ErrorActionPreference = 'Continue'
$script:logFile = $null
$script:logBuf = New-Object 'System.Collections.Generic.List[string]'
$script:markerFailures = 0
$script:phase = [ordered]@{}

# ---------- Helpers ----------
# Log lines go to the console. Before the run folder exists they are kept in memory only (never on disk in CheckOnly).
function Log([string]$m) {
  $line = '{0}  qpc={1}  {2}' -f (Get-Date -Format 'HH:mm:ss.fff'), [Diagnostics.Stopwatch]::GetTimestamp(), $m
  Write-Host $line
  if ($script:logFile) {
    try { Add-Content -LiteralPath $script:logFile -Value $line -Encoding UTF8 -ErrorAction Stop }
    catch { Write-Host ('WARN: log write failed: ' + $_.Exception.Message) }
  } else {
    [void]$script:logBuf.Add($line)
  }
}
function Join-Out($o) { ((@($o) | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' | ') }
function Shorten([string]$s, [int]$max) { if ($s.Length -gt $max) { $s.Substring(0, $max) + ' ...(cut)' } else { $s } }
function Code-Text($c) { if ($null -eq $c) { 'not run' } else { '{0} (0x{1:X8})' -f $c, $c } }

# Runs a native command and captures $LASTEXITCODE directly after the call, before any other command.
# Code is $null if the command could not run (for example not found).
function Invoke-Native([string]$Exe, [string[]]$ArgList) {
  $global:LASTEXITCODE = $null
  $lines = @()
  $err = $null
  try { $lines = @(& $Exe @ArgList 2>&1 | ForEach-Object { "$_" }) } catch { $err = $_.Exception.Message }
  $code = $global:LASTEXITCODE
  New-Object PSObject -Property @{ Code = $code; Lines = $lines; Text = (Join-Out $lines); Error = $err }
}

# ETW session names from 'logman query -ets'. Verified format (build 26300): header, dash line, one row per session
# '<name> <type> <status>', blank line, completion text. Names can contain spaces and can touch the type column
# with one space, so the last two tokens of a row are type and status. Rows end at the first blank line.
# Ok is true only if exit 0 and the dash line was found.
function Get-EtwSessions {
  $q = Invoke-Native 'logman.exe' @('query', '-ets')
  $names = @()
  $inRows = $false
  $sawDash = $false
  foreach ($l in $q.Lines) {
    if (-not $inRows) { if ($l -match '^\s*-{10,}\s*$') { $inRows = $true; $sawDash = $true }; continue }
    if ($l.Trim() -eq '') { break }
    $mm = [regex]::Match($l, '^(.+?)\s+(\S+)\s+(\S+)\s*$')
    if ($mm.Success) { $names += $mm.Groups[1].Value.Trim() }
  }
  New-Object PSObject -Property @{ Ok = (($q.Code -eq 0) -and $sawDash); Code = $q.Code; Names = $names }
}

# NT Kernel Logger state from two independent logman calls.
# running: in the session list (list Ok) AND 'logman query "NT Kernel Logger" -ets' exit 0.
# stopped: not in the session list (list Ok) AND the direct query exit 0x80300002 (verified: not found).
# Anything else: inconclusive.
function Get-NklState([string]$label) {
  $all = Get-EtwSessions
  $one = Invoke-Native 'logman.exe' @('query', 'NT Kernel Logger', '-ets')
  $listed = ($all.Names -contains 'NT Kernel Logger')
  $state = 'inconclusive'
  if ($all.Ok) {
    if ($listed -and $one.Code -eq 0) { $state = 'running' }
    elseif ((-not $listed) -and $one.Code -eq -2144337918) { $state = 'stopped' }
  }
  Log ('NT Kernel Logger [' + $label + ']: ' + $state + ' (session list ok ' + $all.Ok + ', exit ' + (Code-Text $all.Code) + ', listed ' + $listed + '; logman query "NT Kernel Logger" -ets exit ' + (Code-Text $one.Code) + ')')
  return $state
}

# State of ONE WPR instance. wpr -status exit code is 0 for both states, so it cannot decide.
# not-recording: exit 0 AND a line is exactly 'WPR is not recording' (verified on build 26300, English UI).
# recording:     exit 0 AND a line starts with 'WPR recording is in progress' (documented text; not yet seen on
#                this computer) AND no 'not recording' line.
# Anything else: not-confirmed (other text, other UI language, both texts, or error). Raw output is logged.
# -instancename must be the last parameter (wpr -help advanced).
function Get-WprInstanceState([string]$name, [string]$label) {
  $s = Invoke-Native $wprExe @('-status', '-instancename', $name)
  $state = 'not-confirmed'
  $notRec = @($s.Lines | Where-Object { $_.Trim() -eq 'WPR is not recording' }).Count -gt 0
  $rec = @($s.Lines | Where-Object { $_.Trim().StartsWith('WPR recording is in progress', [StringComparison]::Ordinal) }).Count -gt 0
  if ($s.Code -eq 0 -and $notRec -and -not $rec) { $state = 'not-recording' }
  elseif ($s.Code -eq 0 -and $rec -and -not $notRec) { $state = 'recording' }
  Log ('WPR instance ' + $name + ' [' + $label + ']: ' + $state + ' (wpr -status -instancename exit ' + (Code-Text $s.Code) + ': ' + $s.Text + ')')
  return $state
}

# ETW sessions that can belong to this recording: names that contain the instance name, contain 'WPR'
# (case-sensitive) or are 'NT Kernel Logger'. Used only on sessions that are NEW since the snapshot before wpr -start.
function Select-OwnCandidates([string[]]$names) {
  @($names | Where-Object { $_.IndexOf($inst, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_ -cmatch 'WPR' -or $_ -eq 'NT Kernel Logger' })
}

# WPR profile. Counters are logged on CSwitch events only. Strict: WPR fails if counter registration fails.
$profileXml = @'
<?xml version="1.0" encoding="utf-8"?>
<WindowsPerformanceRecorder Version="1.0">
  <Profiles>
    <SystemCollector Id="SC_PMC" Name="NT Kernel Logger">
      <BufferSize Value="1024"/>
      <Buffers Value="64"/>
    </SystemCollector>
    <SystemProvider Id="SP_PMC">
      <Keywords>
        <Keyword Value="ProcessThread"/>
        <Keyword Value="Loader"/>
        <Keyword Value="CSwitch"/>
      </Keywords>
    </SystemProvider>
    <HardwareCounter Id="HC_PMC" Strict="true">
      <Counters>
        <Counter Value="TotalCycles"/>
        <Counter Value="InstructionRetired"/>
      </Counters>
      <Events>
        <Event Value="CSwitch"/>
      </Events>
    </HardwareCounter>
    <Profile Id="PmcCal.Verbose.File" Name="PmcCal" Description="PMC calibration: TotalCycles and InstructionRetired on CSwitch" LoggingMode="File" DetailLevel="Verbose">
      <Collectors>
        <SystemCollectorId Value="SC_PMC">
          <SystemProviderId Value="SP_PMC"/>
          <HardwareCounterId Value="HC_PMC"/>
        </SystemCollectorId>
      </Collectors>
    </Profile>
    <Profile Id="PmcCal.Verbose.Memory" Name="PmcCal" Description="PMC calibration: TotalCycles and InstructionRetired on CSwitch" LoggingMode="Memory" DetailLevel="Verbose">
      <Collectors>
        <SystemCollectorId Value="SC_PMC">
          <SystemProviderId Value="SP_PMC"/>
          <HardwareCounterId Value="HC_PMC"/>
        </SystemCollectorId>
      </Collectors>
    </Profile>
  </Profiles>
</WindowsPerformanceRecorder>
'@

# XML parse plus design check. This is not a WPR schema validation. WPR validates the profile itself
# (wpr -profiles before the recording, wpr -start with Strict="true").
function Test-ProfileXml([string]$text) {
  $errs = @()
  $x = $null
  try { $x = [xml]$text } catch { return @('XML parse error: ' + $_.Exception.Message) }
  $vals = {
    param($xpath)
    @($x.SelectNodes($xpath) | ForEach-Object { $_.GetAttribute('Value') }) | Sort-Object
  }
  $sc = $x.SelectSingleNode('/WindowsPerformanceRecorder/Profiles/SystemCollector')
  if (-not $sc -or $sc.GetAttribute('Name') -ne 'NT Kernel Logger') { $errs += 'SystemCollector is not NT Kernel Logger' }
  $kw = (& $vals '/WindowsPerformanceRecorder/Profiles/SystemProvider/Keywords/Keyword') -join ','
  if ($kw -ne 'CSwitch,Loader,ProcessThread') { $errs += ('keywords are ' + $kw) }
  $hc = $x.SelectSingleNode('/WindowsPerformanceRecorder/Profiles/HardwareCounter')
  if (-not $hc -or $hc.GetAttribute('Strict') -ne 'true') { $errs += 'HardwareCounter Strict is not true' }
  $ct = (& $vals '/WindowsPerformanceRecorder/Profiles/HardwareCounter/Counters/Counter') -join ','
  if ($ct -ne 'InstructionRetired,TotalCycles') { $errs += ('counters are ' + $ct) }
  $ev = (& $vals '/WindowsPerformanceRecorder/Profiles/HardwareCounter/Events/Event') -join ','
  if ($ev -ne 'CSwitch') { $errs += ('counter events are ' + $ev) }
  # File and Memory profiles: exactly these two, both Name PmcCal, Verbose, and the same collector references
  # (SC_PMC / SP_PMC / HC_PMC). The recording uses the File profile.
  $prs = @($x.SelectNodes('/WindowsPerformanceRecorder/Profiles/Profile'))
  $ids = (@($prs | ForEach-Object { $_.GetAttribute('Id') }) | Sort-Object) -join ','
  if ($ids -ne 'PmcCal.Verbose.File,PmcCal.Verbose.Memory') { $errs += ('profile Ids are ' + $ids) }
  $refs = @()
  foreach ($pid2 in @('PmcCal.Verbose.File', 'PmcCal.Verbose.Memory')) {
    $pr = $x.SelectSingleNode("/WindowsPerformanceRecorder/Profiles/Profile[@Id='" + $pid2 + "']")
    if (-not $pr) { $errs += ('profile ' + $pid2 + ' missing'); continue }
    $mode = $pid2.Substring($pid2.LastIndexOf('.') + 1)
    if ($pr.GetAttribute('Name') -ne 'PmcCal') { $errs += ('profile ' + $pid2 + ' Name is not PmcCal') }
    if ($pr.GetAttribute('LoggingMode') -ne $mode) { $errs += ('profile ' + $pid2 + ' LoggingMode is not ' + $mode) }
    if ($pr.GetAttribute('DetailLevel') -ne 'Verbose') { $errs += ('profile ' + $pid2 + ' DetailLevel is not Verbose') }
    $scs = @($pr.SelectNodes('Collectors/SystemCollectorId'))
    $other = @($pr.SelectNodes('Collectors/*')).Count - $scs.Count
    $parts = @()
    foreach ($sc2 in $scs) {
      $spv = (@($sc2.SelectNodes('SystemProviderId')) | ForEach-Object { $_.GetAttribute('Value') }) -join '+'
      $hcv = (@($sc2.SelectNodes('HardwareCounterId')) | ForEach-Object { $_.GetAttribute('Value') }) -join '+'
      $nch = @($sc2.ChildNodes | Where-Object { $_.NodeType -eq 'Element' }).Count
      $parts += ($sc2.GetAttribute('Value') + '/' + $spv + '/' + $hcv + '/' + $nch)
    }
    $ref = $parts -join ';'
    if ($other -ne 0 -or $ref -ne 'SC_PMC/SP_PMC/HC_PMC/2') { $errs += ('profile ' + $pid2 + ' collector references are ' + $ref + ', other collectors ' + $other) }
    $refs += $ref
  }
  if ($refs.Count -eq 2 -and $refs[0] -ne $refs[1]) { $errs += 'File and Memory profiles use different collector references' }
  return $errs
}

# ---------- 0. Read-only checks (no folder, no file, no profile, no recording) ----------
$problems = @()
Log ('pmc-kalibrasyon.ps1 v3, mode ' + $(if ($CheckOnly) { 'CheckOnly' } else { 'Record' }) + ', LP ' + $LP + ', LoadSec ' + $LoadSec + ', IdleSec ' + $IdleSec)
Log ('PowerShell ' + $PSVersionTable.PSVersion + ', edition ' + $PSVersionTable.PSEdition + ', 64-bit process ' + [Environment]::Is64BitProcess)
if ($PSVersionTable.PSEdition -ne 'Desktop') { $problems += 'not Windows PowerShell 5.1 (Desktop edition)' }

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Log ('Admin: ' + $admin)
if (-not $admin) { $problems += 'not administrator' }

try {
  $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
  Log ('Windows: ' + $os.Caption + ', version ' + $os.Version + ', build ' + $os.BuildNumber)
} catch { Log ('WARN: Windows version query failed: ' + $_.Exception.Message) }
try {
  $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
  Log ('Windows display version ' + $cv.DisplayVersion + ', UBR ' + $cv.UBR)
} catch { Log ('WARN: Windows display version read failed: ' + $_.Exception.Message) }
try {
  $cpu = @(Get-CimInstance Win32_Processor -ErrorAction Stop)[0]
  Log ('CPU: ' + $cpu.Name.Trim() + ' | ' + $cpu.Caption + ' (information only, no model check)')
} catch { Log ('WARN: CPU query failed: ' + $_.Exception.Message) }
try {
  $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
  Log ('DeviceGuard (information only): VBS status ' + $dg.VirtualizationBasedSecurityStatus + ', services configured ' + (@($dg.SecurityServicesConfigured) -join ',') + ', services running ' + (@($dg.SecurityServicesRunning) -join ',') + ' (2 = HVCI)')
} catch { Log ('WARN: DeviceGuard query failed: ' + $_.Exception.Message) }

$lpCount = [Environment]::ProcessorCount
Log ('Logical processors: ' + $lpCount + ', target LP: ' + $LP)
if ($LP -ge $lpCount) { $problems += ('LP ' + $LP + ' does not exist') }

$qpcFreq = [Diagnostics.Stopwatch]::Frequency
Log ('QPC frequency: ' + $qpcFreq + ', high resolution ' + [Diagnostics.Stopwatch]::IsHighResolution)
if ($qpcFreq -le 0) { $problems += 'QPC frequency is not greater than 0' }

# TID API check on this runtime: [AppDomain]::GetCurrentThreadId() must be a native Windows TID of this process.
try {
  $ptid = [AppDomain]::GetCurrentThreadId()
  $pth = @((Get-Process -Id $PID -ErrorAction Stop).Threads | Where-Object { $_.Id -eq $ptid })
  Log ('TID API: [AppDomain]::GetCurrentThreadId() = ' + $ptid + ', in native thread list of this process: ' + ($pth.Count -eq 1) + ' (ManagedThreadId ' + [Threading.Thread]::CurrentThread.ManagedThreadId + ' is not used)')
  if ($ptid -le 0 -or $pth.Count -ne 1) { $problems += 'GetCurrentThreadId does not give a native TID of this process' }
} catch { Log ('TID API check failed: ' + $_.Exception.Message); $problems += 'TID API check failed' }

$psExe = Join-Path $PSHOME 'powershell.exe'
if (-not (Test-Path -LiteralPath $psExe -PathType Leaf)) { $problems += ('load host missing: ' + $psExe) }
$wprExe = (Get-Command wpr.exe -ErrorAction SilentlyContinue).Source
Log ('wpr: ' + $(if ($wprExe) { $wprExe } else { 'not found' }))
if (-not $wprExe) { $problems += 'wpr.exe not found' }

# Unique ID for this run: run folder name and WPR instance name. Generated here; nothing is written in CheckOnly.
$uid = [guid]::NewGuid().ToString('N').Substring(0, 8)
$inst = 'PmcCal-' + $uid

$nklBefore = Get-NklState 'before'
if ($nklBefore -eq 'running') { $problems += 'NT Kernel Logger session already running (another trace is active)' }
if ($nklBefore -eq 'inconclusive') { $problems += 'NT Kernel Logger state inconclusive' }
$sess0 = Get-EtwSessions
if (-not $sess0.Ok) { $problems += 'ETW session list (logman query -ets) not readable' }
$wprSessions = @($sess0.Names | Where-Object { $_ -cmatch 'WPR' })
Log ('ETW sessions: ' + $sess0.Names.Count + '; names with WPR (case-sensitive): ' + $(if ($wprSessions.Count) { $wprSessions -join ', ' } else { 'none' }))

if ($wprExe) {
  # Default instance: information only.
  $r = Invoke-Native $wprExe @('-status')
  Log ('wpr -status (default instance) exit ' + (Code-Text $r.Code) + ' (information only): ' + $r.Text)
  # Own instance must be not-recording before the start. Unknown or other text: no recording.
  $ownBefore = Get-WprInstanceState $inst 'before'
  if ($ownBefore -ne 'not-recording') { $problems += ('WPR instance ' + $inst + ' state not confirmed as not recording') }

  # PMC sessions. Verified text for 'no PMC user' (build 26300): 'No PMC profile sources are being used.'
  # free: exit 0 AND the only non-empty line is that text. Exit not 0: inconclusive. Other text: in use or unknown.
  $r = Invoke-Native $wprExe @('-pmcsessions')
  $pmLines = @($r.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  $pmState = 'inconclusive'
  if ($r.Code -eq 0) {
    if ($pmLines.Count -eq 1 -and $pmLines[0] -eq 'No PMC profile sources are being used.') { $pmState = 'free' }
    else { $pmState = 'in-use-or-unknown-format' }
  }
  Log ('wpr -pmcsessions exit ' + (Code-Text $r.Code) + ', state ' + $pmState + ': ' + $r.Text)
  if ($pmState -ne 'free') { $problems += ('PMC sessions state ' + $pmState) }

  # PMC sources: list of available counters only (columns Id, Name, Interval, Min, Max). Not an in-use check.
  $r = Invoke-Native $wprExe @('-pmcsources')
  Log ('wpr -pmcsources exit ' + (Code-Text $r.Code) + ', lines ' + $r.Lines.Count)
  if ($r.Code -ne 0) { $problems += 'wpr -pmcsources failed' }
  $maxLine = $r.Lines | Where-Object { $_ -match 'Maximum selectable profile sources' } | Select-Object -First 1
  if ($maxLine) { Log ('PMU: ' + $maxLine.Trim()) }
  foreach ($c in @('TotalCycles', 'InstructionRetired')) {
    $ln = $r.Lines | Where-Object { $_ -match ('^\s*\d+\s+' + $c + '\s+\d+\s+\d+\s+\d+\s*$') } | Select-Object -First 1
    if ($ln) { Log ('PMU source ' + $c + ': listed (' + $ln.Trim() + ')') }
    else { Log ('PMU source ' + $c + ': missing'); $problems += ('PMU source missing: ' + $c) }
  }

  # -instancename is documented under 'wpr -help advanced' (verified text: 'wpr [command] -instancename').
  $h = Invoke-Native $wprExe @('-help', 'advanced')
  $instOk = ($h.Code -eq 0) -and (($h.Text) -match 'wpr \[command\] -instancename')
  Log ('wpr -help advanced exit ' + (Code-Text $h.Code) + ', -instancename listed: ' + $instOk)
  if (-not $instOk) { $problems += 'wpr -instancename support not confirmed (recording ownership cannot be guaranteed)' }
}

$fa = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match 'faceit' })
$fs = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { ($_.Name -match 'faceit' -or $_.DisplayName -match 'faceit') -and $_.Status -eq 'Running' })
Log ('FACEIT processes: ' + $fa.Count + ' (' + (($fa | ForEach-Object { $_.ProcessName }) -join ',') + '), running FACEIT services: ' + $fs.Count + ' (' + (($fs | ForEach-Object { $_.Name }) -join ',') + ')')
if ($fa.Count -gt 0 -or $fs.Count -gt 0) { $problems += 'FACEIT is running' }

$wpt = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Windows Performance Toolkit'
$xperf = (Get-Command xperf.exe -ErrorAction SilentlyContinue).Source
if (-not $xperf -and (Test-Path -LiteralPath (Join-Path $wpt 'xperf.exe'))) { $xperf = Join-Path $wpt 'xperf.exe' }
$wpa = (Get-Command wpa.exe -ErrorAction SilentlyContinue).Source
if (-not $wpa -and (Test-Path -LiteralPath (Join-Path $wpt 'wpa.exe'))) { $wpa = Join-Path $wpt 'wpa.exe' }
Log ('xperf: ' + $(if ($xperf) { $xperf } else { 'not found' }))
Log ('wpa: ' + $(if ($wpa) { $wpa + ' (installed; not run by this script)' } else { 'not found' }))

$xmlErrs = @(Test-ProfileXml $profileXml)
Log ('Profile XML (in memory): ' + $(if ($xmlErrs.Count) { $xmlErrs -join '; ' } else { 'parsed, design check passed' }))
if ($xmlErrs.Count) { $problems += 'profile XML check failed' }

Log ('Problems: ' + $(if ($problems.Count) { $problems -join '; ' } else { 'none' }))
if ($CheckOnly) { Log 'CheckOnly: no folder created, no file or profile written, no recording started.'; return }
if ($problems.Count) { Log 'ABORT: fix the problems above first. No recording.'; return }

# ---------- 1. New, unique run folder (never reused, never -Force) ----------
$desk = [Environment]::GetFolderPath('Desktop')
if (-not $desk) { Log 'ABORT: Desktop folder not found.'; return }
$root = Join-Path $desk 'pmc-kalibrasyon'
if (-not (Test-Path -LiteralPath $root -PathType Container)) {
  try { New-Item -ItemType Directory -Path $root -ErrorAction Stop | Out-Null }
  catch { Log ('ABORT: cannot create ' + $root + ': ' + $_.Exception.Message); return }
}
$run = Join-Path $root ('run-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + $uid)
if (Test-Path -LiteralPath $run) { Log ('ABORT: run folder already exists: ' + $run); return }
try { New-Item -ItemType Directory -Path $run -ErrorAction Stop | Out-Null }
catch { Log ('ABORT: cannot create run folder: ' + $_.Exception.Message); return }
$logPath = Join-Path $run 'pmc-cal-log.txt'
try { Set-Content -LiteralPath $logPath -Value $script:logBuf.ToArray() -Encoding UTF8 -ErrorAction Stop }
catch { Log ('ABORT: cannot write log file: ' + $_.Exception.Message); return }
$script:logFile = $logPath
$prof = Join-Path $run 'pmc-cal.wprp'
$etl = Join-Path $run 'pmc-cal.etl'
$etlFail = Join-Path $run 'pmc-cal-failed.etl'
$loadInfo = Join-Path $run 'load-info.txt'
Log ('Run folder: ' + $run + ', WPR instance ' + $inst)

# Profile file: write, parse back, then let WPR read it.
try { Set-Content -LiteralPath $prof -Value $profileXml -Encoding ASCII -ErrorAction Stop }
catch { Log ('ABORT: cannot write profile: ' + $_.Exception.Message); return }
$xmlErrs = @(Test-ProfileXml (Get-Content -LiteralPath $prof -Raw))
Log ('Profile XML (file): ' + $(if ($xmlErrs.Count) { $xmlErrs -join '; ' } else { 'parsed, design check passed' }))
if ($xmlErrs.Count) { Log 'ABORT: profile file check failed. No recording.'; return }
$r = Invoke-Native $wprExe @('-profiles', $prof)
Log ('wpr -profiles exit ' + (Code-Text $r.Code) + ': ' + $r.Text)
if ($r.Code -ne 0 -or $r.Text -notmatch 'PmcCal') { Log 'ABORT: WPR did not accept the profile file. No recording.'; return }

# Load script for the child process. It writes PID, native TID (read twice), affinity, QPC frequency/start/end,
# stopwatch time and the CPU time of the TID during the loop. The TID CPU time proves that this TID did the
# busy work. It is NOT the on-CPU time for the analysis (that comes from CSwitch intervals in the ETL).
$loadTemplate = @'
$ErrorActionPreference = 'Stop'
$infoPath = '__INFO__'
try {
  $f = [Diagnostics.Stopwatch]::Frequency
  $me = [Diagnostics.Process]::GetCurrentProcess()
  $aff = '0x{0:X}' -f $me.ProcessorAffinity.ToInt64()
  $tid = [AppDomain]::GetCurrentThreadId()
  $th = @($me.Threads | Where-Object { $_.Id -eq $tid })
  if ($th.Count -ne 1) { throw ('TID ' + $tid + ' is not in the native thread list') }
  $cpu0 = $th[0].TotalProcessorTime.TotalMilliseconds
  $t0 = [Diagnostics.Stopwatch]::GetTimestamp()
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt __LOADMS__) {}
  $t1 = [Diagnostics.Stopwatch]::GetTimestamp()
  $ms = $sw.ElapsedMilliseconds
  $tid2 = [AppDomain]::GetCurrentThreadId()
  $me.Refresh()
  $th = @($me.Threads | Where-Object { $_.Id -eq $tid })
  if ($th.Count -ne 1) { throw ('TID ' + $tid + ' is not in the native thread list after the loop') }
  $cpu1 = $th[0].TotalProcessorTime.TotalMilliseconds
  $line = 'pid=' + $PID + ';tid=' + $tid + ';tid2=' + $tid2 + ';affinity=' + $aff + ';qpcFreq=' + $f + ';qpcStart=' + $t0 + ';qpcEnd=' + $t1 + ';elapsedMs=' + $ms + ';threadCpuMs=' + [int64][math]::Round($cpu1 - $cpu0)
  [IO.File]::WriteAllText($infoPath, $line, [Text.Encoding]::ASCII)
  exit 0
} catch {
  try { [IO.File]::WriteAllText($infoPath, ('error=' + $_.Exception.Message), [Text.Encoding]::ASCII) } catch {}
  exit 2
}
'@
$loadMs = $LoadSec * 1000
$load = $loadTemplate.Replace('__INFO__', ($loadInfo -replace "'", "''")).Replace('__LOADMS__', [string]$loadMs)
$enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($load))
$argLine = '-NoProfile -NonInteractive -EncodedCommand ' + $enc
$expectedMask = [int64]1 -shl $LP
$expectedAff = '0x{0:X}' -f $expectedMask

function Marker([string]$name) {
  $qb = [Diagnostics.Stopwatch]::GetTimestamp()
  $mr = Invoke-Native $wprExe @('-marker', $name, '-instancename', $inst)
  $qa = [Diagnostics.Stopwatch]::GetTimestamp()
  if ($mr.Code -ne 0) { $script:markerFailures++ }
  $script:phase[$name] = 'qpcBefore=' + $qb + ' qpcAfter=' + $qa + ' markerExit=' + $mr.Code
  Log ('marker ' + $name + ' qpcBefore=' + $qb + ' qpcAfter=' + $qa + ' exit ' + (Code-Text $mr.Code) + ': ' + $mr.Text)
}

try {
  $self = Get-Process -Id $PID -ErrorAction Stop
  $origAff = $self.ProcessorAffinity
} catch { Log ('ABORT: cannot read own affinity: ' + $_.Exception.Message); return }
Log ('Own affinity before: 0x{0:X}' -f $origAff.ToInt64())

$startAttempted = $false
$startExitOk = $false
$recordingStarted = $false
$captureSucceeded = $false
$logmanDiff = 'not checked'
$loadSucceeded = $false
$recordingStopSucceeded = $false
$etlValidated = $false
$cleanupSucceeded = $false
$cancelAttempted = $false
$cancelSucceeded = $false
$affinityRestored = $false
$loadProcessGone = $false
$nklAfter = 'not checked'
$ownAfter = 'not checked'
$ownCand = @()
$ownLeft = @()
$target = $null
$p = $null

# Session snapshot directly before wpr -start. New sessions after the start are compared with this list.
$sessPre = Get-EtwSessions
if (-not $sessPre.Ok) { Log 'ABORT: ETW session list not readable before start. No recording.'; return }

try {
  # ---------- 2. Start recording (Strict, own instance) ----------
  $startAttempted = $true
  $r = Invoke-Native $wprExe @('-start', ($prof + '!PmcCal'), '-filemode', '-instancename', $inst)
  Log ('wpr -start exit ' + (Code-Text $r.Code) + ': ' + $r.Text + $(if ($r.Error) { ' | call error: ' + $r.Error } else { '' }))
  # Evidence for the session name WPR uses with -instancename (logged in all cases).
  try {
    $sessPost = Get-EtwSessions
    $newSess = @($sessPost.Names | Where-Object { $sessPre.Names -notcontains $_ })
    $ownCand = Select-OwnCandidates $newSess
    Log ('ETW sessions new after start: ' + $(if ($newSess.Count) { $newSess -join ', ' } else { 'none' }) + '; own candidates: ' + $(if ($ownCand.Count) { $ownCand -join ', ' } else { 'none' }) + ' (list ok ' + $sessPost.Ok + ')')
  } catch { Log ('WARN: session snapshot after start failed: ' + $_.Exception.Message) }
  if ($r.Code -ne 0) { throw 'wpr -start failed (counter registration failed, PMU in use or profile rejected)' }
  $startExitOk = $true
  # The own instance must report 'recording'. If not, no load runs. Cleanup stops (pmc-cal-failed.etl) or cancels
  # only this instance.
  $ownStarted = Get-WprInstanceState $inst 'after start'
  if ($ownStarted -ne 'recording') { throw ('wpr -start exit 0, but own instance state is ' + $ownStarted + ', not recording. No load.') }
  $recordingStarted = $true
  Log 'recordingStarted True. This does not prove that counter data is in the ETL.'
  if ($ownCand.Count -eq 0) { Log 'WARN: no new own ETW session name identified. The logman diff check will be unverified.' }

  # ---------- 3. Idle ----------
  Marker 'cal-idle1-start'
  Start-Sleep -Seconds $IdleSec

  # ---------- 4. Pinned single-thread load ----------
  Marker ('cal-load-start-LP' + $LP)
  $qpcSpawn = [Diagnostics.Stopwatch]::GetTimestamp()
  $self.ProcessorAffinity = [IntPtr]$expectedMask
  try {
    $p = Start-Process -FilePath $psExe -ArgumentList $argLine -PassThru -WindowStyle Hidden -ErrorAction Stop
  } finally {
    try { $self.ProcessorAffinity = $origAff; Log ('Own affinity restored after spawn: 0x{0:X}' -f (Get-Process -Id $PID).ProcessorAffinity.ToInt64()) }
    catch { Log ('WARN: own affinity restore after spawn failed: ' + $_.Exception.Message) }
  }
  if (-not $p) { throw 'load process did not start' }
  $null = $p.Handle   # keeps the process handle, so ExitCode is available after exit
  $childAff = '0x{0:X}' -f $p.ProcessorAffinity.ToInt64()
  Log ('Load PID ' + $p.Id + ', process affinity ' + $childAff + ', expected ' + $expectedAff + ' (affinity only; CPU placement must be checked in the ETL)')
  if ($childAff -ne $expectedAff) { throw 'load process affinity is not the expected mask' }
  if (-not $p.WaitForExit(($LoadSec + 20) * 1000)) { throw 'load process did not end in time' }
  $p.WaitForExit()
  $qpcExit = [Diagnostics.Stopwatch]::GetTimestamp()
  Marker 'cal-load-end'
  $exitCode = $p.ExitCode
  Log ('Load exit code ' + $exitCode)

  if (-not (Test-Path -LiteralPath $loadInfo -PathType Leaf)) { throw 'load-info.txt missing' }
  $info = (Get-Content -LiteralPath $loadInfo -Raw).Trim()
  Log ('Load info: ' + $info)
  if ($exitCode -ne 0) { throw ('load process exit code ' + $exitCode) }
  $m = [regex]::Match($info, '^pid=(\d+);tid=(\d+);tid2=(\d+);affinity=(0x[0-9A-F]+);qpcFreq=(\d+);qpcStart=(\d+);qpcEnd=(\d+);elapsedMs=(\d+);threadCpuMs=(\d+)$')
  if (-not $m.Success) { throw 'load-info.txt format not recognized' }
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $rPid = [int64]::Parse($m.Groups[1].Value, $inv)
  $rTid = [int64]::Parse($m.Groups[2].Value, $inv)
  $rTid2 = [int64]::Parse($m.Groups[3].Value, $inv)
  $rAff = $m.Groups[4].Value
  $rFreq = [int64]::Parse($m.Groups[5].Value, $inv)
  $rStart = [int64]::Parse($m.Groups[6].Value, $inv)
  $rEnd = [int64]::Parse($m.Groups[7].Value, $inv)
  $rMs = [int64]::Parse($m.Groups[8].Value, $inv)
  $rCpu = [int64]::Parse($m.Groups[9].Value, $inv)

  if ($rPid -ne $p.Id) { throw ('load reported PID ' + $rPid + ', Start-Process PID ' + $p.Id) }
  if ($rTid -le 0 -or $rTid -gt [uint32]::MaxValue) { throw ('TID ' + $rTid + ' is not a valid Windows thread ID') }
  if ($rTid -ne $rTid2) { throw ('TID changed during the load: ' + $rTid + ' -> ' + $rTid2) }
  if ($rTid -eq $rPid) { throw 'TID equals PID' }
  if ($rAff -ne $expectedAff) { throw ('load reported affinity ' + $rAff + ', expected ' + $expectedAff) }
  if ($rFreq -le 0 -or $rFreq -ne $qpcFreq) { throw ('load QPC frequency ' + $rFreq + ', script QPC frequency ' + $qpcFreq) }
  if ($rEnd -le $rStart) { throw ('qpcEnd ' + $rEnd + ' is not greater than qpcStart ' + $rStart) }
  if ($rStart -le $qpcSpawn -or $rEnd -ge $qpcExit) { throw 'load QPC window is not inside the script spawn/exit QPC window' }
  $qpcMs = [double]($rEnd - $rStart) * 1000.0 / [double]$rFreq
  if ($qpcMs -lt ($loadMs - 1) -or $qpcMs -gt ($loadMs + 500)) { throw ('QPC load time ' + [math]::Round($qpcMs, 1) + ' ms, expected ' + $loadMs + ' to ' + ($loadMs + 500) + ' ms') }
  if ([math]::Abs($qpcMs - $rMs) -gt 20) { throw ('QPC time ' + [math]::Round($qpcMs, 1) + ' ms and stopwatch time ' + $rMs + ' ms differ by more than 20 ms') }
  if ($rCpu -lt 0.9 * $qpcMs) { throw ('TID ' + $rTid + ' CPU time ' + $rCpu + ' ms is below 90% of ' + [math]::Round($qpcMs, 1) + ' ms') }
  $script:phase['load-process'] = 'qpcStart=' + $rStart + ' qpcEnd=' + $rEnd + ' qpcMs=' + [math]::Round($qpcMs, 3) + ' (spawn qpc ' + $qpcSpawn + ', exit seen qpc ' + $qpcExit + ')'
  Log ('Load checks passed: PID ' + $rPid + ', TID ' + $rTid + ', affinity ' + $rAff + ', QPC time ' + [math]::Round($qpcMs, 1) + ' ms, TID CPU ' + $rCpu + ' ms')

  # ---------- 5. Idle ----------
  Start-Sleep -Seconds $IdleSec
  Marker 'cal-idle2-end'
  $loadSucceeded = $true
}
catch {
  Log ('ERROR: ' + $_.Exception.Message)
}
finally {
  # Each cleanup step has its own try/catch. A failure in one step does not skip the next step.
  # Cleanup 1/6: own affinity.
  try {
    $self.ProcessorAffinity = $origAff
    $nowAff = (Get-Process -Id $PID -ErrorAction Stop).ProcessorAffinity.ToInt64()
    $affinityRestored = ($nowAff -eq $origAff.ToInt64())
    Log ('Cleanup 1/6: own affinity 0x{0:X}, restored {1}' -f $nowAff, $affinityRestored)
  } catch { Log ('Cleanup 1/6 ERROR: affinity restore: ' + $_.Exception.Message) }

  # Cleanup 2/6: end the load process if it still runs.
  try {
    if ($null -eq $p) { $loadProcessGone = $true; Log 'Cleanup 2/6: no load process was started.' }
    elseif ($p.HasExited) { $loadProcessGone = $true; Log 'Cleanup 2/6: load process already exited.' }
    else { $p.Kill(); Log 'Cleanup 2/6: kill sent to load process.' }
  } catch { Log ('Cleanup 2/6 ERROR: kill: ' + $_.Exception.Message) }

  # Cleanup 3/6: verify that the load process is closed.
  try {
    if ($p -and -not $loadProcessGone) {
      $null = $p.WaitForExit(5000)
      $loadProcessGone = $p.HasExited
      Log ('Cleanup 3/6: load process exited: ' + $loadProcessGone)
    } else { Log 'Cleanup 3/6: nothing to verify.' }
  } catch { Log ('Cleanup 3/6 ERROR: exit check: ' + $_.Exception.Message) }

  # Cleanup 4/6 and 5/6: WPR. Only the script's own instance ($inst) is stopped or cancelled.
  # wpr -start exit 0 (even if the status check after the start failed): stop, then cancel if the stop fails.
  if ($startExitOk) {
    try {
      $target = $(if ($loadSucceeded) { $etl } else { $etlFail })
      $sr = Invoke-Native $wprExe @('-stop', $target, '-instancename', $inst)
      $recordingStopSucceeded = ($sr.Code -eq 0)
      Log ('Cleanup 4/6: wpr -stop exit ' + (Code-Text $sr.Code) + ' -> ' + $target + ': ' + $sr.Text + $(if ($sr.Error) { ' | call error: ' + $sr.Error } else { '' }))
    } catch { Log ('Cleanup 4/6 ERROR: wpr -stop: ' + $_.Exception.Message) }
    try {
      if (-not $recordingStopSucceeded) {
        $cancelAttempted = $true
        $cr = Invoke-Native $wprExe @('-cancel', '-instancename', $inst)
        $cancelSucceeded = ($cr.Code -eq 0)
        Log ('Cleanup 5/6: wpr -cancel (own instance ' + $inst + ') exit ' + (Code-Text $cr.Code) + ': ' + $cr.Text)
      } else { Log 'Cleanup 5/6: no cancel needed.' }
    } catch { Log ('Cleanup 5/6 ERROR: wpr -cancel: ' + $_.Exception.Message) }
  } elseif ($startAttempted) {
    # wpr -start failed. The own instance is checked directly. The instance name is unique to this run, so a
    # cancel with it cannot reach another WPR instance or ETW session.
    try {
      Log 'Cleanup 4/6: wpr -start failed, no stop.'
      $ownStart = Get-WprInstanceState $inst 'after failed start'
      if ($ownStart -ne 'not-recording' -or $ownCand.Count -gt 0) {
        $cancelAttempted = $true
        $cr = Invoke-Native $wprExe @('-cancel', '-instancename', $inst)
        $cancelSucceeded = ($cr.Code -eq 0)
        Log ('Cleanup 5/6: own instance state ' + $ownStart + ', own candidate sessions ' + $ownCand.Count + '; wpr -cancel (own instance ' + $inst + ' only) exit ' + (Code-Text $cr.Code) + ': ' + $cr.Text)
      } else {
        Log 'Cleanup 5/6: no cancel. Own instance is not recording and no new own candidate session exists.'
      }
    } catch { Log ('Cleanup 4-5/6 ERROR: start failure check: ' + $_.Exception.Message) }
  } else {
    Log 'Cleanup 4-5/6: no recording was attempted.'
  }

  # Cleanup 6/6: three independent postconditions, reported separately.
  #   a) own WPR instance: wpr -status -instancename must give 'not-recording'.
  #   b) NT Kernel Logger: must be 'stopped'.
  #   c) logman session diff: 'cleared' (own sessions identified after the start, none left), 'left' (one or more
  #      still present) or 'unverified' (no own session identified, or list not readable). 'unverified' is not
  #      cleanup evidence; a) and b) are the cleanup evidence then.
  try { if ($startAttempted) { $ownAfter = Get-WprInstanceState $inst 'after cleanup' } else { $ownAfter = 'not-recording' } }
  catch { Log ('Cleanup 6/6 ERROR: own instance check: ' + $_.Exception.Message) }
  try { $nklAfter = Get-NklState 'after cleanup' } catch { Log ('Cleanup 6/6 ERROR: kernel logger check: ' + $_.Exception.Message) }
  try {
    if (-not $startAttempted) { $logmanDiff = 'not applicable' }
    elseif ($ownCand.Count -eq 0) { $logmanDiff = 'unverified (no own session name identified after the start)' }
    else {
      $sessEnd = Get-EtwSessions
      if (-not $sessEnd.Ok) { $logmanDiff = 'unverified (session list not readable)' }
      else {
        $ownLeft = @($ownCand | Where-Object { $sessEnd.Names -contains $_ })
        if ($ownLeft.Count -gt 0) { $logmanDiff = 'left' } else { $logmanDiff = 'cleared' }
      }
    }
  } catch { $logmanDiff = 'unverified (check failed)'; Log ('Cleanup 6/6 ERROR: session check: ' + $_.Exception.Message) }
  Log ('Cleanup 6/6 a) own WPR instance: ' + $ownAfter)
  Log ('Cleanup 6/6 b) NT Kernel Logger: ' + $nklAfter)
  Log ('Cleanup 6/6 c) logman session diff: ' + $logmanDiff + '; identified after start: ' + $(if ($ownCand.Count) { $ownCand -join ', ' } else { 'none' }) + '; still present: ' + $(if ($ownLeft.Count) { $ownLeft -join ', ' } else { 'none' }))
  $cleanupSucceeded = $affinityRestored -and $loadProcessGone -and ($ownAfter -eq 'not-recording') -and ($nklAfter -eq 'stopped') -and ($logmanDiff -ne 'left')
  Log ('Cleanup 6/6: affinityRestored ' + $affinityRestored + ', loadProcessGone ' + $loadProcessGone + ', stop ' + $recordingStopSucceeded + ', cancelAttempted ' + $cancelAttempted + ', cancelSucceeded ' + $cancelSucceeded + ', cleanupSucceeded ' + $cleanupSucceeded)
  if (-not $cleanupSucceeded -and $startAttempted) { Log ('WARN: cleanup not confirmed. Check manually: wpr -status -instancename ' + $inst + ' ; logman query -ets') }
}

# ---------- 6. Result (fixed before xperf; nothing after this line changes it) ----------
if ($recordingStopSucceeded -and $target -eq $etl -and (Test-Path -LiteralPath $etl -PathType Leaf)) {
  $etlValidated = ((Get-Item -LiteralPath $etl).Length -gt 0)
}
$captureSucceeded = $recordingStarted -and $loadSucceeded -and $recordingStopSucceeded -and $etlValidated
$result = $(if ($captureSucceeded -and $cleanupSucceeded) { 'OK' } elseif ($captureSucceeded) { 'CAPTURE_OK_CLEANUP_UNCONFIRMED' } else { 'FAILED' })
foreach ($e in @($etl, $etlFail)) {
  if (Test-Path -LiteralPath $e -PathType Leaf) { Log ('ETL: ' + $e + ', ' + (Get-Item -LiteralPath $e).Length + ' bytes') }
}
foreach ($k in $script:phase.Keys) { Log ('Phase ' + $k + ': ' + $script:phase[$k]) }
if ($script:markerFailures -gt 0) {
  Log ('markerFailures ' + $script:markerFailures + ': some markers can be missing in the ETL. Use the QPC values above as time reference.')
}
Log ('recordingStarted ' + $recordingStarted + ', loadSucceeded ' + $loadSucceeded + ', recordingStopSucceeded ' + $recordingStopSucceeded + ', etlValidated ' + $etlValidated + ', markerFailures ' + $script:markerFailures)
Log ('captureSucceeded ' + $captureSucceeded + ', cleanupSucceeded ' + $cleanupSucceeded + ' (own instance ' + $ownAfter + ', kernel logger ' + $nklAfter + ', logman diff ' + $logmanDiff + ')')
Log ('Result ' + $result)
if ($result -eq 'CAPTURE_OK_CLEANUP_UNCONFIRMED') { Log ('WARN: the ETL is kept, but cleanup is not confirmed. Check manually: wpr -status -instancename ' + $inst + ' ; logman query -ets') }

# ---------- 7. Optional xperf text output (only if captureSucceeded; cannot change any status) ----------
if (-not $cleanupSucceeded -and $captureSucceeded) { Log 'NOTE: xperf runs on the captured ETL although cleanup is not confirmed (see WARN above).' }
if ($captureSucceeded -and $xperf) {
  foreach ($a in @('tracestats', 'dumper')) {
    try {
      $outFile = Join-Path $run ('pmc-cal-' + $a + '.txt')
      $xr = Invoke-Native $xperf @('-i', $etl, '-o', $outFile, '-a', $a)
      $sz = $(if (Test-Path -LiteralPath $outFile -PathType Leaf) { (Get-Item -LiteralPath $outFile).Length } else { -1 })
      Log ('xperf ' + $a + ' exit ' + (Code-Text $xr.Code) + ', output bytes ' + $sz + ': ' + (Shorten $xr.Text 2000) + $(if ($xr.Error) { ' | call error: ' + $xr.Error } else { '' }))
    } catch { Log ('xperf ' + $a + ' ERROR: ' + $_.Exception.Message) }
  }
  Log 'NOTE: tracestats and dumper output is a first look only. It does not prove that PMC values are decoded.'
} elseif ($captureSucceeded) {
  Log 'xperf not found: no text output.'
} else {
  Log 'xperf skipped: capture did not succeed.'
}
if ($wpa) { Log ('WPA installed: ' + $wpa + '. Not run. This script does not verify that PMC values are decoded in the ETL.') }
Log 'Counter data presence is NOT proven by wpr -start success. Verify it in the ETL (analysis rules 1 to 7).'
Log ('Done. Send pmc-cal-log.txt and load-info.txt from ' + $run)