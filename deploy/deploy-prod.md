# 生产环境部署指引（167.160.90.42 / `/opt/codex-proxy-rs`）

针对生产主机 `167.160.90.42` 在 `/opt/codex-proxy-rs` 部署 `ray` 分支的操作手册，复用主机已有的共享 PostgreSQL 18 与 Redis 8 基础设施。通用运行配置、客户端接入与备份规则见 [部署与运维](README.md)

| 任务 | 入口 |
| --- | --- |
| 环境核查 | [生产环境检查结论](#生产环境检查结论) · [架构与隔离边界](#架构与隔离边界) |
| 首次上线 | [准备部署权限与代码](#1-准备部署权限与代码) · [一键初始化与构建启动](#2-一键初始化与构建启动) · [验收服务](#3-验收服务) |
| 公网接入 | [Nginx 反向代理配置](#nginx-反向代理配置) |
| 运维升级 | [日常运维与分支更新](#日常运维与分支更新) · [故障排查](#故障排查) |

## 生产环境检查结论

基于 `ray@167.160.90.42` 实测核查，主机硬件、容器工具链及已有数据库版本均满足 `codex-proxy-rs` 部署条件，但需按以下约束避开权限、端口与数据冲突：

| 检查项 | 生产主机现状 | 评估结论与部署处理 |
| --- | --- | --- |
| 操作系统与硬件 | Ubuntu 24.04.5 LTS（Linux 6.8.0-147 x86_64），72 线程 Xeon Gold 6140，251 GiB 内存 | 满足源码多阶段构建与运行要求，无需开启小内存裁剪 |
| `/opt` 磁盘空间 | 总计 1.7 TB，可用约 1.4 TB（已用 12%），当前无 `/opt/codex-proxy-rs` | 空间充足，可直接在 `/opt/codex-proxy-rs` 存放源码、配置与 `.runtime` |
| 容器与宿主工具 | 已安装 `docker`、`docker-compose` v2、`docker-buildx`、`git`、`curl`、`openssl`、`sha256sum`、`python3`（无 `ruby`） | 满足要求；版本提取脚本改用 `python3`，不依赖 `ruby` |
| 共享 PostgreSQL | 容器 `ray-postgres`（PostgreSQL 18.6，`max_connections=1024`，当前活跃连接约 25），位于网络 `sub2api-ray-shared` | 满足最低版本要求（>= 16）且连接余量充足；必须创建独立角色 `codex_proxy` 与独立库 `codex_proxy`，不与 `sub2api` 混用同库 |
| 共享 Redis | 容器 `ray-redis`（Redis 8 Alpine，开启 AOF 与密码认证），位于网络 `sub2api-ray-shared` | 满足要求；`sub2api` 使用逻辑库 `0`，本服务默认使用逻辑库 `1`（且自身键空间带 `codex-proxy-rs:` 前缀）双重隔离。**注意**：宿主机 `0.0.0.0:6379` 当前处于监听状态，建议在防火墙限制外部访问 `6379` |
| 宿主机端口占用 | `80/443`（Nginx）、`8080/8081`（sub2api）、`13000/13001`（new-api）、`18080`、`6379`、`10000-10099` 已占用 | 不能使用默认 `8080`；脚本默认绑定本机回环 `127.0.0.1:18090`，由宿主机 Nginx 反代对外提供 HTTPS |
| SSH 密钥与用户权限 | `~/.ssh/ray_readonly_key` 服务端 `authorized_keys` 限制为只读 `diag` 命令与 SFTP；`/opt` 属主为 `root:root`，`ray`（UID 1000）不在 `docker` 或 `sudo` 组 | **阻塞项（需用管理员会话执行）**：只读密钥仅用于巡检，实际部署须使用具备 `root` 或 `sudo` + Docker 权限的运维账号/密钥登录主机操作 |

## 架构与隔离边界

```mermaid
flowchart LR
  Client["客户端 / 浏览器"] -->|HTTPS 443| Nginx["宿主机 Nginx"]
  Nginx -->|HTTP 127.0.0.1:18090| CPR["codex-proxy-rs 容器 (UID/GID 10001)"]
  subgraph SharedNet["Docker 网络: sub2api-ray-shared"]
    CPR -->|5432 / 独立库 codex_proxy| PG[("ray-postgres (PostgreSQL 18.6)")]
    CPR -->|6379 / db 1| Redis[("ray-redis (Redis 8)")]
  end
```

- **不触碰共享容器**：[`deploy-prod.sh`](deploy-prod.sh) 生成独立的 `deploy/compose.prod.yaml`（Compose 项目名 `codex-proxy-rs-prod`），只编排 `codex-proxy-rs` 单个服务并接入外部网络 `sub2api-ray-shared`，不会重建、停止或修改 `ray-postgres` 与 `ray-redis`
- **凭据最小权限**：脚本从 `/opt/sub2api/deploy-ray/.env` 读取基础设施连接参数后，为 `codex-proxy-rs` 创建普通登录角色 `codex_proxy`（非 superuser）和专属数据库 `codex_proxy`，应用运行期不使用 `sub2api` 超级管理员账号
- **持久化目录**：仅使用 `/opt/codex-proxy-rs/.runtime/data` 与 `/opt/codex-proxy-rs/.runtime/logs`（属组 `10001`，权限 `0770`），不创建本地 `.runtime/postgres` 与 `.runtime/redis`

## 部署步骤

### 1. 准备部署权限与代码

使用具备 `root` 或 `sudo` 权限的 SSH 密钥登录 `167.160.90.42`（不要使用受限的 `ray_readonly_key`），创建 `/opt/codex-proxy-rs` 并检出 `ray` 分支：

```bash
# 以 root 或具备 sudo 权限的账号在 167.160.90.42 上执行
sudo install -d -m 0755 /opt/codex-proxy-rs

# 方式 A：直接从 Git 仓库克隆 ray 分支
sudo git clone -b ray <仓库克隆地址> /opt/codex-proxy-rs

# 方式 B：若生产机不便直接拉取私有远端，可在开发机打包当前 ray 分支上传后解压到 /opt/codex-proxy-rs
# git archive --format=tar.gz -o codex-proxy-rs-ray.tar.gz ray
```

### 2. 一键初始化与构建启动

进入 `/opt/codex-proxy-rs`，以 `root`（或 `sudo`）执行部署脚本：

```bash
cd /opt/codex-proxy-rs
sudo bash deploy/deploy-prod.sh deploy
```

需要自定义宿主机端口、Redis 逻辑库、管理员初始密码或 URL 子路径时，在首次 `init` 或 `deploy` 时传入环境变量（参数会持久化到 `deploy/compose.prod.yaml` 与 `deploy/config.yaml`，后续 `build`、`up`、`restart`、`status` 和再次 `init` 都会自动沿用，无需重复传入）：

```bash
cd /opt/codex-proxy-rs
sudo env \
  CPR_HOST_PORT=18090 \
  CPR_REDIS_DB=1 \
  ADMIN_PASSWORD='<至少12位且不含$的强密码>' \
  bash deploy/deploy-prod.sh deploy
```

`deploy` 子命令按顺序完成以下操作：

1. **`preflight`**：校验 Linux 环境、Docker / Compose v2 / Buildx、磁盘空间、共享网络 `sub2api-ray-shared`、`ray-postgres`（版本 >= 16）、`ray-redis` 连通性，以及 `127.0.0.1:18090` 端口空闲状态
2. **`init`**：在 `ray-postgres` 中幂等创建角色 `codex_proxy` 与数据库 `codex_proxy`；基于 [`config.example.yaml`](config.example.yaml) 生成 `deploy/config.yaml`（权限 `0640`，属组 `10001`）与 `deploy/compose.prod.yaml`（权限 `0600`）。已存在 `deploy/config.yaml` 时保留原配置与密码
3. **`build`**：开启 BuildKit 从当前工作区源码构建镜像 `codex-proxy-rs:ray`，注入 `release/version.yaml` 版本号、当前 `git rev-parse HEAD` 与 UTC 构建时间
4. **`up`**：仅启动 `codex-proxy-rs` 容器，等待数据库自动迁移完成并校验 `/readyz` 与 `/healthz` 均返回 `204`

### 3. 验收服务

在生产主机本机执行以下检查：

```bash
cd /opt/codex-proxy-rs

# 1. 查看容器状态与探针输出
sudo bash deploy/deploy-prod.sh status

# 2. 验证就绪与健康检查接口（预期均返回 HTTP/1.1 204 No Content）
curl -i http://127.0.0.1:18090/readyz
curl -i http://127.0.0.1:18090/healthz
```

确认共享服务未受影响：

```bash
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
```

## Nginx 反向代理配置

生产主机已有宿主机级 Nginx（配置位于 `/etc/nginx/conf.d/`，且 `/etc/nginx/nginx.conf` 的 `http {}` 已定义 `$connection_upgrade` 映射）。建议为 `codex-proxy-rs` 分配独立子域名（例如 `cpr.jucodex.com`），新建 `/etc/nginx/conf.d/cpr.jucodex.com.conf`：

```nginx
upstream cpr_backend {
    server 127.0.0.1:18090;
    keepalive 64;
}

server {
    listen 80;
    listen [::]:80;
    server_name cpr.jucodex.com;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name cpr.jucodex.com;

    ssl_certificate     /etc/letsencrypt/live/jucodex.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/jucodex.com/privkey.pem;

    client_max_body_size 128m;

    proxy_http_version 1.1;
    proxy_set_header Host              $host;
    proxy_set_header Origin            $http_origin;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;

    # WebSocket 支持（/v1/responses 与 /v1/realtime 等升级请求）
    location ~ ^/v1/(responses|realtime) {
        proxy_pass http://cpr_backend;
        proxy_set_header Host              $host;
        proxy_set_header Origin            $http_origin;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade           $http_upgrade;
        proxy_set_header Connection        $connection_upgrade;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }

    # 管理端与常规 HTTP / SSE 流式接口
    location / {
        proxy_pass http://cpr_backend;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_cache off;
        proxy_request_buffering off;
        gzip off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
    }
}
```

校验并热加载 Nginx：

```bash
sudo nginx -t && sudo systemctl reload nginx
```

反向代理注意事项：

- 保留客户端原始 `Origin`、`Authorization`、`x-api-key`、`x-goog-api-key`、`anthropic-version`、`anthropic-beta` 请求头，不要改写会话 Cookie 的 `Secure` 属性，详见 [公网访问](README.md#公网访问)
- 如需挂载在已有域名的 URL 子路径下（例如 `/cpr/`），须在构建时设置 `CPR_WEB_BASE_PATH=/cpr/`，并在反代层剥除前缀及改写 `Set-Cookie` / `Location`，详见 [URL 子路径部署](README.md#url-子路径部署)

## 日常运维与分支更新

所有命令在 `/opt/codex-proxy-rs` 下执行，仅作用于 `codex-proxy-rs` 容器：

```bash
cd /opt/codex-proxy-rs

# 更新 ray 分支源码并重新构建、滚动替换应用容器（保留 config.yaml 与数据库）
sudo git fetch origin ray
sudo git checkout ray
sudo git pull --ff-only origin ray
sudo bash deploy/deploy-prod.sh build
sudo bash deploy/deploy-prod.sh up

# 重启 / 停止 / 查看状态 / 查看容器启动日志
sudo bash deploy/deploy-prod.sh restart
sudo bash deploy/deploy-prod.sh stop
sudo bash deploy/deploy-prod.sh status
sudo bash deploy/deploy-prod.sh logs
```

- **修改 `deploy/config.yaml` 后**：执行 `sudo bash deploy/deploy-prod.sh up --force-recreate` 使只读挂载的 `config.yaml` 与 `app-runtime` 桥接环境变量重新生效，单纯 `restart` 不会更新容器环境变量
- **源码自定义分支与管理端在线更新**：使用 `ray` 分支自定义构建时，如需禁止管理端在线更新将自定义构建覆盖为上游官方发行包，可在 `deploy/config.yaml` 的 `host` 下配置 `system_update.update_repository: null`，之后统一通过 `deploy-prod.sh build && deploy-prod.sh up` 升级
- **备份**：在管理端配置 S3/R2 业务归档备份（运行镜像已内置与共享库同大版本的 PostgreSQL 18 `pg_dump`），或由 DBA 对 `ray-postgres` 中的 `codex_proxy` 库单独执行 `pg_dump -Fc`，详见 [备份与恢复](README.md#备份与恢复)

## 故障排查

- **`preflight` 提示无权访问 Docker 或无法读取 `/opt/sub2api/deploy-ray/.env`**：确认当前未使用只读巡检密钥 `ray_readonly_key`，并已通过 `sudo` 或 `root` 执行脚本
- **启动期间连接暂时拒绝**：网关在完成 SQLx 数据库迁移与初始化后才绑定监听端口，首次启动或升级迁移期间请等待 `wait_for_service` 完成，不要在迁移中途强杀容器；迁移冲突排查见 [启动等待与迁移冲突](README.md#启动等待与迁移冲突)
- **`docker logs` 未显示业务请求错误**：默认开启 `host.logging.file.enabled: true` 时，容器 `stdout` 仅输出启动阶段日志；运行期应用日志位于 `/opt/codex-proxy-rs/.runtime/logs/codex-proxy-rs-application.*.log`（及 `.log.gz`），排查步骤见 [请求错误排查](README.md#请求错误排查)
