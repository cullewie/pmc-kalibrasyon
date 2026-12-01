# pmc-analiz2.ps1 - read-only. Reads cpu2-pmc.csv (from pmc-analiz.ps1). Sums per phase and owner. No ratios.
# Interval (row i-1 .. row i] on CPU 2 is assigned to old_tid of row i (attribution hypothesis under test).
param(
  [string]$Dir = "$env:USERPROFILE\Desktop\pmc-kalibrasyon\run-20261201-115623-480-b3641361",
  [int64]$Tid = 6164
)
# Phase windows in trace microseconds (dumper TimeStamp). 'load' lies fully inside the load loop (QPC mapping +-0.9 ms).
$phases = @(
  @('idle1', 277705, 3284035),
  @('load', 4458000, 14456800),
  @('idle2', 14650000, 17550000)
)
$rows = @(Import-Csv -LiteralPath (Join-Path $Dir 'cpu2-pmc.csv'))
$acc = @{}; $str = @{}; $oth = @{}; $adjOk = 0; $adjBad = 0
for ($i = 1; $i -lt $rows.Count; $i++) {
  $a = $rows[$i - 1]; $b = $rows[$i]
  $t0 = [int64]$a.ts_us; $t1 = [int64]$b.ts_us; $own = [int64]$b.old_tid
  if ([int64]$a.new_tid -eq $own) { $adjOk++ } else { $adjBad++ }
  $cat = $(if ($own -eq $Tid) { 'tid' + $Tid } elseif ($own -eq 0) { 'idle(0)' } else { 'other' })
  foreach ($ph in $phases) {
    if ($t0 -ge $ph[1] -and $t1 -le $ph[2]) {
      $k = $ph[0] + '|' + $cat
      if (-not $acc.ContainsKey($k)) { $acc[$k] = @(0L, 0L, 0L, 0L) }
      $v = $acc[$k]; $v[0]++; $v[1] += $t1 - $t0; $v[2] += [int64]$b.d_instr; $v[3] += [int64]$b.d_cycles
      if ($ph[0] -eq 'load' -and $cat -eq 'other') { $oth[$own] = [int64]$oth[$own] + ($t1 - $t0) }
    } elseif ($t0 -lt $ph[2] -and $t1 -gt $ph[1]) { $str[$ph[0]] = 1 + [int]$str[$ph[0]] }
  }
}
"CPU2 rows: $($rows.Count); adjacency (new_tid of row i = old_tid of row i+1): ok $adjOk, bad $adjBad"
foreach ($ph in $phases) {
  "Phase $($ph[0]) [$($ph[1]) .. $($ph[2]) us], length $($ph[2] - $ph[1]) us, intervals crossing the edge (not counted): $([int]$str[$ph[0]])"
  foreach ($cat in @(('tid' + $Tid), 'idle(0)', 'other')) {
    $k = $ph[0] + '|' + $cat
    if ($acc.ContainsKey($k)) { $v = $acc[$k]; '  {0,-9} n={1,6}  us={2,10}  instr={3,14}  cycles={4,14}' -f $cat, $v[0], $v[1], $v[2], $v[3] }
    else { '  {0,-9} none' -f $cat }
  }
}
'Load phase, other owners on CPU2 (tid: us): ' + (($oth.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10 | ForEach-Object { "$($_.Key): $($_.Value)" }) -join ', ')