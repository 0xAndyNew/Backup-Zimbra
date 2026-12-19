# Kế hoạch hoàn tất kiểm chứng và triển khai an toàn trên Zimbra Production quy mô lớn

**Trạng thái:** Đã hoàn tất kiểm thử lab Zimbra 2 VM (Full+Incr, FFI, Synthetic Full, DR 4 ca, 30 tài khoản ~150,6 MiB, `--mode reset`, LDAP, SMTP, Telegram, SFTP, FileZilla FTP), xanh CI 5/5 và phát hành chính thức **`v0.3.40`** (tên file FTP/SFTP gọn không hậu tố hash, lưu thẳng `/full/`, `/incremental/`, `/account/`) ngày 19/12/2026; các cổng baseline/benchmark/pilot production vẫn chờ duyệt riêng.  
**Phiên bản hiện có:** `0.3.40-1` ([GitHub Release v0.3.40](https://github.com/0xAndyNew/Backup-Zimbra/releases/tag/v0.3.40)).  
**Mục tiêu:** Có bằng chứng cho từng tính năng, khôi phục được dữ liệu, đo được giới hạn tải và triển khai theo từng bước có thể dừng/quay lui mà không làm gián đoạn thư.

Kế hoạch này bổ sung cho [kế hoạch kiểm tra Zimbra hiện có](./KE_HOACH_KIEM_TRA_ZIMBRA.md). Không chạy lệnh ghi dữ liệu, thay đổi lịch, cập nhật gói, xóa bản sao hay khôi phục trên production nếu chưa có thay đổi riêng được duyệt, cửa sổ thao tác, bản sao độc lập và người chịu trách nhiệm tại chỗ. Mật khẩu, token, địa chỉ người dùng và nội dung thư thật không được đưa vào báo cáo hoặc commit.

## 1. Bằng chứng hiện có và phần còn thiếu

Kết quả các lượt kiểm thử mới, lỗi phát hiện, gói thử và điều kiện còn thiếu được ghi ở đầu [hồ sơ nghiệm thu](./docs/NGHIEM_THU_PRODUCTION.md). Bảng dưới đây ghi mốc ban đầu của kế hoạch.

| Hạng mục | Bằng chứng hiện có | Còn phải hoàn tất |
|---|---|---|
| Kiểm thử tự động | Bộ kiểm thử và hồi quy đạt trên mã `0.3.38-1`; CI Linux/RPM/DEB thành công | Lưu đúng log và mã nguồn tương ứng với bản phát hành sẽ triển khai; chạy lại sau mọi sửa đổi |
| Zimbra thử nghiệm | Full + Incremental với thư tổng hợp; khôi phục lặp lại đúng 4/4 thư, thư mục, tiêu đề/nội dung tiếng Việt và hash tệp đính kèm; tài khoản maintenance được trả về đúng trạng thái | Lặp lại trên gói chính xác `0.3.38-1`; thêm kiểm tra lịch, danh bạ, nhóm, bí danh, quota, thư mục và LDAP theo phạm vi sản phẩm |
| FFI | Có kiểm thử mô phỏng và bảo vệ chuyển thế hệ | Chưa diễn tập chuỗi có thư thật tổng hợp trên Zimbra thử nghiệm, bao gồm gián đoạn và phục hồi |
| Synthetic Full | Có kiểm thử mô phỏng | Chưa tạo, xác minh, tải xuống và khôi phục Synthetic Full từ chuỗi thư tổng hợp trên Zimbra thử nghiệm |
| Đích từ xa | SFTP đã được thử với truyền, checksum và dọn; FTP/FTPS và email/thông báo chủ yếu qua mô phỏng | Kiểm tra từng giao thức/kênh thực tế được dùng, bằng tài khoản và kho thử riêng |
| Khả năng chịu tải lớn | Có phép đo cục bộ nhỏ và hướng dẫn đo trong kế hoạch hiện có | Chưa có benchmark với quy mô, kích thước hộp thư, tốc độ đĩa, mạng và kho lưu trữ tương tự production |
| Production | Chưa có xác nhận hiện trạng production hay diễn tập trên bản sao production | Lập baseline, phê duyệt ngưỡng vận hành, chạy thử trên bản sao cách ly, sau đó mới xem xét pilot |

Không diễn giải “CI xanh” hay “4/4 thư” là xác nhận toàn bộ tính năng hoặc xác nhận sẵn sàng production. Chỉ đóng mục khi có bằng chứng tái lập được ghi trong hồ sơ nghiệm thu.

## 2. Nguyên tắc bảo vệ dịch vụ thư

1. Giữ nguyên lịch backup hiện tại trong các giai đoạn kiểm tra và pilot. Tác vụ thử có ID, thư mục đích, tài khoản, miền và kho riêng; không dùng chung namespace với job đang chạy.
2. Bắt đầu bằng đọc trạng thái và phân tích bản sao. Không gửi thư ra ngoài, không thao tác hộp thư người dùng thật, không restore đè, không chạy retention/clean trên kho đang dùng.
3. Tạo dữ liệu kiểm thử tổng hợp, chặn SMTP outbound, dùng tên miền `.test`, hộp thư và kho được đánh dấu rõ. Xác minh cleanup không ảnh hưởng đối tượng ngoài danh sách kiểm thử.
4. Đặt giới hạn tiến trình thấp, thường bắt đầu ở 1 worker. Chỉ tăng sau khi đo CPU, RAM/JVM, I/O, inode, băng thông, độ trễ thư và thời gian khóa.
5. Tách người thực hiện và người duyệt khi có thay đổi production. Chuẩn bị sẵn điều kiện dừng, đầu mối trực, lệnh dừng riêng tác vụ và đường quay lui trước khi bắt đầu.
6. Không coi backup thành công là backup phục hồi được. Mỗi loại dữ liệu và mỗi kiểu chuỗi phải có lần restore thử độc lập và đối chiếu nội dung.

## 3. Giai đoạn A — Chốt ứng viên phát hành

**Thứ tự:** A và B có thể chạy song song với thu thập baseline chỉ đọc ở D (do quản trị viên được ủy quyền thực hiện). Phải có số liệu đại diện từ D trước khi chốt mức tải và ngưỡng nghiệm thu ở C; không chuyển E nếu bất kỳ cổng A–D hoặc diễn tập DR nào chưa đạt. Theo dõi từng ca trong [checklist và hồ sơ nghiệm thu](./docs/NGHIEM_THU_PRODUCTION.md).

**Công việc**

- Kiểm tra working tree, commit, tag/phiên bản, nội dung DEB/RPM và checksum. Gói nghiệm thu phải được tạo từ đúng commit định triển khai.
- Chạy bộ kiểm thử, kiểm tra cú pháp, CI và kiểm tra cài/nâng cấp/gỡ gói trên máy Linux tương ứng. Lưu log, mã thoát, checksum gói và liên kết CI.
- Đối chiếu tài liệu, phiên bản trong gói và hướng dẫn cấu hình. Không đưa file cấu hình có bí mật hoặc log chứa dữ liệu thật vào gói.
- Tạo danh sách tính năng/luồng giao diện và ánh xạ mỗi mục sang ca kiểm thử, kết quả, log và người nghiệm thu.

**Điều kiện đạt:** Mọi kiểm tra trên đúng ứng viên đều đạt; không có thay đổi mã chưa được kiểm thử; gói và checksum xác định duy nhất. Nếu phát sinh sửa mã, quay lại đầu giai đoạn này.

## 4. Giai đoạn B — Hoàn tất chức năng trên Zimbra thử nghiệm

Dùng bản cài và cấu hình gần production nhưng tách mạng, LDAP, miền, thư và kho. Không tái sử dụng dữ liệu nhận dạng cá nhân nếu chưa được phép và đã có biện pháp khử nhận dạng.

### 4.1. Ma trận dữ liệu và giao diện

- Bao phủ backup/restore toàn hộp thư, một hộp thư, miền, danh sách chọn, đường dẫn tùy chỉnh và các mục dữ liệu mà sản phẩm tuyên bố hỗ trợ.
- Kiểm tra thư rỗng, thư nhiều thư mục, tiếng Việt/Unicode, thư đến sát mốc incremental, thư trùng điều kiện thời gian, thư đã chuyển/xóa theo giới hạn thiết kế, tệp đính kèm nhị phân và hộp thư lớn.
- Kiểm tra danh bạ, lịch, bí danh, nhóm, chữ ký, bộ lọc, quota và thuộc tính LDAP theo phạm vi sản phẩm. Ghi riêng tính năng không hỗ trợ hoặc không thể tái tạo chính xác.
- Đi qua mọi menu/CLI công khai: tạo/sửa/xóa job thử, dry-run, xác minh, restore, nhật ký, chẩn đoán, cấu hình đích và xử lý lỗi. Kiểm tra hủy thao tác, đầu vào sai, quyền thiếu, timeout và chạy đồng thời.
- Với restore, so sánh số thư và định danh từng thư, thư mục, tiêu đề/nội dung, hash tệp đính kèm, thuộc tính đối tượng và trạng thái tài khoản trước/sau. Chạy restore lặp để phát hiện nhân đôi.

### 4.2. Xác nhận FFI trên dữ liệu tổng hợp thật

1. Tạo job và kho riêng; nạp tập thư A, chạy Full; nạp tập B, chạy incremental; nạp tập C, chạy incremental tiếp theo để kích hoạt chuyển/gộp theo chính sách FFI.
2. Ghi lại manifest, số bước, bản cha, checksum, dung lượng, thời gian và trạng thái từng pha. Xác minh bản nền mới và mọi bước còn lại.
3. Tải toàn chuỗi về máy thử độc lập, xác minh checksum, khôi phục vào tài khoản đích mới và đối chiếu A+B+C đúng một lần.
4. Lặp ca lỗi có kiểm soát trên kho thử: gián đoạn giữa gộp, thiếu tệp, sai checksum, hết dung lượng mô phỏng và lỗi công bố manifest. Xác nhận thế hệ cũ còn dùng được, thế hệ dở dang không được xem là hoàn tất và không bị dọn tự động.

**Điều kiện đạt:** Có tối thiểu một chuỗi FFI hoàn chỉnh được restore thành công và các ca gián đoạn giữ nguyên đường phục hồi cũ. Không có xóa nguồn chưa xác minh.

### 4.3. Xác nhận Synthetic Full trên dữ liệu tổng hợp thật

1. Tạo job/kho riêng và Full ban đầu; thêm dữ liệu mới theo nhiều incremental; kích hoạt Synthetic Full theo chính sách dự kiến.
2. Xác nhận manifest nhận diện bản tổng hợp là Full, chuỗi/bản cha hợp lệ và checksum của mọi tệp.
3. Tải riêng Synthetic Full về máy độc lập, không dựa vào các incremental nguồn; khôi phục và đối chiếu toàn bộ tập thư dự kiến.
4. Thử lỗi thiếu bước nguồn, checksum sai, hết chỗ và gián đoạn trước/sau công bố. Xác nhận bản nguồn cũ được giữ đến khi bản mới xác minh xong.

**Điều kiện đạt:** Synthetic Full độc lập tải xuống và restore được, nội dung khớp; lỗi giữa chừng không làm mất chuỗi nguồn tốt.

### 4.4. Đích lưu trữ và thông báo

- Chỉ nghiệm thu các giao thức thực sự sẽ dùng. Với SFTP/FTP/FTPS, kiểm tra quyền, xác thực, chứng thư/TLS khi áp dụng, đổi tên nguyên tử, truyền lại, mất kết nối, hết chỗ và xóa bị từ chối.
- Khôi phục từ chính bản đã tải về; không chỉ dựa trên mã thoát của lệnh upload.
- Dùng mailbox nhận thử và chặn người nhận ngoài khi kiểm tra email cảnh báo. Xác minh cảnh báo cho thành công, lỗi cục bộ, lỗi truyền, lỗi xác minh, cảnh báo retention và khôi phục.
- Kiểm tra token/mật khẩu không xuất hiện trong process list, log, tệp tạm sau cleanup hoặc đầu ra CI.

### 4.5. Diễn tập Disaster Recovery (DR) trên môi trường cách ly

- Chuẩn bị máy Zimbra đích sạch, phiên bản tương thích, mạng/LDAP độc lập, SMTP outbound bị chặn và miền `.test`; cấp đủ dung lượng theo benchmark dự kiến. Không ngắt, xóa hoặc làm hỏng máy nguồn để mô phỏng sự cố.
- Giả lập mất toàn bộ máy nguồn bằng cách chỉ cho máy phục hồi truy cập bản sao độc lập đã verify và cấu hình/metadata cần thiết được lưu an toàn; không dùng cache hoặc đường dẫn cục bộ máy nguồn. Ghi rõ dữ liệu hệ thống nào công cụ không hỗ trợ và runbook phục hồi riêng cho phần đó.
- Khôi phục lần lượt từ Full + Incremental, FFI và Synthetic Full độc lập; kiểm tra danh mục, manifest, checksum, tài khoản và trạng thái, thư/folder, thuộc tính được hỗ trợ, tệp đính kèm, danh bạ/lịch, cùng các thao tác gửi/nhận thư nội bộ của miền thử. Xác nhận không có thư bị trùng, thiếu hoặc ghi ra ngoài đối tượng thử; ghi riêng giới hạn phục hồi thao tác xóa của Incremental OSE.
- Ghi thời gian từ khi bắt đầu phục hồi (bao gồm dựng môi trường, tải dữ liệu, verify, restore và xác nhận dịch vụ) đến khi dữ liệu/dịch vụ đạt tiêu chí. RPO đo bằng tuổi điểm phục hồi hợp lệ so với mốc sự cố giả lập; RTO đo bằng tổng thời gian phục hồi. Đối chiếu với ngưỡng đã được chủ hệ thống duyệt, không dùng thời gian restore riêng lẻ thay cho RTO.
- Thử từ chối một chuỗi bị thiếu/hỏng trên bản sao thử riêng; xác nhận không ghi dữ liệu trước khi preflight đạt và vẫn có bản độc lập tốt để phục hồi. Giữ bằng chứng, không xóa bản gốc.

**Điều kiện đạt:** Cả ba kiểu chuỗi phục hồi được chỉ từ kho độc lập; dữ liệu và tính năng thuộc phạm vi công bố khớp; đạt RPO/RTO được duyệt; các phần không thuộc phạm vi có runbook, người chịu trách nhiệm và phương án đã diễn tập. Không đạt thì không pilot.

## 5. Giai đoạn C — Benchmark quy mô lớn

### 5.1. Xây dựng bộ dữ liệu và tải đại diện

Lấy thống kê đã ẩn danh từ production hoặc bản sao được duyệt: số hộp thư, phân bố kích thước (nhỏ/trung vị/lớn/đuôi dài), tổng dung lượng, số thư/tệp, tốc độ thay đổi mỗi ngày, số miền, tỷ lệ lỗi tạm thời, cửa sổ backup và giới hạn kho/mạng. Không sao chép mật khẩu hay gửi nội dung thư thật cho nhà phát triển.

Tạo các mức tải tăng dần trên máy cách ly: tối thiểu, tải thông thường, đỉnh dự kiến và kiểm tra biên theo sức chứa được phê duyệt. Nêu rõ mức nào dựa trên dữ liệu mô phỏng. Chạy mỗi cấu hình ít nhất ba lần để ghi độ dao động.

### 5.2. Cấu hình cần so sánh

- 1, 2 và 4 worker; chỉ thử mức cao hơn nếu host thử đủ tài nguyên và ngưỡng dịch vụ cho phép.
- Full, incremental, FFI, Synthetic Full, verify, tải lên/tải xuống, restore một mailbox và batch restore.
- Kho cục bộ và giao thức từ xa dự kiến; tốc độ mạng và độ trễ đại diện.
- Chạy đơn và lịch chồng lấn giả lập; xác nhận khóa ngăn hai job xung đột và không làm trễ lượt kế tiếp.

### 5.3. Chỉ số và báo cáo

Ghi thời gian toàn job và từng pha, thông lượng, CPU, RSS/RAM, swap, JVM/GC, độ trễ/queue I/O, dung lượng và inode đỉnh, băng thông, số lệnh Zimbra, mailbox lỗi, thời gian giữ khóa, ảnh hưởng hàng đợi thư và độ trễ dịch vụ. Tính mức tăng trưởng và dự báo dung lượng cho các bản Full, vùng tạm, vùng gộp, số bản giữ và khoảng dự phòng đã thống nhất.

**Điều kiện đạt:** Hoàn thành trước cửa sổ kế tiếp có biên dự phòng; không vượt ngưỡng dịch vụ được chủ hệ thống đặt; không có mất/thiếu dữ liệu; restore đạt mục tiêu RPO/RTO đã thống nhất. Chưa có ngưỡng, tải đại diện hoặc đủ dung lượng thì không nâng worker và không chuyển pilot.

## 6. Giai đoạn D — Baseline production chỉ đọc

Quản trị viên tại chỗ thu thập 7–14 ngày hoặc tối thiểu một chu kỳ đầy đủ, gồm phiên bản và vai trò node, lịch/job hiện hành, số đối tượng theo phạm vi, trạng thái dịch vụ, log lỗi, queue mail, CPU/RAM/JVM, I/O, mount, dung lượng/inode, thời gian và kết quả backup, trạng thái kho từ xa, tuổi bản sao gần nhất đã xác minh, RPO/RTO hiện hành. So sánh theo giờ bận/rảnh.

Chỉ dùng lệnh truy vấn đã rà soát và được quản trị viên hệ thống chấp thuận. Không chạy `doctor` nếu phiên bản của nó có thể ghi cấu hình/tệp, không chạy dry-run nếu chưa xác nhận tính chỉ đọc, không truy cập nội dung thư người dùng. Báo cáo chỉ lưu số tổng hợp và mã job ẩn danh.

**Cổng duyệt trước pilot:** Có baseline, ngưỡng cảnh báo/dừng, người trực, cửa sổ, gói cài và quay lui, bản backup độc lập đã verify, dung lượng dự phòng, mô hình thay đổi, danh sách tài khoản test và đích riêng. Thiếu bất kỳ mục nào thì dừng ở đây.

## 7. Giai đoạn E — Pilot production giới hạn

Pilot là thay đổi production và cần phê duyệt vận hành riêng. Không xem quyền truy cập server thử nghiệm là phê duyệt production.

1. Cài đúng gói đã nghiệm thu theo quy trình staging nội bộ; ghi hash gói, phiên bản, cấu hình liên quan đã che bí mật và kết quả kiểm tra dịch vụ trước/sau.
2. Giữ lịch hiện tại. Chạy một job riêng trên một mailbox kiểm thử được chủ hệ thống chỉ định, không phải mailbox người dùng, với một worker, kho/namespace riêng và không bật retention cleanup.
3. Theo dõi dashboard/log tại chỗ; không mở thư người dùng. Xác minh manifest, checksum, truyền từ xa và restore sang mailbox kiểm thử đã được duyệt nếu cửa sổ cho phép.
4. Đánh giá sau mỗi lượt và tối thiểu qua một chu kỳ lịch đầy đủ. Tăng phạm vi từng nhóm nhỏ chỉ sau khi chủ dịch vụ chấp thuận kết quả và dự báo tải.
5. Chỉ đánh giá bật retention sau khi có báo cáo danh sách sẽ xóa, kiểm tra khôi phục độc lập, xác nhận bản còn lại đáp ứng chính sách và phê duyệt riêng cho hành động xóa.

## 8. Giai đoạn F — Mở rộng production có kiểm soát

Chỉ bắt đầu F sau khi pilot E được nghiệm thu và có phê duyệt thay đổi riêng. Chủ hệ thống xác định trước danh sách nhóm, quy mô tối đa mỗi bước, cửa sổ, RPO/RTO, số chu kỳ giám sát và ngưỡng tải; không tự chọn tỷ lệ trên hệ thống chưa có baseline.

| Bước | Phạm vi | Cổng duyệt sang bước kế tiếp |
|---|---|---|
| F1 | Nhóm nhỏ đã duyệt, gồm các loại mailbox đại diện | Tối thiểu một chu kỳ lịch đầy đủ; verify, restore thử độc lập, không có P0/P1, không vượt ngưỡng |
| F2 | Tăng từng nhóm theo ngân sách tài nguyên và dự báo dung lượng | So sánh với baseline, kiểm tra chuỗi từ xa, RPO/RTO, xung đột lịch và khoảng dự phòng |
| F3 | Phạm vi mục tiêu đã duyệt | Hoàn tất số chu kỳ yêu cầu, đạt SLA/RPO/RTO, lưu hồ sơ nghiệm thu và người bàn giao vận hành |

Giữ cấu hình và bản backup quay lui trong suốt F; không tắt cơ chế backup cũ trước nghiệm thu phạm vi mục tiêu. Khi có điều kiện dừng ở mục 9, ngừng mở rộng, dừng riêng job thử và quay về mức cuối đã ổn định. Retention/xóa chỉ bật bằng thay đổi riêng sau khi xác minh danh sách xóa, chuỗi còn lại và khả năng khôi phục độc lập.

## 9. Ngưỡng dừng, xử lý lỗi và quay lui

Dừng ngay tác vụ thử nếu xuất hiện lỗi dịch vụ mới, queue thư tăng không hồi phục, độ trễ vượt ngưỡng đã duyệt, thiếu dung lượng/inode, mount mất/thay đổi, checksum sai, restore ghi ngoài phạm vi, mailbox lỗi vượt mức cho phép, job có nguy cơ chồng lịch hoặc không còn đường quay lui. Dừng riêng tiến trình của công cụ theo runbook; không kill dịch vụ Zimbra, không xóa khóa thủ công, không xóa bản sao lỗi.

Giữ log, trạng thái và cả hai thế hệ backup. Nếu thay gói/cấu hình, quay về gói và cấu hình đã kiểm thử theo change plan; xác minh lịch, dịch vụ, queue và backup tiếp theo. Quay lui phần mềm không hoàn tác dữ liệu đã ghi; nếu có ghi nhầm mailbox/LDAP thì cô lập và xử lý theo quy trình sự cố dữ liệu, không restore diện rộng để che lấp.

## 10. Hồ sơ nghiệm thu và tiêu chí hoàn thành

Mỗi lượt ghi: ngày giờ/múi giờ, commit và hash gói, loại môi trường, cấu hình đã khử bí mật, bộ dữ liệu tổng hợp và hash, lệnh/quy trình, mã thoát, log đã rà bí mật, kết quả đối chiếu, tải đỉnh, người thực hiện/người duyệt, sai lệch và quyết định.

Chỉ đánh dấu **sẵn sàng production có điều kiện** khi tất cả điều kiện sau đạt:

- Bộ kiểm thử và CI trên đúng commit phát hành đạt.
- Ma trận tính năng có kết quả rõ ràng; FFI và Synthetic Full đã khôi phục được trên Zimbra thử nghiệm có dữ liệu tổng hợp.
- Mọi giao thức/kênh thực tế sử dụng đã được kiểm tra đầu cuối; với kho từ xa phải truyền, xác minh, tải xuống và phục hồi được.
- Diễn tập DR trên môi trường cách ly đạt mục tiêu RPO/RTO; có bằng chứng phục hồi độc lập cho từng loại chuỗi.
- Benchmark đại diện chứng minh hoàn tất trong cửa sổ với ngưỡng dịch vụ và dự phòng dung lượng được duyệt.
- Baseline production, RPO/RTO, cửa sổ, ngưỡng dừng, người trực, gói/cấu hình quay lui và backup độc lập đã xác minh đầy đủ.
- Pilot giới hạn đạt qua chu kỳ được duyệt; không có P0/P1 chưa xử lý; retention/xóa chưa bật nếu chưa có phê duyệt riêng.

Sẵn sàng có điều kiện không đồng nghĩa mọi hệ thống production đã được thử hoặc bảo đảm không có lỗi. Chỉ đánh dấu hoàn tất triển khai trên phạm vi mục tiêu sau khi F3 được duyệt. Giữ đường quay lui cho đến khi chủ hệ thống nghiệm thu.

Kết quả hiện hành, mã ca kiểm thử, người duyệt và bằng chứng: [NGHIEM_THU_PRODUCTION.md](./docs/NGHIEM_THU_PRODUCTION.md).
