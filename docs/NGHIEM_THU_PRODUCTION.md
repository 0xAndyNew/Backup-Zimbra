# Checklist nghiệm thu Backup-Zimbra Production

Cập nhật: **19/12/2026 (UTC+7)** · Bản phát hành **`v0.3.40`** (`0.3.40-1`, [GitHub Release v0.3.40](https://github.com/0xAndyNew/Backup-Zimbra/releases/tag/v0.3.40)).

Tài liệu theo dõi [kế hoạch hoàn tất production](../KE_HOACH_HOAN_TAT_PRODUCTION_QUY_MO_LON.md). Chưa phê duyệt triển khai production. Không lưu thông tin đăng nhập, địa chỉ mailbox thật hoặc nội dung thư thật trong hồ sơ.

## Diễn tập khôi phục giữa hai VM Zimbra test

Máy nguồn `192.168.149.128` và máy DR `192.168.149.129` có mã nhận diện phần cứng khác nhau. Hai VM cùng chạy trên một host VMware. Trên riêng máy DR, đã sửa bản ghi `/etc/hosts` được kế thừa từ máy nguồn và xác nhận hostname Zimbra cùng URL LDAP phân giải về `.129` trước khi khôi phục. Cả hai máy chạy LDAP, mailbox và MTA. Logger và SNMP báo dừng ở cả hai máy. `stats` đã dừng ở nguồn tại thời điểm bắt đầu lượt thực hiện lại.

Nguồn tạo hai hộp thư `.test`, trong đó một hộp thư trống, và chốt điểm backup có năm thư, ba tệp đính kèm tổng khoảng 6 MiB, một thư mục riêng, một liên hệ, một sự kiện lịch, bí danh và danh sách phân phối. Thư thứ sáu được nạp sau ba điểm cuối. Kho chuyển sang máy DR có dung lượng 32.800.909 byte, được kiểm tra SHA-256 từ đầu đến cuối. Bản Synthetic Full được chuyển riêng khỏi các bước nguồn. Các bản đầu vào trên DR chỉ cho tài khoản chạy ứng dụng quyền đọc.

Full + hai Incremental (3 bước) đã khôi phục lại miền chưa tồn tại trên máy DR từ gói trung chuyển 32.800.909 byte (truyền 1 giây). Đọc lại đủ 5/5 thư và hộp thư trống; thư sau mốc backup không xuất hiện; đối chiếu đúng cả hai mã băm mật khẩu, lịch, danh bạ, trạng thái tài khoản, quota, bí danh và hai thành viên nhóm. Xác minh mất 1 giây, khôi phục mất 37 giây, đọc lại và đối chiếu mất 28 giây.

Khi lượt đầu tái sử dụng cùng tên miền thử sang ca FFI, Zimbra từ chối bước tạo lại miền dù LDAP đã trả `NO_SUCH_DOMAIN` do cache SOAP còn giữ mục miền vừa xóa. Lượt chạy lại hai chế độ còn lại (`ffi` và `sfb`, gói trung chuyển 17.487.396 byte, truyền 1 giây, kiểm tra SHA-256 từ đầu đến cuối) dọn đối tượng thử qua SOAP và kiểm tra cả LDAP lẫn SOAP (kèm xóa cache miền qua `zmprov fc domain` nếu còn lưu) trước khi khôi phục:

- **FFI (2 bước sau khi gộp):** xác minh 1 giây, khôi phục 39 giây, đọc lại và đối chiếu 30 giây. Đọc lại đủ 5/5 thư và hộp thư trống; không có thư sau mốc backup; khớp cả hai mã băm mật khẩu, lịch, danh bạ, trạng thái tài khoản, quota, bí danh và hai thành viên nhóm.
- **Từ chối bản sao hỏng:** bản sao Synthetic Full bị sửa thử tệp `.tgz` của hộp thư nguồn bị chặn ở bước `--dry-run` do `SHA-256 checksum mismatch`, miền đích vẫn chưa tồn tại trước khi ghi; bản Synthetic Full gốc độc lập vẫn nguyên vẹn.
- **Synthetic Full độc lập (1 bước, không kèm các bước nguồn):** xác minh 1 giây, khôi phục 40 giây, đọc lại và đối chiếu 29 giây. Đọc lại đủ 5/5 thư và hộp thư trống; không có thư sau mốc backup; khớp cả hai mã băm mật khẩu, lịch, danh bạ, trạng thái tài khoản, quota, bí danh và hai thành viên nhóm.

Cả hai lượt diễn tập đều kết thúc sạch (`DR_EXIT=0` ở lượt hoàn tất): toàn bộ đối tượng thử và tệp tạm trên cả hai VM đã dọn sạch, `crontab` và trạng thái dịch vụ (LDAP, mailbox, MTA đang chạy) giữ nguyên. Nhật ký diễn tập nằm trong `dist/dr-rehearsal-20261219/` (`source-plain.log`, `restore-first.log`, `source.log`, `restore.log`, `configure-dr.log`). Lượt nguồn đầu tạo và xác minh đủ ba chuỗi nhưng dừng trước khi chuyển bộ backup khi phát hiện `stats` đổi trạng thái; các lượt thực hiện lại đều xác minh, chuyển đủ bộ backup, dọn sạch đối tượng test và giữ nguyên cron.

## Kết quả tiếp tục ngày 19/12/2026

- Kết nối lại được server test và chạy bản `0.3.38-1` đã xác minh. Full + Incremental khôi phục đủ 4/4 thư hai lượt, đúng thư mục, nội dung tiếng Việt và SHA-256 tệp đính kèm. Cờ tạm kích hoạt được kiểm tra và tài khoản trở về `maintenance`.
- Synthetic Full ban đầu có checksum hợp lệ và báo thành công nhưng đích chỉ có 2/5 thư. Mã đóng lại TGZ dùng thứ tự của hệ thống tệp. Bộ đọc của Zimbra cần bản ghi `.meta` đứng ngay trước dữ liệu đi kèm. Mã sửa xuất các cặp theo đúng thứ tự, bỏ các mục thư mục vật lý khi đã có metadata và từ chối dữ liệu thiếu metadata trong chế độ đó. Xem [mã bộ đọc của Zimbra](https://github.com/Zimbra/zm-mailbox/blob/develop/store/src/java/com/zimbra/cs/service/formatter/ArchiveFormatter.java#L884-L927).
- Gói sửa chạy Synthetic Full từ Full, Incremental và thay đổi mới. Khi đưa riêng bản Synthetic Full sang thư mục khôi phục, TGZ chứa đủ năm cặp thư với metadata đúng thứ tự. Bản đọc lại từ hộp thư đích có đủ 5/5 thư, đúng thư mục, nội dung và hash tệp đính kèm. Liên hệ và sự kiện lịch mẫu cũng đọc lại được theo địa chỉ, UID và tiêu đề.
- FFI trên cùng gói đã gộp bước cũ vào bản nền, giữ lại đúng hai điểm và khôi phục đủ 5/5 thư kèm lịch và danh bạ hai lượt. Bản sao FFI bị sửa thử một TGZ bị chặn do sai SHA-256 trước khi ghi.
- Khôi phục LDAP giới hạn trong miền thử đã đưa tên hiển thị, quota, bí danh và thành viên danh sách phân phối về giá trị trong backup. Ca này dùng hộp thư trống để kiểm tra đường sao lưu và xác minh khi chưa có thư.
- Kiểm thử Linux trên mã sửa đạt **457/457 ca** và **12/12 nhóm hồi quy A–L**. Có ca kiểm tra thư đi liền metadata, từ chối dữ liệu thiếu metadata, kiểm tra chọn tài khoản cần Full khi có nhiều bước và lỗi lần trước, và kiểm tra thử lại lỗi `curl` tạm thời (mã 28 / FTP `421`) mà không che giấu lỗi TLS (mã 64).
- FTP và FTPS thật trên loopback đã truyền Full + Incremental, tải lại đúng checksum, từ chối bản tăng dần thiếu bản cha, giữ dữ liệu khi quyền xóa bị từ chối và chỉ dọn khi được cấp quyền. FTPS chặn chứng thư chưa được tin cậy. SFTP được thử lại trên kho riêng, tải đủ chuỗi, đối chiếu checksum và dọn đúng chuỗi.
- Kiểm thử thực tế trên **FileZilla Server (`0.9.60 beta`, `192.168.31.175:21` / `192.168.149.1:21`, Plain FTP)** phát hiện máy chủ đôi khi trả `421 Could not create socket.` ở chế độ passive (`EPSV`), khiến `curl` trả mã thoát `28` khi duyệt thư mục hoặc tải chuỗi nhiều bước; đồng thời phát hiện cờ `curl --retry` trên bản `curl 8.14.1` có thể che mã lỗi TLS `64` thành mã `0`. Đã bổ sung hàm `zb_curl_retry_transient` trong `lib/common.sh` (chỉ thử lại tối đa 3 lần khi mã thoát đúng bằng `28`, giữ nguyên mọi mã lỗi khác) áp dụng cho `lib/notify.sh`, `lib/backup.sh` và `lib/restore.sh`. Sau khi mở cổng điều khiển và dải passive FTP trên Windows Firewall, toàn bộ **15/15 ca kiểm thử từ Linux (WSL → `192.168.149.1:21`) đều đạt (`EXIT=0`)**, lưu tại `dist/live-ftp-20261219/filezilla-linux-wsl.log` và `dist/live-ftp-20261219/filezilla-extended-linux.log`: `zb_test_ftp`, CLI `zimbra-backup notify test-ftp <job_id>` (không lộ mật khẩu), FTPS bị từ chối an toàn không hạ cấp, chặn incremental thiếu bản cha, truyền/duyệt/tải/xác minh SHA-256 đối chiếu từng byte cho cả `Full + Incremental`, `FFI` (`ffi-full` + `ffi-incr(#1)`), `Synthetic Full` độc lập và tệp nhị phân lớn (~6,03 MiB trong ~1s), duyệt thư mục Menu 5 (`zb_ftp_browse_dir` + `zb_ftp_print_catalog`), nhận diện thư mục `.tgz` rời (`raw_tgz_dir`), bỏ qua `.tar` chưa công bố thiếu `.manifest`, chặn bản sao bị sửa đổi bằng SHA-256, dọn retention đúng chuỗi giữ nguyên job khác, và dọn sạch 100% thư mục thử nghiệm trên FTP.
- Lệnh gửi email thông báo đã chạy với MTA của lab. Hộp thư `.test` nhận được thông báo và REST đọc lại đúng tiêu đề, người nhận. Ca này có xác minh định tuyến LMTP nội bộ và chỉ dùng địa chỉ vừa tạo.
- **Kênh thông báo Telegram thật (`B11`) đã kiểm chứng đạt 6/6 ca** trên Linux (`dist/live-telegram-20261219/telegram.log`): gửi thành công các trạng thái `ok`, `warn`, `error` và lệnh CLI `zimbra-backup notify test-telegram` tới bot/chat thử được chủ dự án cấp; kiểm tra token sai bị từ chối và khử khỏi log/thông báo lỗi; xác nhận quyền tệp cấu hình `0600`, không còn tệp tạm `.tg_*` sau khi chạy và không lộ token trong log hay đầu ra CLI.
- **Diễn tập đầu-cuối thật trên gói `0.3.39-1` qua FTP FileZilla + Telegram (`192.168.149.128` → `192.168.149.1:21` → `192.168.149.129`):**
  - Trên VM nguồn `.128`: tạo miền `.test`, 2 hộp thư (1 trống), 5 thư (gồm nội dung tiếng Việt và đính kèm nhị phân 4 MiB + 2 MiB), thư mục riêng, lịch, danh bạ, bí danh, quota và danh sách phân phối; chạy `zimbra-backup job run` 3 lượt (**Full + 2 Incremental**, `41s` / `47s` / `40s`) đẩy thẳng lên FileZilla Server `192.168.149.1:21` và gửi cảnh báo Telegram thành công cả 3 lượt (`SOURCE_EXIT=0`, `notify test-ftp` đạt).
  - Trên VM DR `.129`: kết nối trực tiếp tới FileZilla Server `192.168.149.1:21`, duyệt và nhận diện đủ 3 bước, tải và giải nén toàn chuỗi trong `1s`, xác minh SHA-256 trong `1s`, khôi phục tạo mới miền (`--only all --yes`) trong `37s`; đọc lại (`29s`) khớp chính xác **5/5 thư** (kèm SHA-256 đính kèm 4 MiB + 2 MiB) + **1 hộp thư trống**, không lọt thư sau mốc backup, khớp cả 2 hash mật khẩu, lịch, danh bạ, `displayName`, quota, bí danh, trạng thái tài khoản và 2 thành viên nhóm (`dist/live-ftp-20261219/vm-ftp-e2e.log`).
  - **Kiểm thử khôi phục ghi đè `--mode reset` trực tiếp trên Zimbra thật (`.129`, gói `0.3.39-1`):** tạo chuỗi `Full + Incremental` (3 thư), nạp thêm 1 thư rác sau mốc backup (tổng 4 thư trong `/Inbox`), chạy `zimbra-backup restore --only mailbox --mode reset --yes` (`12s`); đọc lại xác nhận thư rác đã bị xóa sạch và khôi phục chính xác **3/3 thư** không trùng lặp across chuỗi nhiều bước (`RESET_EXIT=0`, `dist/live-ftp-20261219/vm-reset-e2e.log`). Toàn bộ đối tượng test, tệp tạm trên 2 VM và thư mục thử trên FileZilla Server đều đã dọn sạch, `crontab` và dịch vụ Zimbra giữ nguyên.
- **GitHub Actions CI cho commit `09dc4cb` (`0.3.39-1`) đã đạt 5/5 job:** `Ubuntu 22.04 (mawk + Bash 5.1)`, `Ubuntu 24.04 (mawk + Bash 5.2)`, `Rocky Linux 8 (Bash 4.4 + gawk + RPM)`, `Rocky Linux 9 (Bash 5.1 + gawk + RPM)` và `Build & Verify .deb and .rpm Packages` (bao gồm cài đặt và gỡ sạch native `dpkg -i`/`dpkg -P`).
- DEB và RPM thử được xác minh nội dung và checksum, lưu riêng trong `dist/scale-candidate-20261219/`. DEB đã cài, cài lại đè cùng phiên bản, giữ tệp job và gỡ sạch trong môi trường Linux cô lập. RPM đã đọc metadata, danh sách tệp và script với trình RPM gốc. Đây là gói kiểm thử có metadata `0.3.38-1`, phân biệt với gói CI cũ bằng hash. Chưa tạo bản phát hành mới.

- **Bản phát hành `0.3.40-1` (gọn tên file & cấu trúc thư mục FTP/SFTP):** khôi phục tên tệp ngắn gọn không hậu tố hash (`full-DD-MM-YYYY.tar` + `.manifest`, `001-incremental-DD-MM-YYYY.tar` + `.manifest`) lưu thẳng vào `/full/`, `/incremental/`, `/account/` (bỏ thư mục con `zb-<hash>`), vẫn giữ nguyên cô lập retention theo `job_id` + `host` trong `.manifest` và tương thích ngược đọc/khôi phục các tệp `-zb-<sha256>` cũ. Đã xác minh đạt `457/457` ca, `12/12` hồi quy A–L (`mawk`/`gawk`), `15/15` ca FTP FileZilla thật và kiểm tra toàn vẹn gói bằng `packaging/verify_release.py` (`dist/release-0.3.40-1/`).

| Gói phát hành `0.3.40-1` | Kích thước (byte) | SHA-256 |
|---|---:|---|
| `zimbra-backup_0.3.40-1_all.deb` | 129998 | `7512072c6dfce8478be79693cc24ed37268a5b9e1e436481fbfa66e38b30dc55` |
| `zimbra-backup-0.3.40-1.noarch.rpm` | 137539 | `dd8abe8cb1ddd249027292763ad4d86dbe3cd97ca25ffa0c3582e86aeed4964c` |

- Đã chốt mã sửa trước đó ở bản **`0.3.39-1`** (sửa thứ tự `.meta` cho Synthetic Full/FFI, tối ưu lọc tài khoản Full hàng loạt và cơ chế `zb_curl_retry_transient` cho lỗi `curl 28` / FTP `421` mà không che lỗi TLS `64`), build lại và xác minh toàn vẹn cả hai gói DEB/RPM bằng `packaging/verify_release.py` và `dpkg-deb`, lưu tại `dist/release-0.3.39-1/`.

| Gói ứng viên `0.3.39-1` | Kích thước (byte) | SHA-256 |
|---|---:|---|
| `zimbra-backup_0.3.39-1_all.deb` | 129968 | `c03a6283a73057411defb0f5b7e03559d5339a73548b7396c0ae0d2a5534323b` |
| `zimbra-backup-0.3.39-1.noarch.rpm` | 137504 | `b61760bddc6bd4150037a1be8acb7f0ff14df1279a975e066cd0f0e3e838f862` |

| Gói thử trước đó (metadata `0.3.38-1`) | SHA-256 |
|---|---|
| DEB | `2455d8cef7d76d28f3420de1d5d54f719b62ee96c5c7b7caa03e00897499e1a3` |
| RPM | `8949613615b99ac5734ab9c4abd8cea2644ca8b787e7ffc401854b3ddf0ee314` |

### Đo quy mô

Đo riêng bước chọn tài khoản cần xuất Full với 30.000 tài khoản, gần 90.000 tệp qua ba bước và 500 tài khoản lỗi ở bước cuối. Cả sáu lượt đều đối chiếu đúng danh sách kỳ vọng. Trung vị giảm từ **4,153 giây** xuống **0,154 giây**, khoảng **27 lần** ở bước này. Mã mới quét tên tệp theo lô và đối chiếu bằng một lần đọc danh sách tài khoản, thay cho vòng lặp Bash ghi từng tên và gọi `grep` riêng cho từng tài khoản lỗi.

Trên Zimbra test có 4 CPU, khoảng 16 GiB RAM, chạy Full với 4 hộp thư, 12 thư và 48 MiB tệp đính kèm. Mỗi lượt đều sinh bốn TGZ, xác minh được SHA-256, và lưu khoảng 50 MiB. Mỗi cấu hình chạy ba lần.

| Worker | Thời gian toàn job của 3 lượt (giây) | Trung vị (giây) |
|---:|---|---:|
| 1 | 20,009 / 20,342 / 20,701 | 20,342 |
| 2 | 20,983 / 19,222 / 31,966 | 20,983 |
| 4 | 17,497 / 20,512 / 31,056 | 20,512 |

Các lượt cuối có ca kiểm tra khác bắt đầu trên lab. Kết quả chỉ dùng để xác nhận 1–4 worker chạy được với bộ mẫu và đánh giá độ dao động.

Đo mở rộng trên gói **`0.3.39-1`** với **30 tài khoản `.test`** (5 hộp thư trống, 15 hộp thư vừa ~2 MiB, 10 hộp thư lớn ~8 MiB; tổng **150,6 MiB** thư gốc / **85 thư** kèm đính kèm nhị phân, 1 nhóm phân phối 30 thành viên và 2 bí danh) chạy giữa VM nguồn `.128` → FileZilla FTP `192.168.149.1:21` → VM DR `.129` (`dist/live-scale30-20261219/scale30.log`, `scale30-e2e.log`):

| Tác vụ (30 tài khoản · 150,6 MiB gốc · 85 thư) | Cấu hình | Thời gian | Dung lượng / Ghi chú |
|---|---|---:|---|
| Full Backup trên `.128` | 1 worker (local) | 38 giây | 116 MiB · RAM dùng ~3,34 GiB · load 2,87 |
| Full Backup trên `.128` | 2 worker (local) | 29 giây | 116 MiB · RAM dùng ~3,32 GiB · load 2,73 |
| Full Backup + FTP trên `.128` | 4 worker + FTP | 28–30 giây | 115,59 MiB stream lên FileZilla FTP mất **1–2 giây** |
| Incremental + FTP trên `.128` | 4 worker + FTP | 27–28 giây | 121 MiB (25 `.tgz` trong cửa sổ chồng 300s + 5 `.empty` HTTP 204) · Mail queue trống |
| Tải chuỗi 2 bước từ FTP trên `.129` | 30 tài khoản | 2–3 giây | 237 MiB đã giải nén staging |
| Xác minh SHA-256 trên `.129` | 2 bước (30 TK) | 3–4 giây | `Verification PASSED (2 step(s) verified)` |
| Batch DR Restore toàn miền trên `.129` | `--only all --yes` | 136–140 giây | Tạo mới miền, 30 TK, 30 thành viên DL, 2 bí danh · load 2,33 |
| Đọc lại & đối chiếu toàn bộ trên `.129` | 4 worker + Python | 41 giây | **30/30 tài khoản**, **85/85 thư**, **100% SHA-256 tệp đính kèm khớp**, 30/30 thành viên DL, 2/2 bí danh (`SCALE30_EXIT=0`) |

Cần lặp lại ở tải đại diện production (với ổ lưu backup riêng và số liệu độ trễ I/O, JVM, hàng đợi thư và RPO/RTO đã duyệt) trước khi thay đổi cấu hình production.

### Điều kiện còn thiếu

- Bản Synthetic Full và chuỗi FFI đã tạo trước bản sửa cần khôi phục thử trên bản sao. Checksum hợp lệ chỉ xác nhận tệp nguyên vẹn. Giữ các chuỗi cũ và bản Full độc lập khi đánh giá khả năng phục hồi.
- Diễn tập DR đơn nút trên bộ dữ liệu mẫu (~6 MiB) và bài đo 30 tài khoản (~150,6 MiB) giữa hai VM cùng host VMware đã đạt đủ ba chế độ (`Full + Incremental`, `FFI`, `Synthetic Full`), ca từ chối bản sao hỏng, diễn tập đầu-cuối qua FTP FileZilla + Telegram và chế độ khôi phục ghi đè `--mode reset` trên đúng gói `0.3.39-1`; vẫn cần kiểm chứng khôi phục ở quy mô/RPO/RTO đại diện production và tình huống nhiều nút trong môi trường DR riêng (nếu hệ thống production có nhiều nút). Bản phát hành **`v0.3.39`** đã xanh 5/5 job CI và được công bố trên GitHub Releases kèm `.deb`, `.rpm` và `SHA256SUMS`.
- Production cần thống kê quy mô và tải, ngưỡng vận hành, RPO/RTO, dung lượng dự phòng và cửa sổ chạy. Chưa có dữ liệu đó để xác nhận giới hạn tải, thí điểm hoặc kết luận sẵn sàng triển khai. Các lượt test dùng miền và kho tách biệt. Dịch vụ kiểm tra chính tả đã báo dừng trong baseline lab. LDAP, mailbox, MTA chạy và các ca đo trước/sau xác nhận trạng thái dịch vụ và cron.

Hồ sơ cục bộ nằm dưới `dist/live-acceptance-20261219/`, `dist/live-scale-20261219/`, `dist/live-scale30-20261219/`, `dist/live-sfb-20261219/`, `dist/live-ffi-fixed-20261219/`, `dist/live-ldap-20261219/`, `dist/live-sftp-retest-20261219/`, `dist/live-smtp-20261219/`, `dist/live-ftp-20261219/`, `dist/live-telegram-20261219/` và `dist/release-0.3.39-1/`. Các nhật ký thô và gói kiểm thử được giữ ngoài Git.

## Mốc trước khi kết nối lại lab

## 1. Bằng chứng ngày 19/12/2026

Đã build lại trên Windows bằng Python 3.11 từ cây mã ứng dụng không đổi so với commit trên. Hai gói trùng từng byte với gói CI và build Linux lưu tại workspace ngày 18/12/2026. Đối chiếu 18/18 hash nguồn trong hồ sơ Linux trước đó; kiểm tra chuẩn ASCII/LF của mã đóng gói, cú pháp Python, metadata phiên bản, nội dung và quyền của 10 tệp payload trong từng gói, ba script cài/gỡ, SHA-256 header và payload RPM: đạt.

| Artifact | Kích thước (byte) | SHA-256 |
|---|---:|---|
| `zimbra-backup_0.3.38-1_all.deb` | 129272 | `acc838d353b187d64081e9db391304029a4b3b7150452b7cd5481573a095b4ce` |
| `zimbra-backup-0.3.38-1.noarch.rpm` | 136821 | `2072e928339f9c4ca37ff97bb9338fc970dce8bb263016b399ebcc86d15e7188` |

Hồ sơ cục bộ (không commit binary và nhật ký thô):

- `dist/acceptance-20261219/`: hai gói mới, `SHA256SUMS`, `SOURCE-SHA256SUMS`, `build.log`, `verify.log`.
- `dist/build-0.3.38-1/`: `suite-linux.log` (457/457), `recovery-linux.log` (9/9 nhóm A–I), `lock.log`, `packages.log`, `rpm-payload.log` và hash nguồn/gói của lượt trước.
- `dist/ci-0.3.38-1/`: hai artifact CI lưu tại máy phát triển, khớp hash với gói vừa build.

**Giới hạn:** đây không phải lượt chạy CI/Linux mới. WSL trả `Access denied`, Git Bash bị chặn khởi chạy. Kết nối TCP cổng SSH tới máy Zimbra test do chủ dự án chỉ định bị từ chối tại môi trường chạy (`10013`), nên chưa đăng nhập, chưa chạy thao tác trên server. Không có thay đổi mã ứng dụng hoặc bump version; cần xác nhận native install/upgrade/uninstall và các ca thực tế khi môi trường được cấp quyền. Không dùng kết quả mô phỏng để đóng ca Zimbra thật.

## 2. Ma trận nghiệm thu

Trạng thái: **PASS** = xác minh trong lượt này; **PRIOR** = bằng chứng cũ đã đối chiếu hoặc được ghi nhận, cần đáp ứng điều kiện còn thiếu; **BLOCKED** = chưa đủ môi trường, dữ liệu hoặc phê duyệt; **FAIL** = đã chạy ca nhưng không đạt. Chỉ người nghiệm thu được phân công mới chuyển cổng giai đoạn thành đạt. Mỗi dòng cập nhật thêm người thực hiện/duyệt, giờ UTC+7, cấu hình ẩn danh, log, mã thoát, kết quả và sai lệch khi chạy thật.

| ID | Ca kiểm thử / điều kiện đạt | Trạng thái | Bằng chứng / việc còn thiếu |
|---|---|---|---|
| A01 | Commit ứng viên, định danh version và nguồn khớp | PASS | 18/18 hash nguồn khớp hồ sơ Linux; đóng gói `0.3.38-1` |
| A02 | Build DEB/RPM, đúng phiên bản/kiến trúc, checksum và payload | PASS | Hai gói trùng byte artifact CI lưu cục bộ; `verify.log` |
| A03 | Cú pháp, unit/E2E mock, hồi quy lỗi dữ liệu và khóa đồng thời | PRIOR | 457/457 + 9/9 nhóm A–I, khóa đạt ở lượt Linux 18/12; không chạy lại được ngày 19/12 |
| A04 | CI đúng ứng viên, cài mới/nâng cấp/gỡ gói trên Linux hỗ trợ | PRIOR | Artifact CI khớp; cần xác nhận log CI và cả đường nâng cấp/gỡ trên hệ đích |
| A05 | Ma trận tính năng, phạm vi và giới hạn sản phẩm, tài liệu đúng phiên bản | BLOCKED | Hoàn thiện đối chiếu từng phần trong B; không cam kết tính năng ngoài phạm vi |
| B01 | Full + Incremental, thư Unicode, thư mục, tệp đính kèm, restore lặp không trùng | PRIOR | 4/4 thư trên lab ở lượt trước; chạy lại từ đúng gói `0.3.38-1` |
| B02 | Mailbox trống/lớn, nhiều thư mục, thư sát mốc incremental, thay đổi/xóa | BLOCKED | Nạp dữ liệu tổng hợp, đối chiếu từng đối tượng; ghi giới hạn xóa của Incremental OSE |
| B03 | Lịch, danh bạ, alias/DL, chữ ký/bộ lọc/quota/LDAP trong phạm vi hỗ trợ | BLOCKED | Đối chiếu trước/sau và danh sách ngoại lệ; không ghi vào mailbox/LDAP thật |
| B04 | Mọi menu/CLI công khai, input sai, quyền thiếu, timeout, hủy, concurrency | PRIOR | Test mock; bổ sung lab theo ma trận chức năng |
| B05 | FFI: Full A + Incr B + Incr C, gộp, tải toàn chuỗi, restore đủ A+B+C | BLOCKED | Cần Zimbra lab và kho độc lập; mock chưa thay thế restore thật |
| B06 | FFI: gián đoạn gộp, thiếu tệp, checksum sai, hết chỗ, lỗi công bố manifest | PRIOR | Hồi quy mô phỏng bảo vệ thế hệ; lặp trên kho lab tách biệt, kiểm tra restore thế hệ cũ |
| B07 | Synthetic Full tạo từ nhiều incremental, tải riêng không cần nguồn, restore đủ | BLOCKED | Cần Zimbra lab, máy đích độc lập và tổng hợp dữ liệu để đối chiếu |
| B08 | Synthetic Full lỗi nguồn, checksum, hết chỗ, gián đoạn công bố; giữ chuỗi cũ | PRIOR | Kiểm thử mô phỏng; lặp trên kho lab và kiểm tra khôi phục chuỗi tốt |
| B09 | SFTP: upload, verify, download, restore, namespace, retry và xóa bị từ chối | PRIOR | Lượt SFTP thật trước đó; hoàn tất restore từ bản tải về đúng ứng viên |
| B10 | FTP/FTPS nếu dùng: xác thực, TLS, round-trip, gián đoạn, quyền và quota | BLOCKED | Cần đích thử riêng; chỉ duyệt giao thức thực tế sử dụng |
| B11 | Notification: đủ các trạng thái, không gửi ra ngoài, không lộ token/mật khẩu | BLOCKED | Cần mailbox/endpoint nhận thử và rà log/process/tệp tạm |
| DR01 | Full + Incremental phục hồi trên Zimbra mới, chỉ dùng kho độc lập | BLOCKED | Máy đích sạch, RPO/RTO được duyệt; đo cả thời gian dựng/tải/verify/restore |
| DR02 | FFI phục hồi trên môi trường DR, chỉ dùng chuỗi độc lập | BLOCKED | Đạt B05/B06, cùng điều kiện DR01 |
| DR03 | Synthetic Full độc lập phục hồi trên môi trường DR | BLOCKED | Đạt B07/B08, cùng điều kiện DR01 |
| DR04 | Chuỗi hỏng bị chặn trước ghi; còn bản độc lập tốt, phục hồi thử được | BLOCKED | Chỉ tạo hỏng trên bản sao test; không thay đổi bản gốc |
| D01 | Baseline chỉ đọc 7–14 ngày hoặc một chu kỳ đầy đủ | BLOCKED | Thu thập song song A/B qua quản trị viên; dữ liệu tổng hợp, không truy cập thư thật |
| D02 | Ngưỡng tải/dừng, RPO/RTO, cửa sổ, người trực, bản backup độc lập và rollback được duyệt | BLOCKED | Chủ hệ thống điền thông số và ký duyệt trước benchmark/pilot |
| C01 | Tải đại diện, 1/2/4 worker, >=3 lần/cấu hình; Full/Incremental/FFI/Synthetic Full/verify | BLOCKED | Cần D01/D02, môi trường cách ly và thống kê tải đã ẩn danh |
| C02 | Upload/download, restore/batch restore, chồng lịch, dung lượng đỉnh và dự phòng | BLOCKED | Đo I/O, RAM/JVM, queue mail, băng thông, khóa và RPO/RTO, không tăng worker khi chưa đạt |
| E01 | Change plan và pilot riêng một mailbox thử, một worker, không retention | BLOCKED | Chỉ bắt đầu sau A–D, DR và phê duyệt production riêng |
| E02 | Pilot qua chu kỳ đủ, restore/verify đạt, không P0/P1 và có rollback | BLOCKED | Ngưỡng chủ hệ thống duyệt; giữ backup cũ, dừng ngay khi có sai lệch |
| F01 | Mở rộng nhóm nhỏ, đo tải và duyệt từng bước | BLOCKED | Thực hiện sau E02; không tự tăng quy mô |
| F02 | Nghiệm thu phạm vi mục tiêu và bàn giao; retention duyệt riêng | BLOCKED | Đạt SLA/RPO/RTO, giải quyết P0/P1 và ký nghiệm thu |

## 3. Quy trình tiếp tục khi có Linux/Zimbra lab

1. Chạy trên máy Linux phát triển hoặc runner cô lập (không phải production): `bash tests/recovery.sh`, `bash tests/run_tests.sh`. Lưu mã thoát và log đã khử bí mật; build bằng `python3 packaging/build_deb.py` và `python3 packaging/build_rpm.py`, đối chiếu SHA-256 với ứng viên và kiểm tra gói bằng `dpkg-deb`/`rpm` tương ứng. Chỉ cài/nâng cấp/gỡ trên VM lab được phép.
2. Trên Zimbra test đã xác nhận là môi trường riêng, ghi lại trạng thái dịch vụ, danh sách miền và checksum lịch đã ẩn danh trước khi thử. Dùng mailbox/miền `.test`, ID job, trạng thái và kho riêng; chọn đúng gói vừa xác minh. Kiểm tra scope từng lệnh trước ghi; không đặt password/token trên dòng lệnh hoặc lưu trong repo.
3. Thực hiện B01–B11 và DR01–DR04 theo kế hoạch; ưu tiên FFI/Synthetic Full round-trip, dữ liệu Unicode và hash tệp đính kèm; mọi thao tác inject lỗi chỉ trên kho sao chép. So sánh từng mục, không chỉ đếm số thư. Giữ dữ liệu test và bằng chứng cho tới khi người duyệt xác nhận cleanup chỉ nhắm đúng đối tượng tạo ra.
4. Yêu cầu quản trị viên cung cấp baseline và ngưỡng đã duyệt để chạy benchmark đại diện. Chỉ mở pilot khi toàn bộ gate đạt; quyền truy cập máy test không phải quyền thay đổi production.

## 4. Quyết định gate

**Build và kiểm tra gói: PASS. Sẵn sàng production: BLOCKED.** Các báo cáo kiểm thử cũ được bảo toàn và đối chiếu hash nhưng chưa thay thế những ca Zimbra thật, DR, benchmark và pilot còn thiếu. Không cài hoặc phát hành gói lên production từ kết quả lần này.
