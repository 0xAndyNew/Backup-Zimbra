# Kế hoạch kiểm tra và sửa lỗi Backup-Zimbra

Cập nhật 18/12/2026 · Mốc khảo sát `0.3.37-1` · Git `b57f772` · **Đã kiểm tra gói thử trên máy test**

**Ưu tiên bảo vệ bản sao đầy đủ gần nhất.** Trên phiên bản trước khi sửa, trong thử nghiệm với hai tài khoản, một lần đọc LDAP thất bại khiến tác vụ chỉ sao lưu một tài khoản. Tác vụ vẫn báo thành công và dọn bản cũ khi `KEEP_COUNT=1`. Một phép thử khác cho thấy khôi phục có thể báo thành công dù không nhập hộp thư nào.

Đây là kết quả trên dữ liệu giả lập. Chưa có bằng chứng rằng máy chủ đang dùng phiên bản, cấu hình hoặc bản sao gặp những tình huống này. Chưa kiểm tra được tình trạng gửi nhận thư, dung lượng thực tế hoặc khả năng phục hồi của dữ liệu thật.

## Kết quả sửa tại thư mục làm việc

Đã bổ sung [kiểm thử hồi quy A–I](./tests/recovery.sh) bằng dữ liệu tổng hợp và thiết bị giả lập. Các mục 2–3 bên dưới lưu lại hiện tượng trước khi sửa và tiêu chí nghiệm thu. Bảng này cho biết phần đã thực hiện và phần cần kiểm tra trong môi trường riêng.

| Nhóm | Thay đổi đã có trong mã | Việc cần lưu ý khi vận hành |
|---|---|---|
| A, B | Dừng khi không đọc đủ LDAP. Đối chiếu danh mục tệp với checksum, ghi manifest qua tệp tạm, kiểm tra trước khi công bố. Bản thiếu hộp thư được đánh dấu `PARTIAL`, giữ bản trước và bỏ qua tải lên. | `PRUNE_TIMING=before` được hoãn đến sau xác minh. Bản Full thiếu được giữ riêng ngoài hạn mức. Dự trù chỗ trống cho hai thế hệ, tệp tạm và bản thiếu. Kiểm tra phạm vi thực tế bằng danh sách độc lập nếu nguồn LDAP tự trả danh sách thiếu mà không báo lỗi. |
| C, D | Kiểm tra chuỗi, TGZ và tài khoản trước khi ghi. Lưu trạng thái cần trả vào `status-recovery.*` tại thư mục trạng thái của công cụ. Xác nhận lại sau khi ghi và giữ nhật ký nếu chưa xác nhận được. | `--only mailbox` yêu cầu `--create-missing` nếu thiếu đích. Tài khoản ngừng hoạt động cần `--allow-activation` khi nhập thư. `--yes` không thay thế các cờ đó. Khôi phục có LDAP vẫn có thể thay đổi thông tin, trạng thái và quyền theo bản sao. |
| E, G | Dùng chung kiểm tra nguồn, tác vụ, bản cha, số bước và mốc thời gian. Giữ thế hệ FFI cũ trong `.ffi-recovery-<job>` đến khi chuỗi mới đạt kiểm tra. `backup clean-pending --dry-run` liệt kê trước khi dọn. | Khi phát hiện thư mục phục hồi sau gián đoạn, bảo toàn cả hai thế hệ, kiểm tra `READY` và xác minh trên bản sao tách biệt. Không tự xóa thư mục để bỏ chặn. Nếu FFI hoặc Synthetic Full có bước thiếu, đánh giá dung lượng và tải rồi mới lên lịch `--force-full`. |
| F | Tách đích theo máy và tác vụ. Tên bản sao gồm SHA-256 của manifest. Truyền manifest cuối cùng. Kiểm tra các cặp tệp, chủ sở hữu và chuỗi trước khi dọn. | Thư mục cũ không được dọn tự động. Bản tăng dần sẽ bị chặn tải nếu thiếu bản cha tại đích mới. Cần dự kiến một bản Full cho lần chuyển kho. Khi FFI đổi thế hệ, tính thêm chi phí truyền lại các bước. Chưa đọc lại toàn bộ TAR từ máy chủ thật. |
| H, I | Báo lỗi đọc cron, kiểm tra thư mục theo tác vụ, tách tệp tạm từng lượt, đối chiếu lại danh sách sau khi lấy khóa. Xem trước kiểm tra dữ liệu cục bộ. CI kiểm tra cú pháp từng tệp. | `doctor` có truy vấn dịch vụ và tạo tệp tạm. `restore --dry-run` không xác nhận trạng thái tài khoản trực tiếp. Tác vụ có cảnh báo có thể vẫn trả mã 0. Theo dõi cả `RESULT`, `remote_failed`, số tài khoản lỗi và cảnh báo lưu trữ. |

**Kiểm thử ngoại tuyến ngày 17/12/2026.** [Bộ kiểm thử tổng thể](./tests/run_tests.sh) đạt **457/457 bài**, mã thoát 0. [Bộ hồi quy](./tests/recovery.sh) đạt **9/9 nhóm A–I**. Cả hai chạy trên Git Bash với dữ liệu tổng hợp. Đã kiểm tra cú pháp riêng 12 tệp Bash, 3 tệp sh và 3 tệp Python. Các ca FTP cũ từng yêu cầu xóa dựa trên tên tệp đã chuyển sang kiểm tra bảo toàn dữ liệu khi thiếu thông tin. Bộ hồi quy kiểm tra cả trường hợp được phép dọn và trường hợp phải dừng. Đã mô phỏng lỗi khi đổi số bước FFI và xác minh lại chuỗi cũ, chặn dọn khi thời gian bản vừa tạo lùi so với bản trước, tải lên rồi tải xuống trọn chuỗi 3 bước qua SFTP giả lập, từ chối manifest bị sửa và ẩn bản chưa công bố. Không cộng các lượt chạy lại riêng lẻ vào tổng số bài.

### Kiểm tra trên Linux và máy test ngày 18/12/2026

| Môi trường | Việc đã xác minh | Kết quả |
|---|---|---|
| Ubuntu WSL2, Bash 5.3, mạng cách ly | Bộ tổng thể, các ca A–I và hai tiến trình tranh chấp khóa thật | **457/457 bài**, **9/9 nhóm**. Tiến trình thứ hai bị chặn và lấy được khóa sau khi tiến trình đầu nhả khóa. |
| Kiểm tra gói DEB và RPM | Đối chiếu nội dung gói với mã nguồn, xác minh SHA-256, chạy `--version` từ DEB đã giải nén | Đạt. Bản thử và nhật ký nằm trong `dist/preflight-20261218-194958/`. |
| Máy test Ubuntu 22.04.5, Zimbra 10.1.20 FOSS | Chạy `doctor` từ gói DEB đã giải nén và đọc trạng thái tài khoản qua LDAP theo lô | **11 đạt, 1 cảnh báo, 0 lỗi**. SOAP xác thực được ở cổng 7071, REST ở cổng 8443 phản hồi. Cảnh báo do thư mục thử dùng chung phân vùng với Zimbra. Batch LDAP đọc được 4 tài khoản thường. |
| Máy test Zimbra thật | Xuất backup của một hộp thư trống không có quyền quản trị, xác minh SHA-256 và chạy `restore --dry-run` | Đạt. Một ca riêng trên bản sao tổng hợp xác nhận xem trước từ chối TGZ sai checksum. |
| Khôi phục thư có dữ liệu trên Zimbra thật | Nạp 3 thư mẫu, chạy Full, nạp thư thứ tư rồi chạy Incremental. Khôi phục chuỗi sang tài khoản khác hai lần và kiểm tra cơ chế tạm kích hoạt. | Cả hai lượt đọc lại đều có **4/4 thư** trong đúng thư mục, mỗi thư có đúng một bản. Tiêu đề, nội dung tiếng Việt và SHA-256 của hai tệp đính kèm khớp dữ liệu gốc. Khôi phục không có cờ cho phép bị chặn khi đích ở `maintenance`. Sau khi cho phép tạm kích hoạt và nhập thư, trạng thái trở lại `maintenance`. |
| SFTP thật trên máy test | Tải Full và Incremental lên, chọn chuỗi từ danh sách, tải về, đối chiếu TGZ và thử giữ một chuỗi | Đạt. Chặn tải Incremental khi thiếu Full. Sau khi dọn chỉ còn chuỗi đầy đủ mới nhất. Đã xóa thư mục thử do lần chạy tạo. |

Sau khi thử gói DEB mới nhất, cả 18 dịch vụ được liệt kê vẫn báo `Running`. SHA-256 của crontab Zimbra khớp trước và sau thử nghiệm. Các lần chạy dùng vùng trạng thái riêng, tắt thông báo và tải FTP/SFTP. Thư mục thử cùng bản sao trên máy test đã được dọn.

Lượt khôi phục có dữ liệu chỉ ghi vào hai tài khoản tạm trong một miền `.test`. Bước dọn ban đầu báo miền còn hai tài khoản sau lệnh xóa qua LDAP. Đã dùng lệnh quản trị SOAP để xóa đúng hai tài khoản thử, đọc lại LDAP để xác nhận, sau đó xóa miền thử. Kiểm tra cuối thấy cả 18 dịch vụ đang chạy. Nhật ký lưu tại `dist/live-mail-e2e-20261218/`.

CI chọn đúng tên gói mà trình đóng gói sinh ra. Bước cài thử DEB tạo tài khoản hệ thống `zimbra` trên máy chạy CI nếu cần để đáp ứng điều kiện của trình cài.

Bộ thử menu đã cập nhật theo câu hỏi xác nhận quyền tạm kích hoạt tài khoản. Các ca xem trước chọn "no" rồi kiểm tra bản sao. Các ca hồi quy kiểm tra cờ cho phép khi chọn "yes" và xác nhận menu dừng nếu xem trước thất bại.

**Phạm vi nghiệm thu.** Gói thử giữ mã phiên bản `0.3.37-1`. Các bước Zimbra trên máy test chạy từ thư mục giải nén riêng. Ca giao diện chạy các menu 1–10 bằng dữ liệu và lệnh giả lập. Thử nghiệm thực tế xác nhận Full và Incremental trên dữ liệu thư tổng hợp, khôi phục hộp thư qua Zimbra, đọc LDAP, Dry-run và SFTP. Lịch, danh bạ, khôi phục toàn bộ LDAP và các chuỗi FFI/Synthetic Full vẫn cần diễn tập với dữ liệu tương ứng trên máy test. FTP/FTPS, thông báo và nâng cấp vẫn được đánh giá bằng bộ mô phỏng hoặc kiểm tra gói.

**Đo chi phí xác minh.** Ba lượt trên hệ thống tệp Linux của WSL2 với 8 tệp TGZ tổng hợp khoảng 256 MiB cho kết quả tạo manifest trong 0,71–0,74 giây và xác minh SHA-256 trong 0,72–0,80 giây. Đây là phép đo phần xử lý tệp cục bộ. Cần đo riêng tải khi trích xuất hộp thư lớn, gộp FFI và ghi lên kho lưu trữ sẽ dùng khi vận hành.

**Bản đóng gói `0.3.38-1`.** Gói DEB, RPM, checksum và nhật ký tạo gói nằm trong `dist/build-0.3.38-1/` sau khi chạy kiểm thử cục bộ. So với mã dùng để diễn tập khôi phục thư trên máy test, bản đóng gói mới chỉ đổi số phiên bản và dữ liệu mô phỏng cập nhật. CI xuất gói cùng `SHA256SUMS` sau khi kiểm thử thành công. Các lệnh tải ở README vẫn trỏ đến bản GitHub Release đã công bố.

## 1. Việc cần làm trước khi thử trên hệ thống thật

1. **Giữ nguyên dịch vụ và lịch đang chạy.** Xem số liệu giám sát và nhật ký có sẵn trước. Không chạy thêm tác vụ sao lưu, thử gửi thư, đồng bộ cron, nâng cấp, gỡ gói, khởi động lại dịch vụ hay khôi phục trên hệ thống đang phục vụ người dùng.
2. **Xác định điểm khôi phục còn dùng được cho từng tác vụ.** Ưu tiên nơi chỉ giữ một bản, có cảnh báo thiếu tài khoản, dùng chung kho từ xa hoặc vừa gộp bản tăng dần. Đối chiếu cả bản cục bộ và bản độc lập. Nếu chưa rõ, đánh dấu “chưa xác minh”.
3. **Giữ lại bằng chứng.** Không chạy `backup clean-pending` sau sự cố gộp bản sao. Không xóa, đổi tên hay sửa manifest tại kho gốc. Nếu phát hiện nguy cơ mất bản cuối trước lịch tiếp theo, báo ngay cho quản trị viên lưu trữ để bảo vệ phiên bản đó theo quy trình thay đổi được duyệt, kèm kiểm tra đủ dung lượng. Không tự ý tắt toàn bộ lịch sao lưu.
4. **Chỉ kiểm tra nội dung trên bản sao tách biệt.** Ưu tiên bản sao sẵn có trên thiết bị độc lập, gắn chỉ đọc tại máy kiểm thử. Không quét hoặc tính lại toàn bộ SHA-256 trên đĩa đang phục vụ thư. Nếu chưa có bản tách biệt, dừng ở bước đánh giá nhật ký và lập phương án sao chép riêng.

## 2. Phạm vi và bằng chứng

Đã xem luồng CLI, giao diện menu, cấu hình, lịch chạy, sao lưu, khôi phục, FTP/SFTP, thông báo, chẩn đoán, cập nhật, đóng gói và kiểm thử. Ở mốc khảo sát đã kiểm tra cú pháp **từng tệp** bằng Git Bash 5.2.37 trên Windows cho 11 tệp Bash và 3 tệp sh, cùng 3 tệp Python bằng bộ phân tích cú pháp. Tất cả đều đạt.

[Bộ kiểm thử tổng thể](./tests/run_tests.sh) giả lập Zimbra, cron, lưu trữ và truyền dữ liệu. Đã chạy phiên bản gốc trên Git Bash với mã thoát 0. Khóa thật trên Linux và hoạt động của máy chủ vẫn cần kiểm tra riêng.

Các phép thử bổ sung dùng thư mục tạm, tệp TGZ tạo cục bộ và hàm giả lập cho những thao tác với hệ thống ngoài. Chúng kiểm tra quyết định của chương trình, không đo tốc độ Zimbra, không xác nhận khả năng ghi trên FTP/SFTP thật. Không sử dụng thư thật hoặc thay đổi mã trên máy chủ. Bảng dưới đây tóm tắt **6 nhóm P0 và 3 nhóm P1** từ các phép thử này.

| Mức | Mã | Tình huống đã tái hiện | Tác động có thể xảy ra |
|---|---|---|---|
| P0 | A | LDAP đọc được 1/2 tài khoản, báo `ok`, ghi `failed_accounts_count=0`. Với mức giữ 1 bản, bản cũ bị dọn. Một bản thiếu TGZ do lỗi xuất thư cũng có thể thay bản đủ. | Mất điểm phục hồi cuối của tài khoản bị thiếu. |
| P0 | B | Giả lập lỗi công đoạn tính SHA-256, hàm ghi manifest vẫn trả thành công. Bỏ một dòng checksum của TGZ, kiểm tra vẫn đạt. | Bản sao chưa kiểm tra đủ có thể được công nhận. |
| P0 | C | Chọn tài khoản có trong `failed_accounts.txt` nhưng thiếu TGZ. Kiểm tra theo tài khoản đạt, bỏ qua nhập thư, báo thành công 0 B và trả mã 0. | Người vận hành tưởng đã phục hồi thư. |
| P0 | D | Lệnh giả lập trả trạng thái tài khoản về `maintenance` thất bại sau khi tạm chuyển sang `active`. Kết quả vẫn báo thành công và xóa tệp ghi trạng thái. | Trạng thái tài khoản có thể khác trước khi khôi phục. |
| P0 | E | Thư mục chứa bản nền hợp lệ đặt ở vị trí `.pending.old_base.*` bị lệnh dọn xóa. Hàm tổng hợp với một TGZ hỏng sao chép lại tệp, tính checksum mới thành công dù tar không đọc được. | Mất dữ liệu phục hồi sau gián đoạn hoặc lan truyền bản hỏng. |
| P0 | F | Hai mã tác vụ cùng tên bản sao và thư mục đích tạo cùng URL. Khi không đọc được manifest từ xa, hàm dọn vẫn yêu cầu xóa tệp giả lập. | Ghi đè hoặc dọn nhầm bản sao trên kho dùng chung. |
| P1 | G | Chuỗi có bước 0 và 2 vẫn được lên kế hoạch ghi bước 3, trong khi khôi phục từ bước 2 bị từ chối. Bước 1 trỏ sai bản cha vẫn được hàm ghép chuỗi chấp nhận. | Tạo thêm bản tăng dần không thể dùng hoặc ghép sai nguồn. |
| P1 | H | Giả lập đọc cron trả mã 2, `doctor` vẫn báo PASS cho cron và trả 0. Xem trước khôi phục với TGZ sai checksum vẫn hoàn tất. | Chẩn đoán thiếu bằng chứng. Xem trước chỉ xác nhận lựa chọn. |
| P1 | I | Mô phỏng một lượt chạy giữ khóa và dọn tệp khi đã có tệp chọn tài khoản và tệp checksum của lượt khác. Cả hai tệp đều bị xóa. | Hai phiên dùng chung vùng tạm có thể làm hỏng bước kiểm tra hoặc thay đổi dữ liệu đầu vào sau khi người vận hành xem trước. |

P0 cần xử lý trước khi cho phép phiên bản sửa thay thế bản sao cũ hoặc ghi vào Zimbra. P1 cần xử lý trước khi mở rộng triển khai. Mức độ phản ánh hậu quả có thể xảy ra, chưa có số liệu về tần suất thực tế.

## 3. Kế hoạch sửa và điều kiện nghiệm thu

Mỗi mục bắt đầu bằng một ca kiểm thử tái hiện trên nhánh riêng. Xác nhận ca đó phát hiện đúng lỗi trên phiên bản cũ, sau đó sửa và chạy lại cả ca lỗi lẫn ca hợp lệ. Các liên kết trỏ đến mã trong thư mục làm việc sau khi sửa.

### A. Bảo toàn phạm vi sao lưu và bản tốt cuối

Nguồn liên quan gồm [xuất LDAP](./lib/backup.sh#L821), [xuất từng hộp thư](./lib/backup.sh#L1233), [chính sách giữ bản](./lib/backup.sh#L502) và [dọn sau khi ghi](./lib/backup.sh#L2820).

- Lưu riêng danh sách dự kiến sau khi áp dụng phạm vi và loại nhóm thư. Đối chiếu từng tài khoản với kết quả LDAP, TGZ, delta rỗng hợp lệ, lỗi và tài khoản đã xác nhận bị xóa. Đọc LDAP thất bại cần được thử lại có giới hạn và ghi nhận nếu chưa xác định được nguyên nhân.
- Giữ các hộp thư đã xuất thành công. Đánh dấu bản thiếu là `PARTIAL`, hiển thị số dự kiến, số thành công và số lỗi trên CLI, menu, log và thông báo. Phân biệt lỗi đọc danh sách với danh sách thật sự rỗng. Lần sau xuất lại đầy đủ cho tài khoản còn thiếu.
- Chặn dọn trước và sau, gộp thay thế, cũng như dọn từ xa nếu chưa có bản thay thế an toàn. Chỉ tính bản đủ điều kiện vào số bản cần giữ. Khi thiếu chỗ, dừng tác vụ mới và báo động. Không tự hạ mức dự phòng.
- **Đạt khi** các ca lỗi LDAP 1/2, lỗi xuất TGZ 1/2, gián đoạn và hết chỗ đều giữ được bản tốt trước đó với mức giữ 1 và 2, cả `before` và `after`. Lần chạy bù phải phục hồi đủ tài khoản rồi mới xét dọn.

### B. Kiểm tra tính đầy đủ trước khi công bố bản sao

Xem [ghi manifest](./lib/backup.sh#L276), [xác minh](./lib/backup.sh#L120) và [đổi tên thư mục tạm](./lib/backup.sh#L2807).

- Ghi manifest vào tệp tạm cùng ổ. Bắt lỗi rõ ràng từ từng công đoạn liệt kê, sắp xếp, tính hash, ghi và đổi tên. Trong khối điều kiện Bash, việc kiểm tra tệp khác rỗng có thể che lỗi trước đó.
- Đối chiếu hai chiều giữa tệp phải có, tệp thực tế và danh sách checksum. Từ chối dòng thiếu, trùng, sai định dạng hoặc số lượng không khớp. Khi kiểm tra một tài khoản, bao gồm cả thông tin lỗi liên quan. Phân biệt kiểm tra toàn vẹn tệp với xác nhận đủ dữ liệu cho phạm vi đã chọn.
- Xác thực dữ liệu ngay trong giai đoạn tạm trước khi công bố. Đo riêng chi phí đọc lại và kiểm tra sâu trên máy độc lập. Bản cũ thiếu thông tin cần hiển thị mức xác minh thực tế, giữ nguyên dữ liệu gốc.
- **Đạt khi** lỗi giữa chừng, manifest chỉ có tiêu đề, thiếu một dòng TGZ hay TGZ hỏng đều chặn công bố bản đầy đủ và chặn dọn. TGZ hộp thư trống hợp lệ vẫn đạt, kể cả khi nhỏ hơn 200 byte.

### C. Chặn khôi phục thiếu dữ liệu trước khi ghi

Xem [kiểm tra trước khôi phục](./lib/restore.sh#L1204), [chặn tệp thiếu](./lib/restore.sh#L1589) và [tính kết quả](./lib/restore.sh#L1640).

- Lập bảng theo tài khoản và từng bước với các trạng thái có bản đầy đủ, có delta, không thay đổi, chưa tồn tại, lỗi hoặc chưa rõ. Ghi rõ khi một bước tăng dần thực chất chứa bản đầy đủ của tài khoản mới hoặc được xuất bù.
- Kiểm tra toàn bộ phạm vi trước lệnh ghi LDAP hay nhập thư đầu tiên. Nếu thiếu bản nền hoặc có khoảng trống chưa được bù, dừng, nêu rõ tài khoản và bước. Chỉ khôi phục phần tốt khi người vận hành chọn lại phạm vi hợp lệ. Không bỏ qua dữ liệu thiếu trong chế độ thay thế hộp thư.
- Tách bộ đếm đã nhập, không có thay đổi, bỏ qua và lỗi. Xác định thành công dựa trên kết quả thực tế từng tài khoản. Một hộp thư rỗng hợp lệ vẫn được chấp nhận.
- **Đạt khi** bản thiếu TGZ, có cả TGZ và `.empty`, sai hash hay tài khoản đã thất bại chưa được bù đều bị chặn trước mọi ghi. Bản đã xuất bù đầy đủ, delta rỗng hợp lệ và khôi phục chỉ LDAP có ca kiểm thử riêng.

### D. Bảo vệ trạng thái tài khoản và kết quả LDAP

Xem [dọn khi thoát](./lib/restore.sh#L1370), [kích hoạt tạm](./lib/restore.sh#L1545), [trả trạng thái](./lib/restore.sh#L1290) và [dọn tệp của phiên](./lib/common.sh#L708).

- Mặc định giữ trạng thái tài khoản hiện hữu khi chỉ khôi phục thư. Không tự kích hoạt tài khoản đang khóa hoặc bảo trì nếu chưa có quyết định rõ ràng. Tách lựa chọn tạo tài khoản hoặc tên miền còn thiếu khỏi thao tác chỉ nhập thư.
- Khi cần thay đổi tạm, ghi trạng thái ban đầu và trạng thái đích trước khi ghi vào Zimbra. Lưu nhật ký phục hồi riêng, giới hạn quyền đọc, ngoài vùng dọn tệp tạm. Kiểm tra kết quả từng bước và đọc lại trạng thái sau cùng.
- Lỗi trả trạng thái phải tạo cảnh báo ưu tiên cao, trả mã lỗi, giữ nhật ký chưa xử lý. Nếu phát hiện thay đổi đồng thời từ quản trị viên, dừng để đối chiếu. Tổng hợp cả lỗi ghi thuộc tính, nhóm thư, bộ lọc và bí danh vào báo cáo.
- **Đạt khi** lỗi ghi theo lô, ngắt tiến trình hoặc lỗi trả trạng thái không thể báo thành công. Có thể tiếp tục đối chiếu sau khởi động lại mà không nhập thư lần hai. Tài khoản ngoài phạm vi giữ nguyên.

### E. Gộp bản tăng dần và dọn thư mục tạm an toàn

Xem [tái sử dụng TGZ](./lib/backup.sh#L1542), [đổi bản nền FFI](./lib/backup.sh#L1974), [đánh số lại](./lib/backup.sh#L2008) và [dọn thư mục](./lib/backup.sh#L3096).

- Áp dụng cho cả Forever Forward Incremental (FFI, gộp bước cũ nhất vào bản nền) và Synthetic Full (tổng hợp bản đầy đủ từ các bước trước). Đối chiếu checksum gốc trước khi tái sử dụng TGZ, kể cả khi chỉ có một tệp. Không dùng checksum vừa tính lại để kết luận nguồn cũ hợp lệ.
- Chuẩn bị thế hệ mới riêng, kiểm tra từng liên kết và tệp. Ghi nhật ký các giai đoạn chuyển đổi, chuyển sang thế hệ mới sau khi hoàn tất, giữ thế hệ trước tới khi xác nhận có thể phục hồi. Hiện mã xóa bản nền cũ và bước tăng dần đầu trước khi sửa xong các bước còn lại.
- Tách bản nền dự phòng khỏi tên thư mục có thể dọn. Khi phát hiện chuyển đổi dang dở, chỉ báo cáo và bảo toàn các bên. Lệnh dọn cần chế độ liệt kê trước, nhận biết chủ sở hữu, khóa, thời điểm và loại dữ liệu. Không tự động xóa thư mục chưa phân loại.
- **Đạt khi** mô phỏng ngừng đột ngột ở từng lần đổi tên, lỗi sửa manifest và hết chỗ vẫn còn ít nhất một chuỗi đầy đủ đã xác minh. Chạy lại quy trình phục hồi hai lần cho cùng kết quả. Thử nghiệm hiện tại chỉ tái tạo trạng thái thư mục sau sự cố, chưa mô phỏng mất điện thật.

### F. Cách ly các tác vụ trên kho FTP/SFTP

Xem [tạo tên đích](./lib/backup.sh#L2178), [truyền và thử lại](./lib/backup.sh#L2328), [tính số bản giữ](./lib/backup.sh#L2556) và [xác định chủ bản sao](./lib/backup.sh#L2530).

- Dùng đường dẫn riêng theo mã nguồn máy chủ ổn định, mã tác vụ và mã chuỗi hoặc bản sao duy nhất. Tải lên tên tạm riêng, xác minh dữ liệu, chỉ công bố khi cả tệp và manifest đã hoàn chỉnh. Nếu kho không hỗ trợ đổi tên an toàn, dùng tên bất biến và dấu hoàn tất ghi sau cùng.
- Nhóm theo máy chủ, tác vụ và chuỗi **trước** khi tính số bản cần giữ. Hiện chương trình đếm chung rồi mới xem chủ của bản định xóa. Không đọc được manifest, không rõ chủ, danh sách chưa đủ hoặc thiếu bước thì bỏ qua dọn và cảnh báo. Áp dụng cả thư mục `chain-*` kiểu cũ.
- Đọc song song được bố cục cũ và mới. Giữ kho cũ chỉ đọc trong giai đoạn chuyển đổi. Với FFI, phải công bố đủ các bước đã đổi tên và đổi bản cha trước khi đánh dấu chuỗi mới có thể khôi phục.
- **Đạt khi** hai tác vụ cùng ngày và cùng tên tệp không ghi đè nhau, mỗi tác vụ còn đủ số bản. Thử mất mạng giữa hai tệp, danh sách không đầy đủ, mất manifest, lỗi xóa và tải lại chuỗi FFI. Đối chiếu bản tải xuống trên máy độc lập.

### G. Dùng chung quy tắc xác nhận chuỗi

Xem [lấy danh sách bước](./lib/backup.sh#L449), [lập kế hoạch](./lib/backup.sh#L590) và [ghép chuỗi khôi phục](./lib/restore.sh#L332).

- Dùng cùng phép kiểm tra trước khi nối thêm bước, tổng hợp, dọn, xác minh và khôi phục. Kiểm tra đúng nguồn, tác vụ, mã chuỗi, một bản nền duy nhất, loại từng bước, thứ tự liên tục, mã bản cha và mốc thời gian. Cho phép khoảng chồng lấn 300 giây mà mã hiện dùng.
- Không nối thêm bước vào chuỗi lỗi. Cách ly về mặt logic, giữ nguyên tệp và báo bước lỗi đầu tiên. Chỉ tạo chuỗi đầy đủ mới sau khi xác nhận đủ chỗ và còn trong cửa sổ tải cho phép.
- **Đạt khi** chuỗi 0–2, trùng số, sai cha, lẫn tác vụ, mốc thời gian lùi và bản nền hỏng đều bị chặn nhất quán. Chuỗi hợp lệ và các định dạng cũ được kiểm tra theo khả năng của từng định dạng.

### H. Chẩn đoán, xem trước và cảnh báo

Xem [doctor](./lib/zimbra_api.sh#L1886), [đọc cron](./lib/zimbra_api.sh#L2027), [xem trước](./lib/restore.sh#L1506) và [menu khôi phục](./lib/tui.sh#L1185).

- Phân biệt “chưa có cron”, “không đọc được” và “đã kiểm tra”. Đối chiếu lịch kỳ vọng theo từng tác vụ với cron hiện có. Nếu đọc cấu hình hoặc cron lỗi, thể hiện chưa xác minh hoặc thất bại. Không tự sửa cron. Kiểm tra ổ đích riêng của từng tác vụ.
- Hiện `doctor` có thể tạo thư mục, đặt quyền, tạo tệp tạm, xác thực SOAP và thăm dò REST. `restore --dry-run` thoát trước bước kiểm tra checksum. Không dùng kết quả của hai lệnh này làm bằng chứng duy nhất về khả năng phục hồi. Menu phải dừng khi xem trước thất bại.
- Tách trạng thái sao lưu cục bộ, truyền từ xa, dọn, gửi thông báo. Hiện [kết thúc job](./lib/backup.sh#L2935) vẫn trả 0 sau một số cảnh báo. Bổ sung kết quả máy đọc được, thỏa thuận mã thoát với hệ giám sát trước khi thay đổi tương thích.
- **Đạt khi** giả lập không đọc được cron, thiếu lịch, cấu hình lỗi, kho đích không sẵn sàng, truyền lỗi hoặc kênh thông báo lỗi đều hiển thị đúng. Xem trước phải ghi rõ đã xác minh những gì và không gọi lệnh ghi Zimbra.

### I. Tách tệp tạm giữa các phiên

Xem [tạo danh sách trước khi lấy khóa](./lib/restore.sh#L1364), [lấy khóa sau xác nhận](./lib/restore.sh#L1469), [xác minh độc lập](./lib/restore.sh#L1820) và [phạm vi dọn tệp của phiên](./lib/common.sh#L708).

- Tạo thư mục tạm riêng theo lượt chạy, chỉ cho phép tiến trình sở hữu dọn thư mục của mình. Tách hẳn dữ liệu phục hồi sau gián đoạn. Kiểm tra khóa và tình trạng hoạt động trước khi dọn phần còn sót.
- Sau khi lấy khóa, kiểm tra lại mã bản sao, chuỗi, danh sách người dùng và dấu kiểm của kế hoạch đã xác nhận. Nếu đầu vào biến mất hoặc thay đổi, hủy trước lệnh ghi đầu tiên và yêu cầu xem lại. Không giữ khóa suốt thời gian chờ người dùng trả lời.
- **Đạt khi** trên Linux, cho sao lưu kết thúc đúng lúc phiên khác đang xem trước hoặc kiểm tra checksum. Không mất tệp của phiên khác, không ghi khi đầu vào thay đổi. Phép thử ngoại tuyến chỉ xác nhận hành vi dọn tệp với trạng thái khóa mô phỏng.

## 4. Kế hoạch kiểm tra toàn hệ thống đang vận hành

Phần này dành cho quản trị viên khi có dữ liệu vận hành được phép sử dụng. Bắt đầu bằng báo cáo giám sát sẵn có trong 7–14 ngày, bao trùm ít nhất một chu kỳ đầy đủ. Không gửi thử thư, mở nội dung thư hay đưa địa chỉ thật, cấu hình chứa bí mật, token, tệp LDAP hoặc bản sao lên kênh trao đổi.

| Phạm vi | Dữ liệu đối chiếu | Điều kiện cần điều tra |
|---|---|---|
| Phiên bản, cấu trúc hệ thống | Phiên bản gói đã cài trên từng nút, vai trò LDAP, mailbox, MTA, proxy, vị trí kho và lịch | Khác phiên bản đang đánh giá, thiếu nút, nhiều nguồn dùng chung thư mục đích |
| Gửi nhận thư và truy cập | Độ trễ giao thư, độ tuổi và số thư chờ, lỗi SMTP/LMTP, IMAP, webmail, đăng nhập, proxy và mailboxd | Lỗi mới, hàng đợi tăng không giảm sau tác vụ, độ trễ vượt mức bình thường cùng giờ |
| Tài nguyên máy chủ | CPU, RAM, swap, JVM/GC, độ trễ I/O, dung lượng, inode, trạng thái mount, NFS và băng thông | Đĩa chứa thư dùng chung với vùng tạm, mount thay đổi, tràn bộ nhớ, thiếu chỗ cho lần chạy kế tiếp |
| Lịch và tiến trình | Thời điểm dự kiến so với bắt đầu, kết thúc, bỏ qua do khóa, thời gian tải từ xa, logrotate | Có lịch nhưng không có log, tác vụ chồng nhau, thời gian chạy kéo dài, thiếu bản sau nâng cấp |
| Phạm vi và tính toàn vẹn | Số tài khoản dự kiến, LDAP xuất được, TGZ, delta rỗng, lỗi, tài khoản mới hoặc đổi tên, nhóm thư | Chênh lệch không giải thích được, bản thiếu vẫn báo OK, chuỗi đứt, lỗi lặp lại trên cùng tài khoản |
| Khả năng phục hồi | Điểm phục hồi gần nhất **đã kiểm chứng** cho từng phạm vi, bản độc lập, thời gian phục hồi thử | Chưa có bản độc lập, chưa phục hồi thử, tuổi bản sao hoặc thời gian phục hồi vượt mục tiêu đã thống nhất |
| Vận hành và cảnh báo | Trạng thái cục bộ và từ xa, lịch sử cảnh báo nhận được, quyền đọc kho, phiên bản gói và khả năng quay lui | Kênh cảnh báo im lặng khi job lỗi, chỉ giám sát mã thoát, thiếu gói quay lui phù hợp |

**Biểu mẫu kết quả cho từng tác vụ**

| Mã ẩn danh | Phiên bản | Phạm vi dự kiến / đủ / lỗi | Điểm cục bộ và từ xa đã xác minh | Tuổi bản / RPO | Thời gian phục hồi thử / RTO | Kết luận và người xử lý |
|---|---|---|---|---|---|---|
| Chưa có dữ liệu | — | — | — | — | — | Chưa đánh giá |

RPO là khoảng dữ liệu tối đa được phép mất tính theo thời gian. RTO là thời gian tối đa để phục hồi dịch vụ. Cần thống nhất riêng cho từng nhóm hộp thư. Với mô hình tăng dần hiện tại, thử thêm trường hợp thư bị xóa hoặc di chuyển giữa các lần chạy. Không mặc định bản tăng dần tái tạo chính xác mọi thao tác xóa.

## 5. Tối ưu có đo lường

**Giảm số lần quét thư mục trạng thái.** [Vòng kiểm tra lỗi ban đầu](./lib/backup.sh#L1279) trước đây liệt kê lại toàn bộ tệp `.ok` và `.fail` sau ngưỡng 8. Khi đã có ít nhất một lần thành công thì điều kiện “chưa lần nào thành công” không thể đúng trở lại trong cùng tác vụ. Mã đã ghi nhớ điều này để ngừng quét ở vòng đầu, vẫn giữ bước đối soát từng tài khoản cuối tác vụ.

Đã mô phỏng riêng vòng lặp trên Git Bash với một tệp thành công tạo sau mỗi lượt, không chạy Zimbra. Một lượt quét gồm hai mẫu tên tệp. Thời gian dưới đây bao gồm tạo tệp và chỉ là kết quả một lần chạy.

| Số tài khoản giả lập | Lượt quét ban đầu | Lượt quét sau khi ghi nhớ thành công | Thời gian ban đầu | Thời gian mô phỏng cải tiến |
|---:|---:|---:|---:|---:|
| 100 | 92 | 1 | 0,126 giây | 0,072 giây |
| 500 | 492 | 1 | 0,792 giây | 0,346 giây |
| 1.000 | 992 | 1 | 1,686 giây | 0,635 giây |

Đã tận dụng kết quả đọc trạng thái LDAP theo lô khi chỉ khôi phục hộp thư. Chỉ các tài khoản cần kích hoạt tạm được truy vấn riêng trước khi ghi.

**Các hạng mục cần đo thêm trên máy thử**

- Đếm số lệnh ngoài, số lượt duyệt danh sách, CPU và RAM tại [chọn tài khoản](./lib/backup.sh#L776), [tìm tài khoản cần xuất đủ](./lib/backup.sh#L1140) và [tra cứu khi phục hồi](./lib/restore.sh#L614). So sánh phương án đọc danh sách một lần với tìm theo từng tài khoản. Giữ kết quả đối chiếu đúng khi có tài khoản mới, đổi tên, trùng tên gần giống và tên khác chữ hoa thường.
- [Kiểm tra ổ đĩa](./lib/common.sh#L653) hiện dựa vào dung lượng trống và so sánh với thư mục gốc Zimbra. Kiểm tra thêm thiết bị thực chứa thư, dữ liệu cơ sở dữ liệu, hàng đợi, vùng tạm và kho đích riêng từng tác vụ. Thiết bị có thể khác nhau khi lồng nhiều mount. Ước lượng đỉnh sử dụng bằng dữ liệu mới, không gian giải nén đồng thời, vùng gộp, phiên bản cần bảo toàn và mức dự phòng cho dịch vụ. Theo dõi cả inode. Dừng trước khi ghi nếu chưa đủ.
- Thử lần lượt 1, 2 và 4 tiến trình trên bản sao có tải mô phỏng, cùng tập dữ liệu, ít nhất ba lần mỗi cấu hình. Ghi thời gian hoàn tất, số lần gọi Java, CPU, RAM, độ trễ đĩa, lưu lượng và số hộp thư lỗi. Giữ số tiến trình thấp nhất đáp ứng cửa sổ sao lưu và không vi phạm ngưỡng dịch vụ. Không tăng song song trên máy thật chỉ dựa vào phép đo trên Windows.
- Kiểm tra tác vụ dài vượt giờ chạy kế tiếp. Tách số liệu thời gian xuất, gộp, truyền, dọn và tổng thời gian giữ khóa. Không bỏ khóa để chạy chồng.
- Đã chỉnh bước kiểm tra cú pháp trong [CI](./.github/workflows/ci.yml) và [bộ kiểm thử](./tests/run_tests.sh#L64) thành vòng lặp từng tệp. Một lần gọi `bash -n` hoặc `sh -n` với nhiều tên tệp chỉ phân tích tệp lệnh đầu tiên. Chạy thêm trên Linux với khóa thật, Bash 4.2 nếu còn hỗ trợ, Bash 5.x, mawk và gawk.

## 6. Thứ tự triển khai, điều kiện dừng và quay lui

| Giai đoạn | Phụ trách đề xuất | Công việc và điều kiện chuyển bước |
|---|---|---|
| 1. Đánh giá hiện trạng | Quản trị Zimbra và lưu trữ | Lập bảng ở mục 4. Xác định phiên bản cài đặt, bản tốt, chỗ trống, RPO/RTO, ngưỡng dừng và người quyết định quay lui. Thiếu dữ liệu thì giữ nguyên hệ thống. |
| 2. Bảo vệ ngay trong mã thử | Phát triển | Viết ca A–I trước. Chặn dọn bản chưa rõ chất lượng và chặn khôi phục thiếu. Sửa B, A, G để thống nhất cách đánh giá bản sao, sau đó I, C, D, E, F, H. Mỗi thay đổi có ca hồi quy và phương án tắt riêng. Chưa bật dọn tự động. |
| 3. Diễn tập độc lập | Kiểm thử và quản trị | Dùng máy Linux tách mạng sản xuất, LDAP và tên miền thử, chặn gửi thư ra ngoài, dùng hộp nhận giả lập. Kho đầu vào chỉ đọc, đầu ra riêng. Thử bản cũ và mới, từng tài khoản, nhóm, toàn phạm vi, lỗi giữa chừng, đồng thời và quay lui. |
| 4. Đối chiếu không ghi | Vận hành | So sánh kế hoạch chọn bản, chuỗi và danh sách dự kiến dọn trên bản sao. Chưa xóa gì. Nghiệm thu khi không còn mục P0/P1 chưa xử lý trong luồng sẽ bật, bộ kiểm thử đạt và khôi phục thử đạt RPO/RTO. |
| 5. Thí điểm có phê duyệt riêng | Quản trị thay đổi | Chỉ sau khi chấp nhận mức tải thử. Giữ bản tốt độc lập, lưu gói cũ và bản cấu hình, lịch đã duyệt. Chọn ngoài giờ cao điểm, một tác vụ phạm vi nhỏ với tài khoản thử, đích mới, một tiến trình, không dọn, không khôi phục lên máy thật. Không để thí điểm làm lỡ lịch hiện tại. |
| 6. Mở rộng từng nhóm | Vận hành và kiểm thử | Theo dõi ít nhất một chu kỳ đầy đủ của chế độ sử dụng, có bước tăng dần, gộp nếu áp dụng và thử phục hồi bản tải về trên máy độc lập. Chỉ mở dọn sau khi duyệt danh sách dự kiến và kiểm tra bản còn lại. |

**Cách đánh giá khôi phục thử.** Với dữ liệu giả lập có kết quả biết trước, đối chiếu số thư theo thư mục, mã định danh thư, nội dung và hash tệp đính kèm, thư tiếng Việt, thư trống, thư đến sát mốc chuyển bước, lịch, danh bạ, bí danh, nhóm, chữ ký, bộ lọc, quota và trạng thái. Thử nhập lại để phát hiện trùng. Xác nhận không ghi vào tài khoản ngoài phạm vi, cron Zimbra và dịch vụ giữ nguyên. Với dữ liệu thật được phép dùng trong môi trường tách biệt, chỉ lưu số liệu tổng hợp vào biên bản.

**Dừng ngay** nếu có lỗi dịch vụ mới, phát hiện ghi ngoài phạm vi, mất mount, thiếu dung lượng dự phòng, sai checksum, lệch số tài khoản chưa giải thích, đổi trạng thái ngoài kế hoạch hoặc nguy cơ vượt giờ chạy tiếp theo. Với tải tăng, dùng ngưỡng cảnh báo vận hành đã duyệt cho độ trễ thư, độ tuổi hàng đợi và I/O. Nếu chưa có ngưỡng, chưa thí điểm trên máy thật.

**Quay lui theo thứ tự**

1. Ngừng khởi chạy bước thử tiếp theo. Dừng có kiểm soát riêng tác vụ thử nếu cần, chờ tiến trình con kết thúc và khóa được giải phóng. Không xóa khóa, không dừng dịch vụ Zimbra.
2. Giữ nguyên cả hai thế hệ, thư mục tạm, nhật ký và bằng chứng lỗi. Nếu đang chuyển thế hệ FFI, đối chiếu nhật ký và bản đã xác minh trước khi chọn lại nguồn.
3. Quay về gói và cấu hình đã kiểm thử, chỉ phục hồi phần lịch thuộc công cụ nếu có thay đổi. Không gỡ sạch gói vì [script gỡ](./packaging/preremove.sh) có thể xóa cấu hình, tác vụ và log. Không đưa định dạng mới cho phiên bản cũ nếu chưa chứng minh tương thích.
4. So sánh lịch, dịch vụ, độ trễ, hàng đợi và điểm khôi phục với mốc trước thử. Nếu từng có ghi vào LDAP hoặc hộp thư, quay lui phần mềm không hoàn tác dữ liệu đó. Cô lập sự cố và dùng nhật ký từng tài khoản để lập phương án khắc phục riêng, không khôi phục đè hàng loạt.

Nếu yêu cầu tuyệt đối không tạo thêm tải cho máy chủ, chỉ thực hiện các phần ngoại tuyến với dữ liệu có sẵn. Mọi lần chạy mới trên máy thật đều cần đánh giá tải riêng.
