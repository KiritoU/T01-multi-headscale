# Multi-tenants Headscale / Headplane — `generate-multi-tenants.sh`

Script [`generate-multi-tenants.sh`](generate-multi-tenants.sh) tạo một stack Docker Compose **một Traefik**, **một Postgres**, **PgBouncer**, **Nginx phục vụ script client**, và **một cặp Headscale + Headplane cho mỗi tenant**. Sau khi khởi động container, script **chờ Headplane healthy**, rồi **bootstrap** Headscale (API key, user admin, pre-auth keys, policy) và **ghi kết quả ra file**.

Output mặc định nằm trong thư mục **`multi-tenants/`** (cùng cấp với script).

---

## Chuẩn bị trước khi chạy

### Phần mềm trên máy host

| Yêu cầu | Ghi chú |
|--------|---------|
| **Docker** + **Docker Compose v2** (`docker compose`) | Script gọi `docker compose`; không dùng `docker-compose` riêng. |
| **bash**, **openssl**, **curl** | Dùng trong script và bước tổng hợp. |
| **jq** | Nếu chưa có, trên hệ Debian/Ubuntu/Kali script có thể gọi `apt-get install jq` (cần quyền root và đủ dung lượng đĩa cho `apt`). |

### DNS và Cloudflare (Let’s Encrypt DNS-01)

- Domain dùng làm **`BASE_DOMAIN`** (ví dụ `network.example.com`) phải có **zone trên Cloudflare** và nameserver trỏ đúng.
- Tạo **Cloudflare API Token** với quyền tối thiểu **Zone → DNS → Edit** trên zone đó (hoặc template “Edit zone DNS”).
- Gán token vào biến **`CF_DNS_API_TOKEN`** trước khi chạy hoặc nhập khi script hỏi. Script ghi giá trị này vào `multi-tenants/.env` (quyền `600`).

Traefik dùng **DNS-01** với provider **Cloudflare** để cấp chứng chỉ Let’s Encrypt; **không phụ thuộc HTTP challenge trên cổng 80** cho ACME. Vẫn nên mở **443** cho HTTPS tới Traefik.

### Bản ghi DNS trỏ về máy chạy Docker

Let’s Encrypt chỉ chứng minh quyền quản lý DNS qua Cloudflare. **Client và trình duyệt** vẫn cần resolve các hostname sau về **IP public** của máy chạy stack (A/AAAA hoặc CNAME), ví dụ:

- `download.<BASE_DOMAIN>` — script client qua Nginx  
- `headscale-<suffix>-N.<BASE_DOMAIN>` — API Headscale  
- `headplane-<suffix>-N.<BASE_DOMAIN>` — UI Headplane  

Có thể dùng wildcard `*.<BASE_DOMAIN>` trỏ về một IP nếu phù hợp.

### Email ACME

- **`ACME_EMAIL`**: địa chỉ đăng ký Let’s Encrypt (có thể để trống khi prompt rồi sửa tay trong compose sau — script vẫn ghi vào lệnh Traefik).

### Cổng và quyền

- Traefik publish **80**, **443**, **8080** (dashboard API không bảo mật — chỉ dùng tạm trong mạng tin cậy).
- Headplane cần **`/var/run/docker.sock`** (read-only trong Compose) để tích hợp Docker với Headscale.

---

## Script làm gì? (Luồng tổng quát)

1. **Hỏi / đọc biến môi trường**: số tenant, suffix, base domain, download host, email ACME, token Cloudflare.
2. Nếu đã có **`multi-tenants/`**: hỏi có **clear** toàn bộ stack và xóa thư mục hay không (`Yes` / mặc định không).
3. Nếu **không clear** và có **`multi-tenants/.env`**: **load lại** `POSTGRES_PASSWORD`, `PGBOUNCER_PASSWORD`, `CF_DNS_API_TOKEN` để không làm hỏng dữ liệu Postgres cũ.
4. **Generate** `compose.yml`, config từng tenant, PgBouncer, Postgres init SQL, ACL, script client trong `scripts-root/<tenant>/`, v.v.
5. Ghi **`multi-tenants/.env`** (mật khẩu DB + `CF_DNS_API_TOKEN`).
6. **`docker compose up -d`** (project name `multi-tenants`).
7. **Verify** (log tiến độ ~10s/lần): với mỗi tenant chờ container running → Headscale sẵn sàng (`headscale version`) → Headplane healthy (Docker health hoặc `http://127.0.0.1:3000/admin/healthz`).
8. **Bootstrap** các tenant verify OK: tạo API key, user `admin`, hai pre-auth key (tags gateway/workspace), `policy set` từ ACL.
9. **Tổng hợp** `multi-tenants/results/all-tenants.txt`: mỗi tenant chỉ rút **api key**, **hai auth key**, và kiểm tra **`curl`** script client trên `https://<DOWNLOAD_HOST>/<tenant>/...`.

---

## Thư mục và file quan trọng sau khi chạy

| Đường dẫn | Mô tả |
|-----------|--------|
| `multi-tenants/compose.yml` | Stack Docker Compose đã generate. |
| `multi-tenants/.env` | `POSTGRES_PASSWORD`, `PGBOUNCER_PASSWORD`, `CF_DNS_API_TOKEN` — **không commit**. |
| `multi-tenants/traefik/acme/acme.json` | Chứng chỉ Let’s Encrypt. |
| `multi-tenants/tenants/<suffix>-N/` | `headscale/`, `headplane/` config + data. |
| `multi-tenants/scripts-root/<suffix>-N/` | Script client (`linux.sh`, `gateway.sh`, `window.ps1`) được Nginx phục vụ. |
| `multi-tenants/results/<suffix>-N.txt` | Log chi tiết bootstrap từng tenant. |
| `multi-tenants/results/verify.log` | Log bước verify. |
| `multi-tenants/results/all-tenants.txt` | Bản tóm tắt cuối (keys + test curl script). |

Quy ước tên tenant: **`<SUFFIX>-<N>`** (mặc định `team-1`, `team-2`, …). Database Postgres mỗi tenant: **`hs_<SUFFIX>_<N>`** (ví dụ `hs_team_3`).

---

## Biến môi trường (tùy chọn)

Có thể **export** trước khi chạy để bỏ qua một phần prompt:

| Biến | Ý nghĩa |
|------|---------|
| `TENANTS` | Số lượng tenant (số nguyên ≥ 1). |
| `SUFFIX` | Tiền tố tenant (mặc định `team`). |
| `BASE_DOMAIN` | Domain gốc cho hostname (mặc định trong script là ví dụ). |
| `DOWNLOAD_HOST` | Host phục vụ script (mặc định `download.<BASE_DOMAIN>`). |
| `ACME_EMAIL` | Email Let’s Encrypt. |
| `CF_DNS_API_TOKEN` | Token Cloudflare DNS (bắt buộc trước khi `compose up`). |

---

## Ví dụ: 3 tenants, không dùng prompt (chỉ mẫu — đổi domain/token/email)

```bash
cd /path/to/T01-multi-headscale
chmod +x ./generate-multi-tenants.sh

export TENANTS=3
export SUFFIX=team
export BASE_DOMAIN=network.example.com
export DOWNLOAD_HOST="download.${BASE_DOMAIN}"
export ACME_EMAIL='you@example.com'
export CF_DNS_API_TOKEN='your_cloudflare_api_token_here'

./generate-multi-tenants.sh
```

Sau khi xong, hostname kiểu (với `BASE_DOMAIN=network.example.com`, `SUFFIX=team`):

- Headscale: `headscale-team-1.network.example.com`, … `headscale-team-3.network.example.com`
- Headplane: `headplane-team-1.network.example.com`, … `headplane-team-3.network.example.com`
- Magic DNS base (trong config Headscale): `tailnet-team-1.network.example.com`, …

Script client tải qua:

- `https://download.network.example.com/team-1/linux.sh` (và `team-2`, `team-3`)

---

## Ghi chú vận hành

- **Giữ lại `multi-tenants/` khi regenerate**: chọn **không** clear để giữ Postgres data và tái sử dụng `.env`.
- **Sửa DNS / TLS**: xem log Traefik và file `traefik/acme/acme.json`; kiểm tra token Cloudflare và bản ghi public trỏ đúng IP.
- **Headplane chỉnh DNS trong UI**: volume `config.yaml` / `dns_records.json` của Headscale/Headplane được mount **ghi được** (không `:ro`) để UI không báo read-only; `ACL.json` và `docker.sock` vẫn được siết quyền hợp lý trong Compose đã generate.

---

## Yêu cầu tối thiểu tóm tắt

1. Docker + `docker compose`.  
2. Zone DNS trên Cloudflare + **`CF_DNS_API_TOKEN`**.  
3. Record DNS public trỏ về máy chủ.  
4. **`ACME_EMAIL`** (khuyến nghị).  
5. Đủ RAM/đĩa cho nhiều container và Postgres.
