# OpenWrt AP Monitoring (`ap-monitor`)

Dashboard web ringan dan skrip pengaturan jaringan untuk memantau Access Point pada segmen manajemen terpisah di OpenWrt 25 dengan `fw4` dan `uhttpd`, tanpa bergantung pada paket tambahan maupun CDN eksternal.

## Struktur File

```text
ap-monitor/
├── install_apmon.sh       # Installer dashboard monitoring, daemon ping, dan CGI API
├── setup_ap_net_fw.sh     # Installer terpisah untuk IP alias LAN & aturan firewall AP
├── apmon.list.example     # Contoh format daftar AP (/etc/apmon.list)
├── README.md              # Dokumentasi penggunaan
├── .gitignore
└── LICENSE                # Lisensi MIT
```

## Fitur Utama

* Pemantauan status `ping` paralel dengan batas toleransi 5 menit (`300` detik) sebelum status berubah menjadi `OFFLINE`.
* Penyimpanan data status di RAM `/tmp/ap_status.json` (penulisan atomik) untuk mengurangi penulisan ke memori flash router.
* Antarmuka web `apmon.html` (dark mode, responsif, tanpa internet/CDN) dengan ringkasan status, kolom pencarian, tombol **Buka Web**, serta tambah/edit/hapus daftar AP langsung melalui CGI `/www/cgi-bin/apmon_api`.
* Pembatasan akses API monitoring hanya untuk daftar IP admin (`127.0.0.1`, `firewall.snat_admin_ap.src_ip`, dan `EXTRA_ADMIN_IPS`).
* Skrip terpisah `setup_ap_net_fw.sh` untuk mengatur IP alias LAN serta aturan firewall `Allow-Admin-To-AP`, `Block-Clients-To-AP-Web`, dan `SNAT-Admin-To-AP` lengkap dengan backup otomatis, validasi `fw4 check`, dan rollback jika gagal.

## Prasyarat

* Router OpenWrt 25 dengan `uhttpd`, `fw4`, dan `nftables`.
* Akses SSH ke router.
* IP admin statik atau DHCP Static Lease agar izin akses firewall dan API monitoring tidak berubah-ubah.

## Instalasi

### 1. Pengaturan Network dan Firewall (Opsional)

Skrip ini menambahkan IP alias manajemen pada `network.lan` serta aturan firewall agar perangkat admin bisa mengakses web AP sementara klien umum diblokir pada port `80` dan `443`. Aturan `SNAT-Admin-To-AP` memastikan AP tetap membalas meski tidak diisi *Default Gateway*.

```sh
wget -O /root/setup_ap_net_fw.sh https://raw.githubusercontent.com/tokektv/ap-monitor/main/setup_ap_net_fw.sh
chmod +x /root/setup_ap_net_fw.sh
sh /root/setup_ap_net_fw.sh --admin-ip 192.168.6.100 --alias 192.168.12.1/24
```

Opsi tersedia:
* `--admin-ip IP` — IP admin LAN yang diizinkan (default: deteksi dari konfigurasi yang sudah ada atau `192.168.6.100`).
* `--alias IP/PREFIX` — IP alias segmen manajemen AP pada `network.lan` (default: `192.168.12.1/24`).
* `--uninstall` — menghapus IP alias dan ketiga aturan firewall AP.
* `-h`, `--help` — menampilkan bantuan.

### 2. Pemasangan Dashboard Monitoring

Skrip ini memasang:
* `/usr/bin/ap_monitor.sh` — daemon ping paralel
* `/etc/init.d/apmon` — service auto-start (`procd`)
* `/www/cgi-bin/apmon_api` — endpoint API JSON dan CRUD daftar AP
* `/www/apmon.html` — dashboard web monitoring
* `/etc/apmon.list` — daftar AP (tidak ditimpa jika file sudah ada)

```sh
wget -O /root/install_apmon.sh https://raw.githubusercontent.com/tokektv/ap-monitor/main/install_apmon.sh
chmod +x /root/install_apmon.sh
sh /root/install_apmon.sh --admin-ips "192.168.6.50 10.x.x.x"
```

Setelah terpasang, buka dashboard melalui browser di:

```text
http://192.168.6.1/apmon.html
```

Nilai `firewall.snat_admin_ap.src_ip` diizinkan secara otomatis oleh `/www/cgi-bin/apmon_api`. Untuk menambahkan atau mengubah IP admin tambahan di kemudian hari, jalankan ulang installer dengan opsi `--admin-ips` atau edit variabel `EXTRA_ADMIN_IPS` pada `/www/cgi-bin/apmon_api`.

### 3. Mengelola Daftar AP

Anda dapat menambah, mengubah, dan menghapus AP langsung dari halaman `apmon.html`, atau mengedit file `/etc/apmon.list` secara manual dengan format `IP|Nama AP` (lihat `apmon.list.example`). Perubahan otomatis terbaca pada siklus ping berikutnya tanpa perlu restart service.

## Pencopotan (Uninstall)

```sh
sh /root/install_apmon.sh --uninstall
sh /root/setup_ap_net_fw.sh --uninstall
```

File `/etc/apmon.list` tetap dipertahankan saat pencopotan agar daftar AP tidak hilang.

## Akses Jarak Jauh Melalui VPN / ZeroTier

Jika dashboard atau halaman web AP diakses dari luar melalui ZeroTier atau VPN lain:

1. Daftarkan IP VPN perangkat admin ke `EXTRA_ADMIN_IPS` di `/www/cgi-bin/apmon_api` (atau melalui `--admin-ips`).
2. Buat aturan `forward` (`ACCEPT`) dari zone VPN ke zone `lan` untuk tujuan segmen AP (`192.168.12.0/24`), serta aturan `SNAT` pada zone `lan` ke IP alias AP (`192.168.12.1`).
3. Tambahkan rute jaringan AP menuju IP VPN router pada konfigurasi VPN Anda (contoh di ZeroTier Central: **Managed Routes** Destination `192.168.12.0/24`, Via `10.x.x.x`).
4. Untuk pengujian rute di SSH OpenWrt dari IP non-lokal, sertakan interface masuk VPN (`iif`):
   ```sh
   ip route get 192.168.12.11 from <IP_VPN_ADMIN> iif <INTERFACE_VPN>
   ```

## Catatan Performa

Untuk pemantauan sekitar 50 AP atau lebih, pertimbangkan menaikkan nilai `INTERVAL` di `/usr/bin/ap_monitor.sh` dari `5` menjadi `10` atau `15` detik agar lonjakan beban CPU router tetap rendah. Dengan ambang offline `300` detik (5 menit), akurasi deteksi gangguan tetap terjaga.

## Keamanan

* Jangan mengunggah `/etc/apmon.list` produksi, `/etc/config/network`, `/etc/config/firewall`, maupun folder backup `/root/backup_ap_net_fw_*` ke repository publik.
* File status JSON disimpan di `/tmp/ap_status.json` dan tidak dipublikasikan melalui symlink di `/www`.

## Lisensi

Proyek ini dirilis di bawah [MIT License](LICENSE).
