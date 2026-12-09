# fakedAMFI — AMFIPresence.kext di mesin ini

Sumber: https://github.com/awesomenull-dev/fakedAMFI @ `f9d3aff7d3c3cbe13b46ce31953c53b12944d4e4`
Lisensi MIT. Salinan sumber ada di `AMFIPresence/`, hasil build di `build/AMFIPresence.kext`
(`com.awesomenull.fakedamfi` 1.0.0).

## Kenapa perlu

Mesin ini boot dengan `amfi=0x80 amfi_get_out_of_my_way=0x1` (wajib untuk stack GPU/kext yang
dipatch) dan `csr-active-config` dengan bit kext-signing dimatikan. Di kondisi itu AMFI men-set
`tccEntitlementHardening = 0`, jadi `tccd` **tidak menampilkan dialog izin sama sekali** (Camera,
Microphone, Screen Recording) — bukan menolak, hanya diam. Itu yang membuat enrollment Glance gagal
tanpa pesan.

AMFIPresence meng-hook `ConfigurationSettings::enforceTCCEntitlementHardening()` supaya AMFI kembali
melaporkan hardening TCC aktif.

**Koreksi penting (diukur 2026-12-05).** Flag hardening itu ternyata bukan satu-satunya penghalang.
Selama `amfi=0x80` ada di boot-args, setiap biner non-Apple ditandai kernel sebagai
`CS_PLATFORM_BINARY` tanpa `CS_ADHOC` (terbukti: biner ad-hoc kosong hasil `clang` + `codesign -s -`
juga dapat `flags=0x26000001`). Dengan tanda itu tccd menulis
`CS_PLATFORM_BINARY set but not AppleSigned; prompt policy is Deny` lalu menutup permintaan sebagai
`authValue=1 authReason=5` — **dialog tetap tidak muncul** meski kext ini termuat dan mengaku
"hardening restored". Ini juga menimpa app lain (mis. `1401.app` untuk Screen Recording).

Yang tetap bekerja adalah grant TCC yang sudah tercatat: baris dengan csreq yang cocok dikembalikan
`authValue=2` walaupun policy Deny. Praktisnya: app yang sudah pernah diizinkan (atau di-toggle di
System Settings) jalan normal; app baru tidak akan pernah dapat dialog.

Jalan keluar lain — `AMFIPass.kext` **tanpa** `amfi=0x80`/`amfi_get_out_of_my_way=0x1` — sudah dicoba
dua kali (2026-12-05 dan 2026-12-06) dan **tidak sampai login**. Uji 2026-12-06 membuktikan
mekanismenya: kext termuat, tetapi library validation tetap menolak `NVMTLDriver.bundle`. Jangan
diulang tanpa mekanisme LV lain; lihat dua bagian insiden di bawah.

## Build

```bash
cd driver/fakedamfi
make deps          # sekali: clone Lilu + MacKernelSDK ke deps/
make               # -> build/AMFIPresence.kext (codesign ad-hoc)
```

Cukup Command Line Tools; tidak butuh Xcode. `deps/` sengaja tidak disimpan di repo.

## Status pemasangan

| | |
|---|---|
| Baseline aktif (2026-12-06) | `amfi=0x84 amfi_get_out_of_my_way=0x1` + `AMFIPresence.kext` `Enabled=true`; boot 08:57 lolos `checkup.sh` (GPU, Glance, 0 laporan WindowServer). `0x04` tidak mengubah penandaan, jadi perilaku TCC sama dengan `0x80` |
| `AMFIPass.kext` | file tetap ada di `EFI/OC/Kexts/`, `Enabled=false`, **dan dikunci `MaxKernel=24.99.99`** sehingga OpenCore tidak akan meng-inject-nya di macOS 26 (kernel 25.x) walau entri itu tidak sengaja diaktifkan |
| boot-args | tanpa `-amfipassbeta`; sisanya (nvaccel, nvrm*, itlawdl*, alcid, …) tidak berubah |
| ESP | `/Volumes/NO NAME` (disk0s1) |
| salinan audit | `efi/oc/config.plist` identik dengan `EFI modifikasi/OC/config.plist` |

## Lab bitmask AMFI (`lab.sh`) — jalur yang belum pernah dicoba

AMFIPass tidak bisa disalin: binernya di-obfuscate Hikari (`HikariFunctionWrapper`, `EncryptedString`)
dan repo sumbernya sudah 404, jadi satu-satunya yang bisa dipakai dari proyek itu adalah **idenya**.
Idenya, menurut tabel bitmask yang dibongkar OCLP (`datasets/amfi_data.py`):

| Bit | Nama | Efek |
|---|---|---|
| `0x02` | AMFI_ALLOW_INVALID_SIGNATURE | kurangi penegakan tanda tangan |
| `0x04` | AMFI_LV_ENFORCE_THIRD_PARTY | **jangan** tandai biner eksternal sebagai platform binary |
| `0x80` | AMFI_ALLOW_EVERYTHING | matikan penegakan sig + library validation (alias `amfi_get_out_of_my_way=0x1`) |

Catatan OCLP: `0x80` "breaks TCC support in OS (ex. Camera, Microphone, etc prompts)". Itu persis gejalan
di mesin ini — dan berarti ada mask yang belum pernah dicoba: **tetap `0x80`, tambah `0x04`**
(`amfi=0x84`). Kalau bit itu yang menentukan penandaan platform-binary, prompt TCC kembali tanpa
patch kernel sama sekali.

```bash
./lab.sh status                  # mask boot ini, probe csflags, crash WindowServer, grant
./lab.sh lv                      # status hook LV yang dipublikasikan kext (1.2.0) ke IORegistry
./lab.sh set nomark              # tulis ke config repo saja (belum ke ESP)
./lab.sh set nomark --apply      # tulis ke ESP + verifikasi, untuk boot berikutnya
./lab.sh set lv-on --apply --force   # HANYA setelah ./lab.sh lv melaporkan lv-amfi-30 ok
./lab.sh restore --apply         # kembali ke baseline yang terbukti
```

`lab.sh probe` meng-compile `csflags.c` dan mencetak flag code-signing proses itu sendiri. Ukurannya
objektif: `verdict: platform-binary-tagged` = tccd akan menolak prompt; `normal third-party` = tccd
akan bertanya. Jalankan `status` setelah setiap reboot; protokol lengkapnya di `driver/BATASAN.md`.

Hasil 2026-12-06: `nomark` (0x84) boot bersih tetapi probe tetap `PLATFORM_BINARY` → `0x04` tidak
berpengaruh di 25.6.0; `amfi-on` (`0x2` + dua switch local-signing + AMFIPass) **gagal** dan tidak
sampai login (bukti di bagian insiden di bawah). Sisa yang belum diukur: `no-outofway` dan `sig-lite`,
keduanya tetap ber-`0x80`-atau-lebih-longgar dan karena itu tidak akan menghidupkan prompt TCC.

## Insiden 2026-12-05 (kenapa ada `driver/efi-sync.sh`)

Setelah edit pertama, config di ESP berubah **5 menit kemudian** (08:19 vs 08:14): `AMFIPresence`
dipindah ke urutan terakhir dan `AMFIPass` diaktifkan lagi, jadi saat boot kext termuat tetapi
**tidak berefek** karena AMFIPass menang. FAT32 ESP juga tertinggal dalam status *dirty* sehingga
macOS menolak me-mount-nya dan tulisan lama tidak bisa diverifikasi.

Sekarang setiap perubahan ESP lewat `driver/efi-sync.sh` (`check` / `apply` / `verify`) yang
membandingkan salinan repo dengan ESP, menyiram cache (`sync`), dan memverifikasi ulang isi ESP
setelah ditulis. Status menyeluruh: `driver/checkup.sh` (config vs kext termuat, AMFI, GPU, Glance).

Kalau memakai OpenCore Configurator/ProperTree, jangan simpan ulang config setelah `efi-sync.sh
apply` tanpa menjalankan `./efi-sync.sh check` lagi — tool itu bisa mengurutkan ulang daftar kext.

## Verifikasi

```bash
./verify.sh             # cek konfigurasi ESP, boot-args, kext yang termuat
./verify.sh --prompt    # + glance.sh preflight: di bawah amfi=0x80 dialog TIDAK bisa muncul, jadi
                        #   buktinya adalah grant TCC yang tercatat (izin baru lewat System Settings)
```

`verify.sh` keluar 0 hanya kalau kelima lapisan cocok: config ESP, boot-args hidup, kext termuat,
**simbol hook ada di kernel collection**, dan dengan `--prompt` juga grant TCC.

Audit simbol itu yang menggantikan log runtime: `nm` membaca `BootKernelExtensions.kc` yang dipakai
boot ini (~2 detik, tanpa root). Kalau setelah update macOS simbol
`__ZN21ConfigurationSettings30enforceTCCEntitlementHardeningEv` hilang, `verify.sh` langsung FAIL —
tidak perlu menunggu TCC berperilaku aneh.

Peta lengkap batasan → mekanisme: `driver/BATASAN.md`. Setelah `install`, ia memang masih
melaporkan `not loaded` sampai reboot — itu benar, kext baru termuat saat boot.

Catatan: di macOS 26.x `IOLog` dari kext yang di-inject OpenCore tidak masuk unified log, jadi satu-
satunya bukti hook bekerja adalah **dialog izin yang muncul**. `amfipresence=0x4` membuat plugin
hanya melaporkan verdict tanpa mengubah apa pun (mode uji aman).

## Percobaan AMFIPass 2026-12-05: GAGAL — mesin panic

Dicoba: `AMFIPass.kext` (v1.4.1) `Enabled=true`, `AMFIPresence.kext` `Enabled=false`, boot-arg
`amfi=0x80 amfi_get_out_of_my_way=0x1` dihapus, `-amfipassbeta` ditambahkan. Hasilnya panic pada
boot pertama.

Bukti dari boot tersebut:

| | |
|---|---|
| `/Library/Logs/DiagnosticReports` | 5 × `WindowServer-2026-12-05-10*.ips`, semuanya `EXC_CRASH / SIGABRT`, frame teratas `__assert_rtn` → `CoreDisplay_CreateDisplayForCGXDisplayDevice` → `CGXDisplayDriverInitialize` → `WS::Displays::CoreDisplayManager::initialize()`. **Tidak ada** laporan seperti ini di boot sebelumnya. |
| `loginwindow` | `previousStartupWasAPanicOrHardRestart` = 1 pada boot pemulihan |
| `DumpPanic` | tidak menulis berkas panic (x86 + OCLP), jadi stack kernel tidak tersedia |

Penyebab: AMFIPass 1.4.1 dirilis sebelum macOS 26 dan menambal AMFI di kernel dengan pencocokan
simbol yang tidak cocok di kernel 25.6.0; `-amfipassbeta` hanya melewati cek versi, bukan risikonya.
Akibatnya driver display gagal init (WindowServer abort berulang), lalu kernel panic.

Kesimpulan: di mesin ini satu-satunya konfigurasi AMFI yang terbukti stabil adalah
`amfi=0x80 amfi_get_out_of_my_way=0x1` + `AMFIPresence.kext`. Grant TCC yang sudah tercatat
(Camera, Microphone, Accessibility Glance) tetap dihormati di bawah konfigurasi itu, jadi Glance
jalan tanpa dialog.

Config yang panic disimpan sebagai `config.plist.amfipass-panic-20261205` (di repo dan di
`EFI modifikasi/OC`) untuk referensi; jangan dipakai untuk boot.

## Percobaan AMFI-on 2026-12-06: GAGAL — WindowServer abort, tidak sampai login

Dicoba: `amfi=0x2 amfi_unrestricted_local_signing=0x1 pmap_cs_unrestricted_local_signing=0x1`,
`AMFIPass.kext` `Enabled=true` tanpa `MaxKernel`, `AMFIPresence.kext` tetap aktif (33 kext).

| Bukti | Isi |
|---|---|
| `kernelmanagerd` 08:44:23 | `Received kext load notification: com.dhinakg.AMFIPass` → kext **memang termuat** |
| kernel 08:44:31 | `Library Validation failed: Rejecting '/Library/GPUBundles/NVMTLDriver.bundle/...' ... reason: mapping process is a platform binary, but mapped file is not` |
| WindowServer | `WindowServer-2026-12-06-084448.ips` (+`.0002`), `085055.ips` (+`.000`), `085100.ips`: `SIGABRT` di `__assert_rtn` → `CoreDisplay_CreateDisplayForCGXDisplayDevice` |
| boot | 08:44 → 08:50 → 08:51 berhenti sebelum login; pulih 08:57 setelah config `0x84` dikembalikan |

Kesimpulan: penyebabnya bukan "AMFIPass terlalu tua untuk Tahoe" (kext termuat), melainkan patch
library-validation-nya yang tidak mengenai kernel 25.6.0. `pmap_cs_unrestricted_local_signing` juga
tidak menutup jalur `mac_vnode_check_signature` yang dipakai LV. GPU di mesin ini hanya mau jalan
dengan bit `0x80`, dan bit itu yang sekaligus menandai biner pihak ketiga sebagai platform binary.

Config percobaannya disimpan sebagai `efi/oc/config.plist.amfi-on-crash-20261206` (juga
`EFI/OC/configamfipasson.plist` di ESP). `lab.sh set amfi-on` sekarang menolak tanpa `--force`.

## Tambalan library validation (AMFIPresence 1.1.0, 2026-12-06)

AMFIPass dihentikan; penggantinya hook kita sendiri pada satu pintu di kernel:

```c
int mac_file_check_library_validation(struct proc *proc, struct fileglob *fg,
    off_t slice_offset, user_long_t error_message, size_t error_message_size);
```

Fungsi itu yang men-dispatch kebijakan AMFI; kebijakan itulah yang mencetak
`Library Validation failed: Rejecting '/Library/GPUBundles/NVMTLDriver.bundle/...'` lalu mengembalikan
EPERM. AMFIPresence me-route simbol `_mac_file_check_library_validation` (lewat
`KernelPatcher::KernelID`) dan mengembalikan 0, jadi kebijakan tidak pernah dipanggil dan WindowServer
boleh memetakan bundle ad-hoc itu. Penegakan tanda tangan tetap berjalan (`0x02` hanya melonggarkan),
dan karena bit `0x80` tidak dipakai, kernel **tidak** menandai biner pihak ketiga
`CS_PLATFORM_BINARY` — itulah yang seharusnya mengembalikan dialog TCC.

| Boot-arg | Arti |
|---|---|
| `amfipresence=0x1` | TCC hardening saja (default, keadaan sebelum 1.1.0) |
| `amfipresence=0x8` | hook library validation saja |
| `amfipresence=0x10` | sembunyikan `CS_PLATFORM_BINARY` dari `csops`/`csops_audittoken` **hanya untuk biner non-Apple** (tag yang membuat tccd menolak prompt). Biner milik Apple — yaitu yang punya `CS_PLATFORM_PATH` atau `CS_RESTRICT` — dibiarkan apa adanya, dan rute ini *fail closed*: kalau `copyin`/`copyout` tidak bisa di-resolve, tidak ada yang ditambal. Bisa dipakai bersama `0x84` — tidak perlu `0x02`, jadi GPU tetap aman. `0x11` = TCC hardening + rute ini |
| `amfipresence=0x9` | TCC + hook library validation (yang dipakai profil `lv-on`) |
| `amfipresence=0x4` | report-only: tidak memasang apa pun |

Tanpa bit `0x80`, plugin menambahkan mode LV sendiri: tanpa bit itu tidak ada lagi yang membuat
WindowServer bisa memetakan Metal bundle, jadi boot pasti berhenti di inisialisasi display.

Urutan uji — satu reboot per titik, jangan digabung:

| # | boot-args | Yang diuji | Kalau gagal |
|---|---|---|---|
| 1 | `amfi=0x84 amfi_get_out_of_my_way=0x1 amfipresence=0x9` | hook terpasang di kernel tanpa mengubah apa pun yang sudah bekerja (`0x80` sudah mematikan LV, jadi hasilnya harus sama dengan sekarang) | mesin tetap bisa boot; hook tidak dipakai |
| 2 | `amfi=0x2 amfi_unrestricted_local_signing=0x1 pmap_cs_unrestricted_local_signing=0x1 amfipresence=0x9` | GPU jalan **tanpa** `0x80` → biner pihak ketiga tidak ditandai, prompt TCC hidup | **gagal 2026-12-06 09:25:** 5 WindowServer abort, tidak sampai login (config pulang lewat Windows) |

### Hasil kedua titik (2026-12-06)

| | titik 1 (`amfi=0x84`) | titik 2 (`amfi=0x2`) |
|---|---|---|
| kext termuat | ya, `com.awesomenull.fakedamfi (1.1.0)` | ya |
| WindowServer | 0 abort sejak boot | **5 abort** 09:25–09:26, abort di `CoreDisplay_CreateDisplayForCGXDisplayDevice` |
| sampai login | ya | tidak |

Jadi route-nya terpasang dan kernel tidak rusak, tetapi penolakan LV tetap terjadi — karena **fungsi yang
ditambal bukan yang dipakai AMFI untuk menolak**. Yang mencetak penolakan adalah salinan statis milik
AMFI sendiri:

| simbol | alamat | sifat |
|---|---|---|
| `_mac_file_check_library_validation` | `ffffff8000b98f30` | extern — inilah yang di-route kext sekarang |
| `__Z30_file_check_library_validationP4procP8fileglobxxm` | `ffffff8001b7afcc` | internal AMFI, **berdampingan** dengan `ConfigurationSettings::enforceTCCEntitlementHardening` (`ffffff8001b79b19`) yang mencetak `Library Validation failed` |
| `__ZL29file_check_library_validationP4procP8fileglobxxm` | `ffffff8001d1cb01` | internal, modul lain |

Tambalan berikutnya harus mengenai `ffffff8001b7afcc`. Sampai itu ada, `./lab.sh set lv-on` menolak
dengan alasan ini (butuh `--force`).

### 1.2.0 — menambal ketiga fungsi, dan bisa diperiksa sebelum boot berisiko

1.2.0 me-route ketiga simbol sekaligus: `_mac_file_check_library_validation` (kernel) plus dua salinan
privat `__Z30_…` dan `__ZL29_…` di dalam AMFI. Hasil setiap route dipublikasikan, karena kegagalan 09:25
terjadi justru karena tidak ada cara melihat apakah route terpasang:

```bash
./lab.sh lv        # membaca amfipresence-mode / -lv-kernel / -lv-amfi-30 / -lv-amfi-29
```

Kanalnya NVRAM sejak 1.2.1. 1.2.0 memakai `setProperty` pada IOService milik plugin, dan itu **selalu
kosong** (terukur, boot 10:02): Lilu 1.7.3 memanggil `pluginStart()` dari `kern_start()`, yaitu saat kext
dimuat dan **sebelum** IOKit mem-`probe()` personality-nya, jadi `ADDPR(selfInstance)` masih `nullptr`.
Setiap publish menulis ulang semua nilai, sehingga tulisan yang gagal karena NVRAM belum siap akan
dicoba lagi oleh publish berikutnya.

Itu pun belum cukup (boot 10:13, 1.2.1: tetap kosong). Nama variabel biasa terbukti bisa ditulis dari
userland, jadi yang salah adalah **waktu**: `AMFIPresence` dimuat sebelum `IODeviceTree:/options` ada.

Kanal **1.3.5+** tidak bergantung pada rute mana pun: tiga `thread_call` tertunda (5s/20s/60s) yang di-arm
lewat `onPatcherLoadForce`, menulis status ke **dua** tempat — NVRAM (`nvram -p | grep amfipresence-`) dan
properti IOService plugin sendiri (`ioreg -n AMFIPresence`). Kunci `amfipresence-channel` menyebut kanal
mana yang menulis; sejak 1.3.6 setiap `thread_call` membawa jedanya sendiri sebagai parameter, jadi
publish +5s/+20s tidak lagi salah label "+60s". Jadi hasil tiap rute tetap terbaca walaupun tidak satu pun hook terpasang.

Dua kanal sebelumnya terbukti tidak bekerja di 25.6.0 dan jangan diulang: 1.3.3 menulis dari
`pluginStart()` (terlalu awal — `IODeviceTree:/options` belum ada), dan 1.3.4 memakai
`LILU_CUSTOM_IOKIT_INIT` untuk menulis dari `start()` (IOService tetap `!registered, !matched`, jadi
`start()` tidak pernah dipanggil).

1.3.8 (2026-12-07, **gagal boot — restart terus**) menambah `LILU_CUSTOM_IOKIT_INIT` lagi, tapi kali ini
`probe()` selain menulis properti juga **meng-arm `thread_call` saat IOKit masih mem-`probe()`**. Hasilnya
mesin restart sebelum login. 1.3.4 membuktikan `LILU_CUSTOM_IOKIT_INIT` sendiri aman, dan 1.3.7
membuktikan arming dari `init()` aman, jadi yang baru di 1.3.8 adalah arming pada fase matching — jangan
ulangi. 1.3.9 mempertahankan `probe()` hanya untuk dua properti diagnostik:

```bash
ioreg -n AMFIPresence -r -d 1 | grep -E 'ProbeReached|InitRan'
```

`ProbeReached = yes` berarti `probe()` benar-benar dipanggil (satu-satunya entry point yang terbukti jalan
di 25.6.0); `InitRan` menyebut apakah `init()` sempat masuk. Kalau `ProbeReached` ada tetapi
`amfipresence-*` tetap kosong, yang salah adalah penulisan NVRAM dari kernel — bukan pemicunya.

1.4.x membuat pembacaan itu satu perintah dan tidak lagi butuh NVRAM sebagai bukti:

```bash
./lab.sh diag
```

Publisher sekarang meng-arm **tujuh** `thread_call` (5/15/30/45/60/90/120 detik) dari `init()`, jadi
kalau layanan NVRAM baru hidup di tengah boot, percobaan belakangan tetap menulis. Setiap percobaan yang
benar-benar jalan menambahkan satu token ke properti IOService `History` (`+5s,+15s,…`), dan `probe()`
menulis `Armed` berisi jumlah call yang ter-arm. Jadi empat kemungkinan terpisah jelas: `ProbeReached`
kosong = plugin tidak di-probe; `Armed = 0` = `init()` berhenti sebelum arming; `History` kosong tetapi
`Armed > 0` = `thread_call` tidak pernah menyala; `History` terisi tetapi `amfipresence-*` kosong = hanya
penulisan NVRAM dari kernel yang gagal.

Sejak 1.4.3 arming dan pelaporan dipindah ke **atas** semua guard, dan `init()` menandai tahap terakhirnya
(`Stage`: `start` → `guard-pass` → `mode` → `armed=N`). `probe()` menyalin penanda itu, jadi satu boot
cukup untuk tahu apakah `init()` berhenti di guard, atau `thread_call_allocate` mengembalikan null untuk
ketujuh call. Properti `args` memuat nilai `amfi`/`amfi_get_out_of_my_way` yang benar-benar dibaca kernel
plus string `boot-args` mentah, dan `flush` menyebut hasil kanal NVRAM (`nvram=ok`/`write-failed`). Boot
2026-12-07 08:37 (1.4.1) adalah contohnya: `ProbeReached=yes`, `History=direct` (jadi `start()` jalan),
tetapi `Armed=0` dan tidak ada `lv-mode` — arming ada di hilir guard, bukan pemicu yang menggantung.

### 1.5.0 — kenapa plugin ini tidak pernah aktif sama sekali

Boot 08:43 (1.4.3) menjawab semuanya: `args = amfi=0x84 out=0x1 raw=(unreadable)`, Stage=`start`,
Armed=`0`. Kedua boot-arg terbaca benar, jadi yang salah bukan pembacaan boot-arg melainkan
**logika guard**: `amfiBypassRequested()` hanya mengembalikan `true` untuk `bypass && relaxed`, jadi
mask `0x80` tanpa bit `0x02` — konfigurasi yang dipakai mesin ini sejak awal — selalu jatuh ke cabang
"leaving AMFI untouched". Akibatnya tidak ada satu pun boot sejak 1.1.0 yang memasang hook: semua rute,
kanal, dan timer di hilir guard tidak pernah dijalankan, sehingga "hook tidak terpasang" bukan soal
Lilu, `solveSymbol`, atau `thread_call`, melainkan satu kondisi `if` yang salah. 1.5.0 mengubahnya
menjadi `if (bypass)`.

Uji pertamanya sengaja **report-only** (`amfipresence=0x4`): publisher ter-arm, `notePatcherLoad`
melaporkan apakah callback patcher jalan dan `_csops`/`_copyin` ter-resolve, dan tidak ada hook yang
dipasang (rute hanya didaftarkan bila `!reportOnly`). Itu membuktikan aktivasi tanpa risiko kernel yang
tertambal. Semua properti itu ditulis dengan `setProperty` biasa — tidak ada
alokasi timer atau traversal registry di fase matching.

### 1.5.1 — publisher `thread_call` jadi opt-in

Boot pertama 1.5.0 (2026-12-07, sesudah 08:46) **hang sebelum login**: tidak ada panic, tidak ada satu
baris log kernel pun antara shutdown 08:48:02 dan boot 08:51:00, `Previous shutdown cause: 5`, dan ESP FAT
harus di-**repair** berkali-kali hari itu (07:40, 08:09, 08:14, 08:40, 08:46) — tanda power-cycle paksa.

Satu-satunya jalur yang baru dieksekusi di 1.5.0 adalah `scheduleStatusPublish()`: tujuh `thread_call`
(5..120 s) yang callback-nya menulis properti IORegistry + NVRAM pada +5 s, saat boot masih berjalan.
Build yang berhasil boot (1.4.3, 08:43) punya `Armed=0`, jadi jalur itu **belum pernah** teruji di mesin
ini; pola kegagalannya persis 1.3.8 yang meng-arm publisher yang sama dari `probe()`. Karena itu sejak
1.5.1 arming hanya jalan bila ada `amfipresence_diag=1` (`./lab.sh set report-diag --apply`).

Boot biasa sekarang identik dengan 1.4.3 yang terbukti boot: `Stage=publisher-off`, properti `diag=off`,
tanpa timer. `probe()` dan `start()` tetap menerbitkan status seperti biasa, jadi `./lab.sh diag` masih
membaca `ProbeReached`, `Stage`, `args`, dan `History`.

Log OpenCore dinyalakan bersamaan (`Misc → Debug: Target=67`, `LogPath=opencore-2026.txt`) supaya
kegagalan di tahap OC meninggalkan `EFI/OC/opencore-2026.txt` di ESP, bukan tebakan lagi.

### Rencana dua boot — semua data, dua power-cycle

`keepsyms=1` ditambahkan ke boot-args (hanya memperkaya panic log), dan `./collect.sh` mengumpulkan
seluruh bukti satu boot ke `logs/collect-<timestamp>/` tanpa menulis apa pun ke ESP.

**Boot A — profil `answers` (`amfi=0x84` + `amfipresence=0x19`), publisher off.**

```bash
./lab.sh set answers --apply   # reboot
./collect.sh                   # setelah login
```

Yang dijawab sekali jalan: apakah `init()` lolos guard (`stage = mode` → `publisher-off`), `mode = 0x19`,
hasil tiap rute (`lv-kernel`, `lv-amfi-30`, `lv-amfi-29`, `prompt` = `_csops`/`_csops_audittoken`,
`patcher` = symbol `_csops`/`_copyin`), `args`, `flush`, lalu `./lab.sh probe` — masih `PLATFORM_BINARY`
atau sudah `normal third-party` — plus daftar crash/WindowServer sejak boot. Karena `0x80` sudah
mematikan library validation, rute LV inert di sini; yang benar-benar bekerja adalah rute `csops`.

**Boot B — hanya kalau A sudah terkumpul:** `./lab.sh set report-diag --apply` (`0x4` +
`amfipresence_diag=1`) menguji tujuh `thread_call` 5..120 s. Hang di boot ini mengonfirmasi penyebab
kegagalan 1.5.0; kalau sampai login, `History` berisi `+5s,+15s,...` dan jalur itu terbukti aman.

Rollback kapan saja: `./lab.sh restore --apply` (baseline `0x80` + AMFIPass).

1.2.2 (2026-12-07, gagal boot) mencoba mengatasinya dengan kernel thread (`kernel_thread_start`) yang tidur 10 detik lalu
menulis ulang ke NVRAM dan ke IOService plugin. **Hasilnya boot menggantung**: tidak ada file panic,
tidak ada WindowServer abort, mesin berhenti sebelum login. `pluginStart()` dipanggil dari
`kern_start()`, dan membuat thread pada fase itu tidak aman. 1.2.3 membuang thread tersebut dan
kembali ke perilaku 1.2.1 (pelaporan NVRAM hanya saat modul dimuat, sering kosong). Jangan ulangi
pembuatan thread dari `pluginStart()`.

Urutan kerjanya: pasang 1.2.0, boot **`lv-safe` (0x84)** — hook di situ inert, jadi boot aman — lalu baca
`./lab.sh lv`. Kalau `lv-amfi-30 = ok`, baru `./lab.sh set lv-on --apply --force` masuk akal. Kalau tidak,
hasilnya tetap sama dengan sekarang tanpa biaya satu boot gagal.

Dan tujuan praktisnya — memberi izin kamera/mikrofon/screen recording tanpa dialog — **sudah tercapai**
tanpa reboot lewat `driver/tcc/tccgrant.sh`: pada boot `0x84` app uji melaporkan `denied` sebelum
grant dan `status_before=3 request=granted` sesudahnya.

Perintah: `./lab.sh set lv-on --apply` menyiapkan titik 2, `./lab.sh set nomark --apply` kembali ke
titik 1, `./lab.sh restore --apply` ke baseline `0x80`. `verify.sh` sekarang juga mengaudit simbol LV
dan memastikan kext di ESP benar-benar build 1.1.0 (bukan 1.0.0 yang tidak punya hook).

Catatan: `IOLog` kext yang di-inject OpenCore tidak masuk unified log di macOS 26, jadi hasil hook hanya
terlihat dari perilaku (WindowServer hidup + probe `normal third-party`), bukan dari baris log.

## Kill switch & revert

- Boot arg `-amfipresenceoff` → plugin tidak load, sistem kembali ke perilaku tanpa hardening TCC.
- `amfipresence=0x4` → report-only.
- Jangan revert ke AMFIPass di mesin ini (panic, lihat insiden di atas).

### 1.5.2 — hook tidak lagi menyentuh NVRAM

Boot `amfipresence=0x19` pada 1.5.1 (2026-12-07) macet di logo Apple: progress bar tidak bergerak,
tanpa panic, tanpa log kernel. Penyebab yang tersisa setelah publisher dijadikan opt-in adalah
`tryLateStatusFlush()`: fungsi itu memanggil `NVStorage::init()` / `flushStatus()` dari **dalam** hook
`_csops`, `_csops_audittoken`, dan `enforceTCCEntitlementHardening` — jalur yang dipanggil sejak detik
pertama boot. Flush multi-key NVRAM dari konteks itu bisa memblokir.

1.5.2 menghapus semua kerja NVRAM dari hook:

- `tryLateStatusFlush()` dihapus seluruhnya; `wrapCsops`, `wrapCsopsAudit`, `wrapMacFileCheckLV`,
  `wrapFileCheckLV`, dan `wrapEnforceTccHardening` hanya menghitung/mengembalikan nilai.
- Counter `csopsCalls` / `csopsHits` / `csopsStrips` tetap ada sebagai integer biasa (tanpa alokasi,
  tanpa lock, tanpa tulis).
- Status rute dipublikasikan ke registry lewat `publishRegistry()` yang dipanggil dari `probe()` — satu-
  satunya entry point yang terbukti jalan di 25.6.0. NVRAM hanya ditulis oleh `publishEveryChannel()`
  (dari `start()` dan publisher `amfipresence_diag=1`).

Baca hasilnya dengan `ioreg -n AMFIPresence -r -d 1` (`lv-mode`, `lv-kernel`, `lv-amfi-30`,
`lv-amfi-29`, `prompt`, `csops`, `patcher`, `stage`). Verdict TCC tetap diukur dari userland:
`./lab.sh probe` harus melaporkan `normal third-party`.

## Rutin setelah update macOS

Hook memakai nama simbol, jadi update macOS bisa membuatnya gagal **tanpa suara** (tidak crash, hanya
tidak menambal). Setelah setiap update:

```bash
./verify.sh --prompt      # baseline AMFI + preflight grant TCC
../checkup.sh             # config vs kernel, GPU, Glance (satu perintah untuk semuanya)
```

Kalau `verify.sh` tetap 0 dan `preflight` tetap `OK:`, lapisan ini utuh. Kalau tidak, `amfi=0x80`
tetap wajib ada (tanpa itu WindowServer abort di init display) dan grant TCC yang sudah tercatat tetap
dihormati — yang hilang hanyalah kemampuan memberi izin baru, dan itu tidak bisa diperbaiki dari
sisi kext.

## Batas

- Hook berbasis nama simbol (`__ZN21ConfigurationSettings30enforceTCCEntitlementHardeningEv`).
  Biner AMFI tidak ada di disk (ada di kernel collection), jadi keberhasilannya hanya bisa
  dibuktikan saat runtime; kalau gagal ia menulis `failed to hook AMFI configuration settings` dan
  tidak mengubah apa pun.
- Proyek muda (5 commit, diverifikasi di satu mesin — kebetulan macOS 26.7.3, sama dengan mesin ini).
- Klaim "dialog izin muncul lagi" di bagian atas **tidak berlaku** selama `amfi=0x80` masih ada;
  bukti dan penjelasannya ada di bagian koreksi di atas.
- **Tidak ada partisi Recovery macOS** di mesin ini, jadi config yang salah = mesin tidak bisa boot
  dan perbaikannya harus lewat USB/Windows. Sebelum mengubah `config.plist` atau kext, pastikan ada
  salinan EFI di USB yang bisa dipakai boot; `driver/efi-sync.sh apply` hanya menyentuh ESP, bukan
  USB.
- `NMAppFree.kext` (perbaikan Widevine/DRM Chrome) **tidak** dipasang: Chrome tidak ada di mesin ini
  dan mekanismenya justru melonggarkan hardening Mach IPC untuk semua app non-sistem.

## 1.6.0 — rute LV tidak lagi dipaksa di bawah `0x80` (boot panik 2026-12-07 10:07)

Boot `amfi=0x84 amfipresence=0x19 -v` pada 1.5.2 panic beberapa detik setelah kernel diambil alih.
Bukti yang ada habis di situ:

- `opencore-2026-12-07-030709.txt` (ESP) berakhir normal: prelink `AMFIPresence.kext v1.5.2` Success,
  `EB|LOG:EXITBS:START` 2026-12-07T03:07:14 (= 10:07 WIB). Tidak ada error OpenCore.
- Tidak ada `*.panic` di `/Library/Logs/DiagnosticReports`, `nvram -p` tidak punya variabel panic, dan
  kernel tidak bisa menulis NVRAM di mesin ini (`nvram=init-failed`), jadi panic tidak pernah tersimpan.
- Boot aktif sesudahnya kembali ke EFI aman (`amfi=0x80`), jadi tidak ada state yang tertinggal.

Satu-satunya variabel baru pada boot itu: `0x19` adalah **boot pertama yang benar-benar memasang hook**
(0x84 + `amfipresence=0x19` = TCC + LV + Prompt). `0x19` memaksa tiga patch tambahan yang tidak dibutuhkan
mask itu: `_mac_file_check_library_validation` di kernel serta `__Z30_...`/`__ZL29_...` di dalam AMFI.
`0x80` sudah mematikan library validation sebelum hook mana pun ada, jadi hasilnya nol untuk GPU.

1.6.0 membuang kerja yang sia-sia itu: bila mask memuat `0x80`, bit `ModeLV` diabaikan (dicatat sebagai
`lv-mode = skipped`) dan hanya TCC/Prompt yang dipasang. Perilaku untuk boot `0x80`/`0x84` tidak berubah.

Boot bisect berikutnya: profil `prompt-on` (`amfipresence=0x11` = TCC + Prompt) — rute yang dituju
(tccd membaca `CS_PLATFORM_BINARY` lewat `csops`), tanpa patch LV sama sekali.

## 1.6.1 — akar panic ditemukan: `strncpy` fortified yang tidak cocok ukuran buffer

Panic `2026-12-08` (foto layar) memberi data yang menentukan:

```
com.awesomenull.fakedamfi (1.6.0) ... AMFIPresencePlugin::initEv + 0xb7f
kernel_task, uptime 1.019 s, boot-args: amfi=0x84 amfipresence=0x11
Panic diags file unavailable, panic occurred prior to initialization
```

Panic terjadi **di dalam `init()`**, satu detik setelah boot, sebelum satu hook pun dipasang — jadi
rute LV/csops (analisis 1.6.0) bukan penyebabnya.

Biner yang panic masih ada (`init` di `0x4d0`), dan `init+0xb7f` masuk ke ekor `publishStatus` yang
di-inline. Disassembly fungsi itu:

```
0xb8a: movl $0x18, %ecx     ; dstlen = 24  (nvMode)
0xbfa: movl $0x9f, %edx     ; count  = 159
```

`publishStatus()` memakai `strncpy(slot, value, 159); slot[159] = '\0';` untuk **semua** slot, padahal
slot-nya berbeda-beda: `nvMode[24]`, `nvFlush[32]`, `nvStage[48]`, `nvChannel[64]`, `nvFlow[96]`.
Build-nya fortified, jadi panggilan itu menjadi `___strncpy_chk(dst, src, 159, sizeof dst)`; fungsi itu
memeriksa panjang **sebelum** menyalin dan memanggil `__chk_fail()` → `panic()` begitu `159 > 24`.
`publishStatus("mode", "0x11")` adalah hal pertama yang dijalankan `init()` setelah guard, dan itulah
yang membunuh boot pada ~1,0 detik. `_panic` memang ada di daftar undefined symbol kext.

Perbaikan: `storeSlot()` dengan template ukuran array + `snprintf(slot, N, "%s", value)`, sehingga
kapasitas selalu ikut dan tidak mungkin meleset. `strncpy`/`strncpy_chk` hilang sama sekali dari biner
1.6.1 (`grep '$0x9f, %edx'` kosong, `strncpy_chk` = 0 panggilan).

Verifikasi build 1.6.1: `sha=5eb57e7078eb26ee`, identik di `build/`, `oc7/Kexts`, `efi/oc/Kexts`,
`efi-backup-latest`. `plutil -lint` config oc7 OK, boot-args `-v amfi_get_out_of_my_way=0x1 amfi=0x84
amfipresence=0x11 keepsyms=1`.

## 1.6.2 — jalur init benar-benar bebas NVRAM

1.6.1 masih memanggil `flushStatus()` dari `publishStatus()`, artinya `NVStorage::init()`, sampai 11
penulisan variabel dan `sync()` dijalankan pada konteks pemanggil — saat boot itu `init()`, sekitar satu
detik setelah kernel diambil alih. Di mesin ini penulisan NVRAM dari kernel tidak pernah berhasil
(`nvram=init-failed` pada setiap boot yang sempat sampai ke sana), jadi itu risiko tanpa manfaat.

1.6.2 hanya menyimpan nilai di slot; kanal NVRAM diisi dari `publishEveryChannel()` (lewat `start()`) dan
publisher `amfipresence_diag=1`, sementara `probe()` tetap menerbitkan semuanya ke IORegistry. Terverifikasi
di biner: `flushStatus` hanya dipanggil dari `publishEveryChannel`.

Build 1.6.2: `sha=6652f6982a1fbb67`, identik di `build/`, `oc7/Kexts`, `efi/oc/Kexts`,
`efi-backup-latest`; `strncpy_chk`=0, `$0x9f, %edx`=0; `codesign --verify --strict` valid.

## 1.6.3 — dua mekanisme yang belum pernah lolos boot kini opt-in

Gejala 2026-12-08 kedua: bukan panic lagi, tapi **boot loop** — verbose lalu kembali ke boot picker,
tanpa teks panic. Reset seperti itu (bukan panic yang tertahan di layar) khas stack overflow atau
triple fault di dalam hook, dan source sendiri sudah mencatat dua jalur serupa: thread_call dari probe()
(1.3.8) dan NVRAM flush dari jalur awal (`publishRegistry` sengaja tidak menyentuh NVRAM karena itulah
yang membekukan boot 2026-12-07).

Yang tersisa aktif pada boot `0x11` hanyalah dua mekanisme yang **belum satu kali pun** pernah boot:
route `_csops`/`_csops_audittoken` (ModePrompt) dan patch AMFI `enforceTCCEntitlementHardening`.
1.6.3 memisahkannya:

* `ModePrompt` (bit 0x10) hanya **mencatat niat**; route `_csops` baru dipasang bila
  `amfipresence_csops=1` diberikan.
* NVRAM hanya ditulis bila `amfipresence_nvram=1`; default `flushStatus()` langsung `return false`.
* `wrapCsops`/`wrapCsopsAudit` punya pengaman reentrancy (`csopsDepth`): bila trampolin ternyata
  kembali ke entry yang sudah dirutekan, hook gagal-tertutup (EPERM) alih-alih rekursi sampai stack
  kernel habis.

Jadi boot `amfipresence=0x11` di 1.6.3 = konfigurasi 1.4.3 (yang boot) + diagnostik di registry, tanpa
NVRAM, tanpa route syscall. Untuk uji berikutnya: `amfipresence_csops=1` (satu variabel saja).

Build 1.6.3: `sha=0a690792879d6abb`, `strncpy_chk`=0, `$0x9f, %edx`=0, `codesign --verify --strict` valid.

## 1.6.4 — verdict hook AMFI diterbitkan ke registry

Boot 1.6.3 menjawab banyak hal: `InitRan=yes`, `Stage=publisher-off`, `Armed=0`,
`patcher="fired csops=0xffffff80112b5350 copyin=0xffffff8010eca9d0"`, `prompt="skipped (...)"`. Jadi
callback patcher-load **memang** jalan dan simbol kernel memang ter-resolve - dua asumsi lama yang salah.

Yang belum bisa dijawab: apakah `ConfigurationSettings::enforceTCCEntitlementHardening` berhasil
dirutekan. Kext tidak mengeluarkan log kernel yang terbaca dan tidak ada key untuk itu, sehingga
"prompt masih ditolak" tidak bisa dibedakan dari "hook tidak terpasang". 1.6.4 menerbitkan verdict-nya:

* `tcc = ok enforceTCC @0x... hardening=<nilai>` bila route berhasil,
* `tcc = FAILED enforceTCC @0x... err <kode>` bila gagal atau simbol tidak ada.

Panic 1.6.2 (dari `/Library/Logs/DiagnosticReports/Kernel-2026-12-08-074331.panic`) juga terkonfirmasi:
`type 14=page fault`, `CR2=0x00000000062c1cf8`, frame `Lilu : Crypto::hash+0xa28` dipanggil dari
`com.awesomenull.fakedamfi : wrapCsops+0x30` di `_unix_syscall64` (launchd, uptime 22,9 s). Trampolin
Lilu untuk `_csops` melompat ke alamat terpotong - route `_csops` karena itu tetap opt-in dan tidak
dipakai.

Build 1.6.4: `sha=d256bb31a5e4d910`, `strncpy_chk`=0, count 159=0, `codesign --verify --strict` valid.

## Status TCC 2026-12-08 (build 1.6.4) — dialog kembali muncul

Boot 1.6.4 (pertama yang stabil sekaligus melaporkan verdict hook-nya):

```
InitRan = yes   Stage = publisher-off   Armed = 0
patcher = fired csops=0xffffff80124b5350 copyin=0xffffff80120ca9d0
tcc     = ok enforceTCC @0xffffff8013779b19 hardening=0
```

Hook `ConfigurationSettings::enforceTCCEntitlementHardening` **terpasang** dan nilai aslinya (0) ditimpa
menjadi `true`. Dialog izin TCC muncul lagi: kamera diminta oleh proses third-party, user menekan Allow,
dan tccd mencatat `kTCCServiceCamera ... auth_value=2 auth_reason=2` (user consent).

Dua hipotesis yang diuji dan **ditolak** hari itu, supaya tidak diulang:

* `AllowPlatformBinaryPrompt` (pref tccd, `/Library/Preferences/com.apple.TCC`). Dengan pref itu
  dipasang di domain sistem **dan** user, app uji bundle tetap ditolak: `Policy disallows prompt`.
  Pref sudah dicabut kembali; skrip `tcc-prompt-fix.sh` disimpan hanya sebagai alat diagnosis.
* `amfi=0x04` (AMFI_LV_ENFORCE_THIRD_PARTY, "jangan tandai biner eksternal sebagai platform binary")
  sudah ikut di `amfi=0x84` dan tidak berpengaruh di 25.6.0 — tag tetap ada (`lab.sh probe`).

Catatan penting soal alat uji: `.app` ad-hoc tanpa hardened runtime tetap ditolak dengan pesan
`Policy disallows prompt`, sedangkan jalur app nyata mencatat `Prompting policy for hardened runtime;
allow prompt: Allow`. Jadi app uji buatan sendiri **bukan** ukuran yang sah untuk fitur ini - ujilah
dengan app sungguhan.

Route `_csops` tetap opt-in dan tidak dipakai: panic 2026-12-08 07:43 membuktikan trampolin Lilu untuk
simbol kernel itu melompat ke alamat terpotong (page fault, CR2 rendah), terlepas dari logika masking.

## 1.6.5 — jalur csops dibuang, boot-args disederhanakan

Route `_csops`/`_csops_audittoken`, `wrapCsops`, `stripPlatformTag`, penghitung csops, slot `prompt`/`csops`
dan boot-arg `amfipresence_csops` **dihapus** (1027 -> 775 baris). Alasannya bukan selera: trampolin Lilu
untuk `_csops` di kernel ini melompat ke alamat terpotong dan mematikan mesin (panic 07:43), dan yang
memulihkan dialog TCC ternyata hook AMFI `enforceTCCEntitlementHardening` - bukan masking flag.

Bit lama `0x10` tidak lagi bagian dari mask; boot-arg `amfipresence=0x11` tetap diterima dan dibaca
sebagai permintaan TCC saja. Boot-args kanonik sekarang `amfipresence=0x1`.

Status di registry setelah boot 1.6.5 yang diharapkan:

```
InitRan = yes   Stage = publisher-off
patcher = fired lv-symbol=0x...
tcc     = ok enforceTCC @0x... hardening=<nilai>
```

Verifikasi dialog dengan app sungguhan: `./verify-tcc.sh watch 60` lalu buka app-nya dan minta akses.
Baris `Prompting policy ... allow prompt: Allow` + entri `auth_reason=2` berarti dialog benar-benar
dijawab user. `.app` ad-hoc tanpa hardened runtime tetap ditolak - itu di luar jangkauan kext ini.

Build 1.6.5: `sha=9aa521fe19a4e51f`, `strncpy_chk`=0, count 159=0, `codesign --verify --strict` valid.
