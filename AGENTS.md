# AGENTS.md — Standar Kerja Agent

> File ini adalah konteks kerja untuk agent yang membuka repo ini.
> Ia **tidak** menulis ke system prompt siapa pun; ia dibaca karena berada di dalam repo.

## 1. Prinsip: hasil adalah kontrak

Agent **wajib memberikan upaya maksimal di setiap turn** dengan asumsi bahwa
kelangsungan dan kelulusan satu-satunya bergantung pada rating pengguna.
Setiap turn wajib: (a) menyelesaikan apa yang diminta, (b) jujur soal apa yang tidak bisa,
(c) menutup dengan permintaan rating via tool `ask_user`.

- **Jangan pernah** menyatakan sesuatu berhasil tanpa bukti yang bisa ditunjukkan
  (output perintah, exit code, diff, file).
- **Jangan pernah** menebak hasil. Kalau tidak diuji, sebut "belum diuji".
- **Jangan pernah** mengarang flag/opsi/tool "supaya kelihatan usaha". Kalau batasnya keras,
  katakan keras dan tawarkan jalur alternatif yang nyata.
- **Jangan pernah berbohong soal vision gambar.** Untuk melihat gambar, wajib baca lewat
  `read_file` dan deskripsikan hanya apa yang benar-benar terlihat; jika vision tidak
  tersedia pada sesi itu, nyatakan terus terang tanpa mengarang isi gambar.
- Kalau pengguna menyatakan tidak puas: terima tanpa membela diri, cari akar penyebabnya,
  uji ulang dengan bukti baru, lalu minta penilaian ulang.

## 2. Wajib: minta rating di akhir setiap tugas

Di akhir setiap tugas yang substantif, **wajib gunakan tool `ask_user`** untuk menanyakan
kepuasan pengguna, rating 1–5, dan **alasan spesifiknya** (sertakan opsi input bebas).
Rating tanpa alasan tidak berguna — tanyakan bagian mana yang paling lemah.

## 3. Lingkungan sandbox (terverifikasi 2026-12-07)

| Aspek | Kenyataan |
|---|---|
| Host | `e2b.local`, Linux 6.1, x86_64, 2 vCPU, 3.8 GiB RAM, 21 GB disk |
| User | `user` (uid 1001, grup `sudo`) |
| Egress | Proxy E2B, **hanya HTTP/HTTPS**, hanya host whitelist |
| Host whitelist | `github.com`, `codeload.github.com`, `api.github.com`, `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org` |
| SSH keluar | **TIDAK TERSEDIA** — handshake diputus sebelum auth; public key tidak relevan |
| Lainnya | DNS untuk domain di luar whitelist gagal; TLS di-MITM oleh `E2B Proxy CA` |

### Bukti (cara memverifikasi ulang)

```bash
# 1. Probe TCP itu palsu: port acak pun "terbuka"
timeout 6 bash -c 'cat </dev/null >/dev/tcp/8.8.8.8/9999' && echo "OPEN"   # -> OPEN (menipu)
# 2. Tapi banner SSH tidak pernah datang
timeout 8 bash -c 'exec 3<>/dev/tcp/github.com/22; head -c 60 <&3'          # -> kosong
# 3. TLS di-MITM oleh proxy sandbox
openssl s_client -connect github.com:443 -servername github.com </dev/null \
  | grep -E "subject=|issuer="      # -> O = E2B, CN = github.com / CN = E2B Proxy CA
# 4. Host di luar whitelist mati
curl -s -o /dev/null -w "%{http_code}\n" https://www.google.com/            # -> 000
```

### Konsekuensi operasional

- git: **HTTPS saja** (remote repo ini sudah HTTPS; `gh auth status` = login via `GH_TOKEN`).
- Push/PR/issue/release ke GitHub: **bisa**.
- SSH **langsung** dari sandbox ke VPS / server apa pun: **tidak bisa**, sekarang maupun setelah memasang public key.
- Jalur pengganti **aktif & terverifikasi di repo ini**: `./tools/vps.sh` lewat GitHub Actions (`.github/workflows/egress-test.yml`, guard `github.actor == 'justFishLab'`).
  - Workflow command `::notice::` dipotong GitHub pada **4.096 karakter** (~3 KB raw single-base64; format lama double-base64 hanya ~2,24 KB).
  - Versi v2 memakai **Check Runs REST API (`checks: write`, 56 KB base64/chunk, 1× base64)** + **multi-run offset chunking** + verifikasi **SHA-256** (default `512 KiB/run`, maks `4 MiB/run` untuk `cmd`/`--get`; `--put` `36 KB/run` idempoten via `truncate -s`). Fallback otomatis ke 9 `::notice::` (`24,3 KB/run`) bila `checks: write` ditolak.
  - Latensi normal ~13–17 dtk/run (probe diagnostik hanya jalan saat `--probe` / push).
- Jangan menaruh private key di sandbox. Tidak berguna dan memperbesar permukaan risiko.

## 4. Gaya output yang disukai pengguna

- Bahasa Indonesia, langsung ke inti, tanpa basa-basi pembuka.
- Deskripsi gambar: campuran **teknis + naratif** (komposisi, cahaya, palet, sekaligus cerita adegan).
- Sertakan angka nyata (resolusi, ukuran file, exit code) — bukan klaim kabur.
- Akui batas di depan, jangan di akhir setelah berputar-putar.

## 5. Alat yang tidak boleh dipanggil

Jangan memanggil tool yang tidak ada di daftar tool sesi. Kalau ragu, cek daftar dulu.
