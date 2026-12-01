# PMC kalibrasyonu: TotalCycles, AMD Ryzen 7 9800X3D, HVCI etkin

Tek bir kalibrasyon kaydı (2026-12-01). Amaç: VBS/HVCI etkinken WPR donanım sayaçlarının (PMC) veri üretip
üretmediğini ve `TotalCycles` sayacının bu işlemcide neyi saydığını deneysel olarak incelemek.
Sonuç bir teşhis değil, bu kayda ait ölçüm kanıtıdır.

## Sistem

| Alan | Değer |
|---|---|
| CPU | AMD Ryzen 7 9800X3D (AMD64 Family 26 Model 68 Stepping 0 = Family 1Ah, Model 44h), 16 LP |
| PBO | Açık (kullanıcı beyanı) |
| Windows | Windows 11 Pro 26H2, build 26300.10075 |
| VBS / HVCI | VBS status 2, SecurityServicesRunning 2 (HVCI) |
| WPR | 10.0.26100 (system32) |
| QPC | 10 MHz |

## Yöntem

- `pmc-kalibrasyon.ps1` (v3): WPR profili `pmc-cal.wprp`, `Strict="true"`, sayaçlar `TotalCycles` ve
  `InstructionRetired`, yalnızca `CSwitch` olayında. Benzersiz WPR instance adı (`PmcCal-b3641361`).
- Sıra: 3 s boşta, 10 s tek thread'li yük (süreç affinity'si LP 2 = 0x4), 3 s boşta. Marker'lar ve QPC damgaları.
- Analiz: `xperf -a dumper` çıktısı (`dumper.txt`) üzerinde `pmc-analiz.ps1` ve `pmc-analiz2.ps1`.
- Bağımsız çapraz kontrol: HWiNFO 8.61, 500 ms, aynı yük (LP 2'ye sabitli, 20 s), WPR kaydı yok.

## Bulgular

| # | Bulgu | Kanıt |
|---|---|---|
| 1 | HVCI etkinken PMC verisi toplanıyor. | 50218 `Pmc` olayı, değerler sıfırdan farklı. Lost events 0, lost buffers 0. |
| 2 | `Pmc` olayı aynı zaman damgalı `CSwitch` olayının hemen önünde; `Pmc.ThreadID` = New TID. | 50218/50218 eşleşme, 0 uyumsuzluk. Pmc'siz 137 CSwitch yalnızca `FirstReliableCSwitchEventTimeStamp` (28480 µs) ve öncesinde. |
| 3 | Sayaç değerleri CPU başına kümülatif. | 16 CPU'da hiç azalma yok. Thread başına sayım değil (0.75 s yaşamış thread'de 8.4×10⁹ komut). |
| 4 | Yük TID'si (6164) yalnızca LP 2'de çalıştı. | 644/644 giriş CPU 2'de, migrasyon 0. |
| 5 | Ardışık iki CSwitch arasındaki sayaç farkı ikinci olayın `OldThreadId` thread'ine aittir (hipotez). | CPU 2 zinciri 7252/7252 tutarlı. Yükte TID 6164: 2.19×10¹¹ komut / 9.95 s; boşta Idle: ~1.3×10⁷ komut / ~3 s. Bu kayıtta veriyle tutarlı; genel kanıt değil. |
| 6 | Yük penceresinde TID 6164 on-CPU süresi (CSwitch aralıkları): 9952.4 ms / 9998.8 ms. | `TotalProcessorTime` 9578 ms; yaklaşık %4 düşük. |
| 7 | **TotalCycles / on-CPU süresi = 5420.4 MHz** (yük, TID 6164). IPC 4.067. | `pmc-analiz2-output.txt` |
| 8 | **HWiNFO: Core 1 T0 Effective Clock ortalaması 5423.6 MHz** (41 örnek, 5420.3–5425.5), Core 1 Clock 5425.0 MHz, çarpan 54.25, BCLK 100.0 MHz. | `hwinfo-load.csv` |
| 9 | Fark −3.2 MHz (−%0.06). | |
| 10 | `TotalCycles` durdurulmuş (halted) döngüleri saymıyor gibi görünüyor. | Idle thread aralıklarında 8.3–9.2 MHz eşdeğeri. |

Yorum: Bu kayıtta `TotalCycles`, sabit 4700 MHz'lik bir referans sayaç gibi değil, gerçek çekirdek saatinde
ilerleyen ve CPU durduğunda saymayan bir döngü sayacı gibi davranıyor. Trace başlığındaki `CPU Speed: 4700 MHz`
nominal bir değerdir, ölçüm değildir.

## Sınırlar

- Tek kayıt, tek thread'li ve %100 CPU kullanan yük. Kısmi yükte ve C-state geçişli yüklerde doğrulanmadı.
- `OldThreadId` ataması belgelenmiş bir kural değil; yalnızca bu kayıtta test edildi.
- `PmcCorruptionStatus` olaylarında (16 CPU, kaynak 25 ve 19) `LastGoodTimestampQpc = 0`. Anlamı belgelenmemiş;
  bundan sonuç çıkarılmadı.
- −3.2 MHz farkın nedeni belirlenmedi.
- Kalibrasyon, herhangi bir güç planı veya EPP ayarının performansa etkisini kanıtlamaz.

## Zaman eşlemesi

Dumper zaman damgası (µs, trace başlangıcından) ile QPC arasındaki ofset, marker'ları yazan `wpr.exe` süreçlerinin
`P-Start`/`P-End` zamanlarıyla ±0.9 ms'ye daraltıldı. Yük döngüsü: 4456273–4457989 µs ile 14456868–14458584 µs arası.
Analizde kullanılan güvenli pencere: 4458000–14456800 µs.

## Dosyalar

| Dosya | İçerik |
|---|---|
| `pmc-cal.wprp` | Kullanılan WPR profili (File + Memory) |
| `pmc-kalibrasyon.ps1` | Kayıt betiği v3 |
| `pmc-cal-log.txt`, `load-info.txt` | Kayıt log'u, yük sürecinin PID/TID/QPC bilgileri (redakte) |
| `tracestats.txt` | `xperf -a tracestats` çıktısı (redakte) |
| `dumper.redacted.txt` | `xperf -a dumper` çıktısının filtrelenmiş ve redakte edilmiş hali |
| `pmc-analiz.ps1`, `pmc-analiz-output.txt`, `cpu2-pmc.csv`, `tid6164-intervals.csv` | Eşleşme, monotonluk ve TID aralık analizi |
| `pmc-analiz2.ps1`, `pmc-analiz2-output.txt` | Faz ve sahip bazında toplamlar |
| `hwinfo-load.csv` | HWiNFO bağımsız ölçümü (Türkçe sütun adları, `;` ayırıcı) |
| `SHA256SUMS.txt` | Bu repodaki dosyaların SHA-256 değerleri (README ve kendisi hariç) |
| `SHA256SUMS.original.txt` | Redaksiyon öncesi orijinal dosyaların SHA-256 değerleri (köken kaydı) |

Bütünlük kontrolü (Linux): `tr -d '\r' < SHA256SUMS.txt | sed 's/^\(.*\)  /\L\1  /' | sha256sum -c -`

## Gizlilik ve redaksiyon

- **`pmc-cal.etl` ve orijinal `dumper.txt` bu repoda yok.** ETL ikili bir dosya; SID, kullanıcı adı, süreç
  listesi, komut satırları, yüklü modüller ve ağ arayüzü bilgisi içerir ve güvenli biçimde redakte edilemez.
  Orijinaller sahibinde saklanıyor. Orijinal SHA-256 değerleri `SHA256SUMS.original.txt` içinde
  (`pmc-cal.etl`: `BE5F15A21DD07ACE1FFC0361FF3068C8D9A90580359F845819853A0FC47B20B9`).
- `dumper.redacted.txt`: yalnızca `CSwitch`, `Pmc`, `Mark` ve `PmcCorruptionStatus` satırları tutuldu.
  Süreç, modül, komut satırı, dosya sürümü, ağ arayüzü (MAC dahil) ve sembol satırları çıkarıldı.
  `Idle`, `System`, `powershell.exe` ve `wpr.exe` dışındaki süreç adları tutarlı takma adlarla değiştirildi
  (`proc001.exe` …). PID, TID, CPU ve sayaç değerleri değişmedi.
- Metin dosyalarında kullanıcı adı `<user>`, kullanıcı SID'i `S-1-5-21-0-0-0-1000` ile değiştirildi.
- Redakte edilmiş dumper üzerinde analiz yeniden çalıştırıldı; sonuçlar orijinalle birebir aynı
  (50218 eşleşme, 0 uyumsuzluk, 137 Pmc'siz CSwitch, 0 azalma, CPU 2'de 7253 satır, TID 6164 için 644 giriş,
  10129154 µs). `pmc-analiz.ps1` `dumper.txt` adını bekler; dosyayı bu adla kopyalayarak çalıştırın.
