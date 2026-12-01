# pmc-analiz.ps1 - read-only analysis of dumper.txt (xperf -a dumper). Writes two CSV files into the run folder.
# No frequency calculation. PowerShell 5.1.
param(
  [string]$Dir = "$env:USERPROFILE\Desktop\pmc-kalibrasyon\run-20261201-115623-480-b3641361",
  [int]$Cpu = 2,
  [int64]$Tid = 6164
)
$f = Join-Path $Dir 'dumper.txt'
$csvCpu = Join-Path $Dir ('cpu' + $Cpu + '-pmc.csv')
$csvTid = Join-Path $Dir ('tid' + $Tid + '-intervals.csv')
$info = New-Object 'System.Collections.Generic.List[string]'
$rowsCpu = New-Object 'System.Collections.Generic.List[string]'
$rowsTid = New-Object 'System.Collections.Generic.List[string]'
$rowsCpu.Add('ts_us,new_tid,old_tid,instr,cycles,d_instr,d_cycles')
$rowsTid.Add('in_us,out_us,cpu_in,cpu_out,dur_us,instr_in,cycles_in,instr_out,cycles_out')
$pend = $null; $paired = 0; $pmcNoCsw = 0; $mismatch = 0; $cswNoPmc = 0; $cswNoPmcMax = -1
$last = @{}; $dec = @{}; $tidCpu = @{}; $open = $null; $onUs = 0L; $migr = 0
foreach ($line in [IO.File]::ReadLines($f)) {
  $t = $line.TrimStart()
  if ($t.StartsWith('Mark,') -or $t.StartsWith('PmcCorruptionStatus,')) {
    if ($t -notmatch '^\w+,\s+TimeStamp') { $info.Add($t) }
    continue
  }
  if ($t.StartsWith('Pmc,')) {
    $a = $t.Split(',')
    if ($a[1].Trim() -notmatch '^\d+$') { continue }
    if ($pend) { $pmcNoCsw++ }
    $pend = @([int64]$a[1].Trim(), [int64]$a[2].Trim(), [int64]$a[3].Trim(), [int64]$a[4].Trim())
    continue
  }
  if (-not $t.StartsWith('CSwitch,')) { continue }
  $a = $t.Split(',')
  if ($a[1].Trim() -notmatch '^\d+$') { continue }
  $ts = [int64]$a[1].Trim(); $new = [int64]$a[3].Trim(); $old = [int64]$a[9].Trim(); $c = [int]$a[16].Trim()
  $pmc = $null
  if (-not $pend) { $cswNoPmc++; if ($ts -gt $cswNoPmcMax) { $cswNoPmcMax = $ts } }
  elseif ($pend[0] -ne $ts -or $pend[1] -ne $new) { $mismatch++ }
  else { $paired++; $pmc = $pend }
  $pend = $null
  if ($pmc) {
    $di = ''; $dc = ''
    if ($last.ContainsKey($c)) {
      $p = $last[$c]; $di = $pmc[2] - $p[0]; $dc = $pmc[3] - $p[1]
      if ($di -lt 0 -or $dc -lt 0) { $dec[$c] = 1 + [int]$dec[$c] }
    }
    $last[$c] = @($pmc[2], $pmc[3])
    if ($c -eq $Cpu) { $rowsCpu.Add((@($ts, $new, $old, $pmc[2], $pmc[3], $di, $dc)) -join ',') }
  }
  # On-CPU intervals of $Tid from CSwitch only: in = New TID, out = Old TID.
  if ($old -eq $Tid -and $open) {
    if ($open[1] -ne $c) { $migr++ }
    $onUs += $ts - $open[0]
    $io = ''; $co = ''; if ($pmc) { $io = $pmc[2]; $co = $pmc[3] }
    $rowsTid.Add((@($open[0], $ts, $open[1], $c, ($ts - $open[0]), $open[2], $open[3], $io, $co)) -join ',')
    $open = $null
  }
  if ($new -eq $Tid) {
    $tidCpu[$c] = 1 + [int]$tidCpu[$c]
    $ii = ''; $ci = ''; if ($pmc) { $ii = $pmc[2]; $ci = $pmc[3] }
    $open = @($ts, $c, $ii, $ci)
  }
}
Set-Content -LiteralPath $csvCpu -Value $rowsCpu.ToArray() -Encoding ASCII
Set-Content -LiteralPath $csvTid -Value $rowsTid.ToArray() -Encoding ASCII
'Paired Pmc+CSwitch (same ts, Pmc.ThreadID = New TID): ' + $paired
'Pmc without CSwitch: ' + $pmcNoCsw + ', pairing mismatch: ' + $mismatch
'CSwitch without Pmc: ' + $cswNoPmc + ', last such ts_us: ' + $cswNoPmcMax
'Counter decreases per CPU: ' + $(if ($dec.Count) { ($dec.Keys | Sort-Object | ForEach-Object { "cpu$_=" + $dec[$_] }) -join ' ' } else { 'none' })
"TID $Tid switch-ins per CPU: " + (($tidCpu.Keys | Sort-Object | ForEach-Object { "cpu$_=" + $tidCpu[$_] }) -join ' ')
"TID $Tid on-CPU total us: $onUs, intervals: $($rowsTid.Count - 1), in/out on different CPU: $migr"
"CPU $Cpu rows: $($rowsCpu.Count - 1) -> $csvCpu"
"TID $Tid intervals -> $csvTid"
'Mark and PmcCorruptionStatus events:'
$info