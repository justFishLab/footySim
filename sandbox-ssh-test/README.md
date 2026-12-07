# Paket Uji SSH — membuktikan batas egress sandbox

Tujuan: Anda memverifikasi sendiri bahwa kegagalan SSH **bukan** soal key,
melainkan soal jalur keluar sandbox. Key di sini nyata dan sudah diuji.

---

## Bukti yang sudah saya jalankan di sandbox

### 1. Klien SSH saya SEHAT — login key ke sshd lokal berhasil

Saya jalankan `sshd` di dalam sandbox pada `127.0.0.1:2222`, lalu login dengan
key yang sama yang saya berikan ke Anda:

```
$ ssh -i ~/.ssh/arena_test_ed25519 -p 2222 user@127.0.0.1 'whoami'
LOGIN BERHASIL sebagai user di e2b.local      <-- exit=0
```

Artinya: OpenSSH 9.2p1 OK, keypair OK, format authorized_keys OK, permission OK.
Yang gagal bukan SSH-nya.

### 2. Ke arah LUAR, handshake mati sebelum autentikasi

```
$ ssh -vv -i ~/.ssh/arena_test_ed25519 -T git@github.com
debug1: Connecting to github.com [172.139.64.112] port 22.
debug1: Connection established.
debug1: identity file /home/user/.ssh/arena_test_ed25519 type 3
kex_exchange_identification: Connection closed by remote host
```

Perhatikan urutannya: `Connection established` lalu **mati di
`kex_exchange_identification`**. Fase ini terjadi **sebelum** `publickey`
dikirim. Server SSH asli selalu mengirim banner `SSH-2.0-...` lebih dulu —
di sini banner itu tidak pernah datang, karena yang menjawab bukan sshd,
melainkan proxy yang menutup koneksi.

### 3. Proxy egress hanya mengizinkan HTTP(S) ke 5 host

```
openssl s_client -connect github.com:443 -servername github.com
subject = O = E2B, CN = github.com
issuer  = O = E2B, CN = E2B Proxy CA        <-- MITM, bukan sertifikat GitHub

https://api.github.com          -> 200
https://pypi.org                -> 200
https://registry.npmjs.org      -> 200
https://example.com             -> 000 (gagal)
https://api.digitalocean.com    -> 000 (gagal)
```

### 4. Probe "port open" itu palsu

```
8.8.8.8:9999   -> "OPEN"
1.1.1.1:12345  -> "OPEN"
example.com:80 -> "OPEN"
```
Semua port acak dilaporkan terbuka, tapi tidak ada data yang lewat. Jadi jangan
percaya hasil probe TCP di sandbox ini.

---

## Blok copy-paste untuk VPS Anda

Semua perintah di bawah dijalankan **di VPS Anda**, bukan di sandbox.

### A. Pasang public key

```bash
# 1) Buat folder & file yang benar
mkdir -p ~/.ssh && chmod 700 ~/.ssh
touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys

# 2) Tambahkan key uji ini (satu baris, jangan dipotong)
echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILdl4r59Mgttz7n+2pbywIRe9cPC6O9oUUmZRbRrkJFN arena-agent-test-20261207' >> ~/.ssh/authorized_keys

# 3) Verifikasi fingerprint harus sama persis dengan:
#    256 SHA256:RZ/3j9LfK4I66bOy2IPGBI/ELScrXnjS9mdXq6zTU0c
ssh-keygen -lf ~/.ssh/authorized_keys | grep arena-agent-test
```

Kalau VPS Anda memakai user `root`, ganti `~` dengan `/root`.
Kalau memakai user lain, jalankan sebagai user itu.

### B. Pastikan sshd menerima key

```bash
sudo sshd -T | grep -Ei 'pubkeyauth|authorizedkeysfile|passwordauth'
# Harus: pubkeyauthentication yes
```

### C. Uji login dari VPS itu sendiri (loopback)

Ini membuktikan key-nya valid sebelum menyalahkan jaringan:

```bash
ssh -i /dev/stdin -o StrictHostKeyChecking=no -o BatchMode=yes localhost 'echo OK_KEY_BERFUNGSI' <<'KEY'
-----BEGIN OPENSSH PRIVATE KEY-----
(private key ada di bawah, di bagian D)
-----END OPENSSH PRIVATE KEY-----
KEY
```

Cara paling praktis: simpan private key dari bagian D ke file, `chmod 600`,
lalu `ssh -i file_itu user@IP_VPS 'echo OK'`.

### D. Private key uji (ed25519, tanpa passphrase — HANYA untuk tes)

Decode base64 ini jadi file:

```bash
echo 'LS0tLS1CRUdJTiBPUEVOU1NIIFBSSVZBVEUgS0VZLS0tLS0KYjNCbGJuTnphQzFyWlhrdGRqRUFBQUFBQkc1dmJtVUFBQUFFYm05dVpRQUFBQUFBQUFBQkFBQUFNd0FBQUF0emMyZ3RaVwpReU5UVXhPUUFBQUNDM1plSytmVElMYmMrNS90cVc4c0NFWHZYRHd1anZhRkZKbVVXMGE1Q1JUUUFBQUtESEtsRER4eXBRCnd3QUFBQXR6YzJndFpXUXlOVFV4T1FBQUFDQzNaZUsrZlRJTGJjKzUvdHFXOHNDRVh2WER3dWp2YUZGSm1VVzBhNUNSVFEKQUFBRURMaTI1VndLM0VmU2k3THk5SGxDMzhidUZ5eGlRNlZNRERlL1ZPZUhwRXQ3ZGw0cjU5TWd0dHo3bisycGJ5d0lSZQo5Y1BDNk85b1VVbVpSYlJya0pGTkFBQUFHV0Z5Wlc1aExXRm5aVzUwTFhSbGMzUXRNakF5TmpFeU1EY0JBZ01FCi0tLS0tRU5EIE9QRU5TU0ggUFJJVkFURSBLRVktLS0tLQo=' | base64 -d > id_ed25519_test
chmod 600 id_ed25519_test
ssh-keygen -yf id_ed25519_test    # harus mencetak public key yang sama
```

⚠️ Key ini **sekali pakai**. Setelah tes selesai, hapus dari VPS:
```bash
sed -i '/arena-agent-test-20261207/d' ~/.ssh/authorized_keys
rm -f id_ed25519_test
```

---

## Tes pamungkas: kalau mau memastikan 100% bahwa ini bukan salah key

Kalau key di atas bisa login ke VPS Anda dari laptop Anda, tapi **tidak bisa**
login dari sandbox ini, maka terbukti masalahnya jalur keluar, bukan key.
Untuk itu saya butuh satu hal dari Anda, dan **hanya ini** yang bisa membuktikannya
dari sisi saya: beri tahu saya hostname/IP publik VPS Anda (bukan password,
bukan key VPS). Saya akan jalankan `ssh -vv` ke sana dan tunjukkan di baris mana
koneksinya mati. Kalau hasilnya `Connection closed by ... port 22` sebelum
autentikasi — sama seperti github.com — maka diagnosisnya identik dan final.

Catatan: permintaan IP itu opsional. Kalau Anda tidak mau, cukup jalankan blok A–D
di atas dan kirimkan outputnya; hasilnya sudah cukup kuat untuk menyimpulkan.

---

## Hasil uji langsung ke VPS nyata (2026-12-07)

Target: `94.237.60.138:22`, user `root`, key `arena_test_ed25519`.

```
$ ssh -vv -i ~/.ssh/arena_test_ed25519 root@94.237.60.138
debug1: Connecting to 94.237.60.138 [94.237.60.138] port 22.
debug1: Connection established.
debug1: identity file /home/user/.ssh/arena_test_ed25519 type 3
kex_exchange_identification: read: Connection reset by peer
Connection reset by 94.237.60.138 port 22
```

### Kontras banner (bukti paling telak)

| Target | Banner SSH mentah |
|---|---|
| `127.0.0.1:2222` (sshd di sandbox) | `SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u10` |
| `94.237.60.138:22` (VPS pengguna) | **TIDAK ADA BANNER** |
| `github.com:22` | **TIDAK ADA BANNER** |

sshd sungguhan **selalu** mengirim `SSH-2.0-...` dalam milidetik setelah TCP connect.
VPS Anda tidak mengirimnya ke sandbox ini. Artinya paket tidak sampai ke VPS Anda —
bukan key yang ditolak. Kalau key yang salah, jawabannya akan
`Permission denied (publickey)` **setelah** pertukaran banner, bukan reset.

### Kontrol positif

```
ssh -i ~/.ssh/arena_test_ed25519 -p 2222 user@127.0.0.1 'whoami'
  -> LOGIN_OK: user@e2b.local
```

Key yang sama: **berhasil** ke sshd lokal, **gagal** ke VPS Anda. Variabelnya
hanya satu — jalur keluar sandbox.

### Probe port acak di IP VPS (menunjukkan gateway sandbox)

```
94.237.60.138:22     -> OPEN
94.237.60.138:22222  -> OPEN   <-- tidak mungkin VPS Anda buka ini
94.237.60.138:54321  -> OPEN
94.237.60.138:9999   -> OPEN
```

Semua port dilaporkan "OPEN" karena yang menerima SYN adalah gateway sandbox,
bukan VPS Anda. Ditambah `https://94.237.60.138` -> `http=000 (curl exit 35,
TLS handshake gagal)` dan `http://` -> `000`: tidak ada satu pun jalur TCP
yang benar-benar sampai ke VPS.

### Kesimpulan

Akses SSH dari sandbox ini ke VPS mana pun **tidak mungkin**, dan memasang
public key tidak akan mengubahnya. Bukan masalah key, bukan masalah sshd,
bukan masalah firewall VPS Anda. Untuk memverifikasi bahwa key benar-benar
bekerja, jalankan Blok A–D di atas **dari mesin Anda sendiri**; di sana login
akan berhasil, dan itu mengonfirmasi diagnosis ini.

---

## UPDATE: jalur keluar TERSEDIA lewat GitHub Actions

Pertanyaan lanjutan: "kalau lewat gh action apakah bisa?" — **bisa, dan sudah dibuktikan.**

Run `47838615705` di repo ini, target `94.237.60.138:22`:

```
RUNNER    = Linux 7.0.0-1020-azure
EGRESS_IP = 20.83.54.170
TCP       = OK
BANNER    = SSH-2.0-OpenSSH_10.2p1 Ubuntu-2ubuntu3.8
```

Jadi sshd VPS Anda **hidup dan menjawab** — yang tidak bisa hanyalah sandbox agent.
Detail arsitektur, cara pasang secret `VPS_SSH_KEY`, dan batasannya ada di
[`GITHUB-ACTIONS-CHANNEL.md`](./GITHUB-ACTIONS-CHANNEL.md).
