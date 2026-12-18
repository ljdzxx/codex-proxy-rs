#!/usr/bin/env bash
set -Eeuo pipefail
umask 0077

# Codex Proxy RS (ray 分支) 生产环境部署脚本
# 针对 /opt/codex-proxy-rs 部署，复用 sub2api-ray-shared 网络中的 ray-postgres (PostgreSQL 18) 与 ray-redis (Redis 8)。
# 仅管理 codex-proxy-rs 单应用容器与独立数据库/角色，绝不修改、重启或删除共享的 PostgreSQL 与 Redis 容器。

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

INSTALL_DIR="${INSTALL_DIR:-${REPO_DIR}}"
DEPLOY_DIR="${INSTALL_DIR}/deploy"
RUNTIME_DIR="${INSTALL_DIR}/.runtime"

CONFIG_EXAMPLE="${DEPLOY_DIR}/config.example.yaml"
CONFIG_FILE="${DEPLOY_DIR}/config.yaml"
PROD_COMPOSE_FILE="${DEPLOY_DIR}/compose.prod.yaml"

# 记录本次调用显式传入的环境变量；未显式传入的项会优先复用已生成的 compose.prod.yaml / config.yaml，最后才回退脚本默认值
_ARG_PROD_PROJECT_NAME="${CPR_COMPOSE_PROJECT:-}"
_ARG_SHARED_NETWORK="${SHARED_NETWORK:-}"
_ARG_SHARED_PG_SERVICE="${SHARED_PG_SERVICE:-}"
_ARG_SHARED_REDIS_SERVICE="${SHARED_REDIS_SERVICE:-}"
_ARG_CPR_BIND_HOST="${CPR_BIND_HOST:-}"
_ARG_CPR_HOST_PORT="${CPR_HOST_PORT:-}"
_ARG_CPR_IMAGE="${CPR_IMAGE:-}"
_ARG_CPR_WEB_BASE_PATH="${CPR_WEB_BASE_PATH:-}"
_ARG_CPR_DB_NAME="${CPR_DB_NAME:-}"
_ARG_CPR_DB_USER="${CPR_DB_USER:-}"
_ARG_CPR_REDIS_DB="${CPR_REDIS_DB:-}"

PROD_PROJECT_NAME="${_ARG_PROD_PROJECT_NAME:-codex-proxy-rs-prod}"

SHARED_INFRA_DIR="${SHARED_INFRA_DIR:-/opt/sub2api/deploy-ray}"
SHARED_ENV_FILE="${SHARED_ENV_FILE:-${SHARED_INFRA_DIR}/.env}"
SHARED_INFRA_COMPOSE="${SHARED_INFRA_DIR}/compose.infra.yml"
SHARED_INFRA_PROJECT="${SHARED_INFRA_PROJECT:-sub2api-ray-infra}"
SHARED_NETWORK="${_ARG_SHARED_NETWORK:-sub2api-ray-shared}"
SHARED_PG_SERVICE="${_ARG_SHARED_PG_SERVICE:-ray-postgres}"
SHARED_REDIS_SERVICE="${_ARG_SHARED_REDIS_SERVICE:-ray-redis}"

# 注意：生产主机 8080/8081 已分配给 sub2api，13000/13001 已分配给 new-api，18080 已被占用
CPR_BIND_HOST="${_ARG_CPR_BIND_HOST:-127.0.0.1}"
CPR_HOST_PORT="${_ARG_CPR_HOST_PORT:-18090}"
CPR_IMAGE="${_ARG_CPR_IMAGE:-codex-proxy-rs:ray}"
CPR_WEB_BASE_PATH="${_ARG_CPR_WEB_BASE_PATH:-/}"

CPR_DB_NAME="${_ARG_CPR_DB_NAME:-codex_proxy}"
CPR_DB_USER="${_ARG_CPR_DB_USER:-codex_proxy}"
CPR_REDIS_DB="${_ARG_CPR_REDIS_DB:-1}"

load_persisted_settings() {
  [[ -f "$PROD_COMPOSE_FILE" || -f "$CONFIG_FILE" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local line key val
  while IFS='=' read -r key val; do
    val="${val%$'\r'}"
    [[ -n "$key" && -n "$val" ]] || continue
    case "$key" in
      PROD_PROJECT_NAME) [[ -z "$_ARG_PROD_PROJECT_NAME" ]] && PROD_PROJECT_NAME="$val" ;;
      SHARED_NETWORK)    [[ -z "$_ARG_SHARED_NETWORK" ]]    && SHARED_NETWORK="$val" ;;
      SHARED_PG_SERVICE) [[ -z "$_ARG_SHARED_PG_SERVICE" ]] && SHARED_PG_SERVICE="$val" ;;
      SHARED_REDIS_SERVICE) [[ -z "$_ARG_SHARED_REDIS_SERVICE" ]] && SHARED_REDIS_SERVICE="$val" ;;
      CPR_BIND_HOST)     [[ -z "$_ARG_CPR_BIND_HOST" ]]     && CPR_BIND_HOST="$val" ;;
      CPR_HOST_PORT)     [[ -z "$_ARG_CPR_HOST_PORT" ]]     && CPR_HOST_PORT="$val" ;;
      CPR_IMAGE)         [[ -z "$_ARG_CPR_IMAGE" ]]         && CPR_IMAGE="$val" ;;
      CPR_WEB_BASE_PATH) [[ -z "$_ARG_CPR_WEB_BASE_PATH" ]] && CPR_WEB_BASE_PATH="$val" ;;
      CPR_DB_NAME)       [[ -z "$_ARG_CPR_DB_NAME" ]]       && CPR_DB_NAME="$val" ;;
      CPR_DB_USER)       [[ -z "$_ARG_CPR_DB_USER" ]]       && CPR_DB_USER="$val" ;;
      CPR_REDIS_DB)      [[ -z "$_ARG_CPR_REDIS_DB" ]]      && CPR_REDIS_DB="$val" ;;
    esac
  done < <(
    python3 - "$PROD_COMPOSE_FILE" "$CONFIG_FILE" <<'PY'
import os
import re
import sys

compose_path, config_path = sys.argv[1], sys.argv[2]
found = {}

def parse_urls(text: str) -> None:
    active = "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )
    m = re.search(
        r"(?:CPR_DATABASE_URL|url):\s*['\"]?postgres://([a-z_][a-z0-9_]*)@([^:/'\"]+?):5432/([a-z_][a-z0-9_]*)['\"]?",
        active,
    )
    if m:
        found.setdefault("CPR_DB_USER", m.group(1))
        found.setdefault("SHARED_PG_SERVICE", m.group(2))
        found.setdefault("CPR_DB_NAME", m.group(3))
    m = re.search(
        r"(?:CPR_REDIS_URL|url):\s*['\"]?redis://(?:[^@/'\"]+@)?([^:/'\"]+?):6379/([0-9]+)['\"]?",
        active,
    )
    if m:
        found.setdefault("SHARED_REDIS_SERVICE", m.group(1))
        found.setdefault("CPR_REDIS_DB", m.group(2))

if os.path.isfile(compose_path):
    with open(compose_path, "r", encoding="utf-8") as fh:
        ctext = fh.read()
    m = re.search(r"^name:\s*(\S+)\s*$", ctext, re.MULTILINE)
    if m:
        found["PROD_PROJECT_NAME"] = m.group(1)
    m = re.search(r"^\s*image:\s*(\S+)\s*$", ctext, re.MULTILINE)
    if m:
        found["CPR_IMAGE"] = m.group(1).strip("'\"")
    m = re.search(r"^\s*CPR_WEB_BASE_PATH:\s*\$\{CPR_WEB_BASE_PATH:-([^}]+)\}\s*$", ctext, re.MULTILINE)
    if m:
        found["CPR_WEB_BASE_PATH"] = m.group(1)
    m = re.search(r"^\s*-\s*['\"]?(\[[^\]]+\]|[^:'\"\s]+):([0-9]+):8080['\"]?\s*$", ctext, re.MULTILINE)
    if m:
        found["CPR_BIND_HOST"] = m.group(1)
        found["CPR_HOST_PORT"] = m.group(2)
    m = re.search(r"^networks:\s*\n\s+shared:\s*\n\s+name:\s*(\S+)\s*$", ctext, re.MULTILINE)
    if m:
        found["SHARED_NETWORK"] = m.group(1).strip("'\"")
    parse_urls(ctext)

if os.path.isfile(config_path):
    with open(config_path, "r", encoding="utf-8") as fh:
        parse_urls(fh.read())

for k, v in found.items():
    if "\n" not in v and "\r" not in v:
        print(f"{k}={v}")
PY
  )
}

load_persisted_settings

ADMIN_USERNAME="${ADMIN_USERNAME:-admin@cpr.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
WAIT_TIMEOUT="${CPR_WAIT_TIMEOUT:-300}"

GREEN='\033[1;32m'
YELLOW='\033[1;33m'
RED='\033[1;31m'
CYAN='\033[1;36m'
NC='\033[0m'

log()  { printf '%b[+]%b %s\n' "$GREEN" "$NC" "$*"; }
info() { printf '%b[*]%b %s\n' "$CYAN" "$NC" "$*"; }
warn() { printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
die()  { printf '%b[x]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
用法: bash deploy/deploy-prod.sh <命令>

命令:
  preflight   检查生产主机环境、端口占用、共享网络与 ray-postgres / ray-redis 状态
  init        初始化独立 PostgreSQL 角色/库、生成 deploy/config.yaml 与 deploy/compose.prod.yaml（幂等，不覆盖已有凭据）
  build       从当前源码分支构建镜像（默认 codex-proxy-rs:ray，自动注入版本与 Git SHA）
  up          校验配置并启动/更新 codex-proxy-rs 容器（支持 --force-recreate），等待 /readyz 与 /healthz 就绪
  deploy      依次执行 preflight -> init -> build -> up（首次上线或更新源码推荐）
  restart     重启 codex-proxy-rs 应用容器（不触碰共享基础设施）
  stop        停止 codex-proxy-rs 应用容器（保留运行目录与共享基础设施）
  status      查看容器状态及本机 /readyz、/healthz 探测结果
  logs        跟随查看容器日志（应用文件日志位于 .runtime/logs/）

常用环境变量（首次 init / deploy 时传入即持久化到 deploy/compose.prod.yaml 与 deploy/config.yaml，后续 build / up / status / restart 自动沿用，无需重复传入）:
  CPR_HOST_PORT       宿主机监听端口（默认: 18090，避开已占用的 8080/8081/13000/13001/18080）
  CPR_BIND_HOST       宿主机绑定地址（默认: 127.0.0.1）
  CPR_REDIS_DB        共享 Redis 逻辑库编号（默认: 1，与 sub2api 默认库 0 隔离）
  CPR_DB_NAME         PostgreSQL 独立数据库名（默认: codex_proxy）
  CPR_DB_USER         PostgreSQL 独立角色名（默认: codex_proxy）
  CPR_IMAGE           本地构建与运行的镜像标签（默认: codex-proxy-rs:ray）
  CPR_WEB_BASE_PATH   前端 URL 子路径前缀（默认: /，子路径部署如 /cpr/）
  ADMIN_PASSWORD      首次创建管理员密码（至少 12 位、不含 $；不传则自动生成随机密码）
  SHARED_ENV_FILE     共享基础设施 .env 路径（默认: /opt/sub2api/deploy-ray/.env）
USAGE
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}

run_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    die "该步骤需要 root 权限，请使用 root 或具备 sudo 权限的账号执行。"
  fi
}

require_identifier() {
  local label="$1" value="$2"
  [[ "$value" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] \
    || die "${label} 格式不合法（仅允许小写字母、数字和下划线，且以字母或下划线开头）：${value}"
}

require_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) \
    || die "CPR_HOST_PORT 必须是 1..65535 的整数：${port}"
}

require_redis_db() {
  local db="$1"
  [[ "$db" =~ ^[0-9]+$ ]] && (( db >= 0 && db <= 15 )) \
    || die "CPR_REDIS_DB 必须是 0..15 的整数：${db}"
}

validate_store_password() {
  local label="$1" password="$2"
  local byte_len
  byte_len="$(printf '%s' "$password" | wc -c | tr -d '[:space:]')"
  if (( byte_len < 16 || byte_len > 128 )); then
    die "${label} 长度必须为 16..128 字节（当前 ${byte_len} 字节）。"
  fi
  if [[ "$password" =~ [[:cntrl:]] ]] || [[ -z "${password//[[:space:]]/}" ]]; then
    die "${label} 不能为空白或包含控制字符。"
  fi
}

validate_admin_password() {
  local password="$1"
  local normalized
  if (( ${#password} < 12 )); then
    die "ADMIN_PASSWORD 至少需要 12 个字符。"
  fi
  if [[ "$password" == *'$'* ]]; then
    die 'ADMIN_PASSWORD 不能包含 $ 字符。'
  fi
  if [[ "$password" =~ [[:cntrl:]] ]]; then
    die "ADMIN_PASSWORD 不能包含换行或其他控制字符。"
  fi
  normalized="$(printf '%s' "$password" | tr '[:upper:]' '[:lower:]')"
  if [[ "$normalized" == "codex-proxy-rs" || "$normalized" == "password" || "$normalized" == "123456789012" ]]; then
    die "ADMIN_PASSWORD 不能使用常见弱口令。"
  fi
}

yaml_single_quote() {
  local value="${1//\'/\'\'}"
  printf "'%s'" "$value"
}

read_env_value() {
  local file="$1" key="$2"
  python3 - "$file" "$key" <<'PY'
import sys

path, target = sys.argv[1], sys.argv[2]
value = ""
with open(path, "r", encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() != target:
            continue
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        value = v
print(value, end="")
PY
}

read_existing_db_password() {
  [[ -f "$CONFIG_FILE" ]] || return 1
  python3 - "$CONFIG_FILE" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    for line in fh:
        m = re.match(r"^\s*password:\s*&postgres_password\s+'((?:''|[^'])*)'\s*$", line)
        if m:
            print(m.group(1).replace("''", "'"), end="")
            sys.exit(0)
sys.exit(1)
PY
}

port_in_use_by_other() {
  local port="$1"
  local existing_container=""
  existing_container="$(
    docker compose --project-name "$PROD_PROJECT_NAME" -f "$PROD_COMPOSE_FILE" ps -q codex-proxy-rs 2>/dev/null || true
  )"
  if [[ -n "$existing_container" ]]; then
    local mapped
    mapped="$(docker port "$existing_container" 8080/tcp 2>/dev/null || true)"
    if grep -qE ":${port}$" <<<"$mapped"; then
      return 1
    fi
  fi
  python3 - "$CPR_BIND_HOST" "$port" <<'PY'
import socket
import sys

bind_host = sys.argv[1].strip("[]")
port = int(sys.argv[2])
probe_host = "127.0.0.1" if bind_host in ("0.0.0.0", "") else ("::1" if bind_host == "::" else bind_host)
family = socket.AF_INET6 if ":" in probe_host else socket.AF_INET
s = socket.socket(family, socket.SOCK_STREAM)
try:
    if s.connect_ex((probe_host, port)) == 0:
        sys.exit(0)
finally:
    s.close()
sys.exit(1)
PY
}

infra_compose() {
  docker compose \
    --project-name "$SHARED_INFRA_PROJECT" \
    --env-file "$SHARED_ENV_FILE" \
    -f "$SHARED_INFRA_COMPOSE" "$@"
}

prod_compose() {
  [[ -f "$PROD_COMPOSE_FILE" ]] || die "缺少 ${PROD_COMPOSE_FILE}，请先执行: bash deploy/deploy-prod.sh init"
  docker compose \
    --project-name "$PROD_PROJECT_NAME" \
    --env-file /dev/null \
    -f "$PROD_COMPOSE_FILE" "$@"
}

check_base_requirements() {
  [[ "$(uname -s)" == "Linux" ]] || die "此脚本仅支持在 Linux 生产主机上运行。"
  need_cmd docker
  need_cmd curl
  need_cmd openssl
  need_cmd install
  need_cmd git
  need_cmd python3

  require_identifier "CPR_DB_NAME" "$CPR_DB_NAME"
  require_identifier "CPR_DB_USER" "$CPR_DB_USER"
  require_port "$CPR_HOST_PORT"
  require_redis_db "$CPR_REDIS_DB"
  [[ "$CPR_WEB_BASE_PATH" == /* && "$CPR_WEB_BASE_PATH" == */ ]] \
    || die "CPR_WEB_BASE_PATH 必须以 / 开头并以 / 结尾（默认 /）：${CPR_WEB_BASE_PATH}"

  docker info >/dev/null 2>&1 \
    || die "当前用户 ($(id -un)) 无法访问 Docker daemon；请用 root/sudo 执行或将用户加入 docker 组。"
  docker compose version >/dev/null 2>&1 \
    || die "未检测到 Docker Compose v2（docker compose）。"
  docker buildx version >/dev/null 2>&1 \
    || die "未检测到 Docker Buildx（docker buildx），源码构建镜像需要 BuildKit 支持。"
}

cmd_preflight() {
  log "检查主机基础依赖与运行环境"
  check_base_requirements

  [[ -f "$CONFIG_EXAMPLE" ]] || die "未找到配置模板：${CONFIG_EXAMPLE}"
  [[ -f "${DEPLOY_DIR}/Dockerfile" ]] || die "未找到 Dockerfile：${DEPLOY_DIR}/Dockerfile"

  local arch avail_kb
  arch="$(uname -m)"
  info "主机架构: ${arch} | 内核: $(uname -r) | 部署目录: ${INSTALL_DIR}"

  avail_kb="$(df -Pk "${INSTALL_DIR}" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ -n "$avail_kb" ]] && (( avail_kb < 10485760 )); then
    warn "目标分区剩余空间不足 10 GiB（当前约 $((avail_kb / 1024 / 1024)) GiB），源码构建可能受限。"
  else
    info "磁盘可用空间充足（约 $((avail_kb / 1024 / 1024)) GiB）"
  fi

  log "检查共享网络与基础设施定义"
  [[ -f "$SHARED_INFRA_COMPOSE" ]] || die "未找到共享基础设施 Compose 文件：${SHARED_INFRA_COMPOSE}"
  if [[ ! -r "$SHARED_ENV_FILE" ]]; then
    die "当前用户无权读取 ${SHARED_ENV_FILE}；请使用 sudo 或 root 执行。"
  fi

  docker network inspect "$SHARED_NETWORK" >/dev/null 2>&1 \
    || die "未找到共享 Docker 网络 ${SHARED_NETWORK}，请确认共享基础设施已启动。"
  info "共享网络已就绪: ${SHARED_NETWORK}"

  local pg_cid redis_cid pg_version pg_super_user pg_super_db redis_pass
  pg_cid="$(infra_compose ps -q "$SHARED_PG_SERVICE")"
  [[ -n "$pg_cid" ]] || die "未找到运行中的 ${SHARED_PG_SERVICE} 容器。"
  redis_cid="$(infra_compose ps -q "$SHARED_REDIS_SERVICE")"
  [[ -n "$redis_cid" ]] || die "未找到运行中的 ${SHARED_REDIS_SERVICE} 容器。"

  pg_super_user="$(read_env_value "$SHARED_ENV_FILE" "POSTGRES_USER")"
  pg_super_user="${pg_super_user:-sub2api}"
  pg_super_db="$(read_env_value "$SHARED_ENV_FILE" "POSTGRES_DB")"
  pg_super_db="${pg_super_db:-sub2api}"
  redis_pass="$(read_env_value "$SHARED_ENV_FILE" "REDIS_PASSWORD")"
  [[ -n "$redis_pass" ]] || die "未能从 ${SHARED_ENV_FILE} 读取 REDIS_PASSWORD。"
  validate_store_password "共享 REDIS_PASSWORD" "$redis_pass"

  pg_version="$(
    infra_compose exec -T "$SHARED_PG_SERVICE" \
      psql -U "$pg_super_user" -d "$pg_super_db" -Atqc "SHOW server_version_num;"
  )"
  [[ "$pg_version" =~ ^[0-9]+$ ]] || die "无法读取 PostgreSQL 版本号。"
  (( pg_version >= 160000 )) || die "PostgreSQL 版本过低（需 >= 16，当前 server_version_num=${pg_version}）。"
  info "共享 PostgreSQL 连通正常（server_version_num=${pg_version}）"

  local redis_pong
  redis_pong="$(
    infra_compose exec -T -e REDISCLI_AUTH="$redis_pass" "$SHARED_REDIS_SERVICE" \
      redis-cli -n "$CPR_REDIS_DB" ping
  )"
  [[ "$redis_pong" == "PONG" ]] || die "共享 Redis 连通性测试失败：${redis_pong}"
  info "共享 Redis 连通正常（逻辑库 db=${CPR_REDIS_DB}）"

  log "检查宿主机端口 ${CPR_BIND_HOST}:${CPR_HOST_PORT}"
  if port_in_use_by_other "$CPR_HOST_PORT"; then
    die "宿主机端口 ${CPR_HOST_PORT} 已被其他服务占用，请通过 CPR_HOST_PORT 指定空闲端口。"
  fi
  info "宿主机端口 ${CPR_BIND_HOST}:${CPR_HOST_PORT} 可用"
  log "生产环境安装前置检查全部通过"
}

ensure_postgres_role_and_db() {
  local db_password="$1"
  local pg_super_user pg_super_db escaped_pw

  pg_super_user="$(read_env_value "$SHARED_ENV_FILE" "POSTGRES_USER")"
  pg_super_user="${pg_super_user:-sub2api}"
  pg_super_db="$(read_env_value "$SHARED_ENV_FILE" "POSTGRES_DB")"
  pg_super_db="${pg_super_db:-sub2api}"
  escaped_pw="${db_password//\'/\'\'}"

  log "在共享 PostgreSQL (${SHARED_PG_SERVICE}) 中确保角色 ${CPR_DB_USER} 与数据库 ${CPR_DB_NAME} 存在"
  infra_compose exec -T "$SHARED_PG_SERVICE" \
    psql -v ON_ERROR_STOP=1 -U "$pg_super_user" -d "$pg_super_db" <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${CPR_DB_USER}') THEN
    EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', '${CPR_DB_USER}', '${escaped_pw}');
  ELSE
    EXECUTE format('ALTER ROLE %I WITH LOGIN PASSWORD %L', '${CPR_DB_USER}', '${escaped_pw}');
  END IF;
END
\$\$;
SQL

  local db_exists
  db_exists="$(
    infra_compose exec -T "$SHARED_PG_SERVICE" \
      psql -U "$pg_super_user" -d "$pg_super_db" -Atqc \
      "SELECT 1 FROM pg_database WHERE datname = '${CPR_DB_NAME}';"
  )"
  if [[ "$db_exists" != "1" ]]; then
    infra_compose exec -T "$SHARED_PG_SERVICE" \
      psql -v ON_ERROR_STOP=1 -U "$pg_super_user" -d "$pg_super_db" \
      -c "CREATE DATABASE \"${CPR_DB_NAME}\" OWNER \"${CPR_DB_USER}\" ENCODING 'UTF8';"
    log "已创建独立数据库 ${CPR_DB_NAME}（Owner: ${CPR_DB_USER}）"
  else
    info "数据库 ${CPR_DB_NAME} 已存在，保留现有数据并校验连接权限"
  fi

  infra_compose exec -T -e PGPASSWORD="$db_password" "$SHARED_PG_SERVICE" \
    psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$CPR_DB_USER" -d "$CPR_DB_NAME" -Atqc "SELECT 1;" >/dev/null \
    || die "使用角色 ${CPR_DB_USER} 登录数据库 ${CPR_DB_NAME} 校验失败。"
}

write_config_yaml() {
  local postgres_password="$1"
  local redis_password="$2"
  local admin_password="$3"
  local pg_url="postgres://${CPR_DB_USER}@${SHARED_PG_SERVICE}:5432/${CPR_DB_NAME}"
  local redis_url="redis://${SHARED_REDIS_SERVICE}:6379/${CPR_REDIS_DB}"

  python3 - "$CONFIG_EXAMPLE" "$CONFIG_FILE" "$postgres_password" "$redis_password" "$admin_password" "$ADMIN_USERNAME" "$pg_url" "$redis_url" "$CPR_WEB_BASE_PATH" <<'PY'
import re
import sys

(
    example_path,
    target_path,
    pg_pw,
    redis_pw,
    admin_pw,
    admin_user,
    pg_url,
    redis_url,
    web_base_path,
) = sys.argv[1:10]

def sq(val: str) -> str:
    return "'" + val.replace("'", "''") + "'"

with open(example_path, "r", encoding="utf-8") as fh:
    text = fh.read()

replacements = [
    (r"^(\s*url:\s*)'postgres://[^']*'", rf"\1{sq(pg_url)}"),
    (r"^(\s*password:\s*&postgres_password\s*)''", rf"\1{sq(pg_pw)}"),
    (r"^(\s*url:\s*)'redis://[^']*'", rf"\1{sq(redis_url)}"),
    (r"^(\s*password:\s*&redis_password\s*)''", rf"\1{sq(redis_pw)}"),
    (r"^(\s*default_username:\s*)'[^']*'", rf"\1{sq(admin_user)}"),
    (r"^(\s*default_password:\s*)''", rf"\1{sq(admin_pw)}"),
]

for pattern, repl in replacements:
    text, count = re.subn(pattern, repl, text, count=1, flags=re.MULTILINE)
    if count != 1:
        raise SystemExit(f"config.example.yaml 字段匹配失败: {pattern}")

if web_base_path != "/":
    # URL 子路径部署按 deploy/README.md 禁用管理端在线更新，避免覆盖子路径构建产物
    text = text.replace(
        "  worker_shutdown_timeout_seconds: 30",
        "  system_update:\n    update_repository: null\n  worker_shutdown_timeout_seconds: 30",
        1,
    )

with open(target_path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
}

write_prod_compose() {
  local pg_url="postgres://${CPR_DB_USER}@${SHARED_PG_SERVICE}:5432/${CPR_DB_NAME}"
  local redis_url="redis://${SHARED_REDIS_SERVICE}:6379/${CPR_REDIS_DB}"
  local update_repo="zyycn/codex-proxy-rs"

  cat > "$PROD_COMPOSE_FILE" <<YAML
name: ${PROD_PROJECT_NAME}

services:
  codex-proxy-rs:
    extends:
      file: config.yaml
      service: app-runtime
    image: ${CPR_IMAGE}
    build:
      context: ..
      dockerfile: deploy/Dockerfile
      target: runtime
      args:
        CPR_WEB_BASE_PATH: \${CPR_WEB_BASE_PATH:-${CPR_WEB_BASE_PATH}}
        CPR_VERSION: \${CPR_VERSION:-}
        CPR_GIT_SHA: \${CPR_GIT_SHA:-unknown}
        CPR_BUILD_TIME: \${CPR_BUILD_TIME:-unknown}
        CPR_BUILD_TYPE: \${CPR_BUILD_TYPE:-release}
    restart: unless-stopped
    user: '10001:10001'
    init: true
    stop_grace_period: 75s
    pids_limit: 256
    ports:
      - '${CPR_BIND_HOST}:${CPR_HOST_PORT}:8080'
    volumes:
      - type: bind
        source: ../.runtime/data
        target: /app/.runtime/data
        bind:
          create_host_path: false
      - type: bind
        source: ../.runtime/logs
        target: /app/.runtime/logs
        bind:
          create_host_path: false
    configs:
      - source: cpr_config
        target: /app/deploy/config.yaml
    networks:
      - shared
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    tmpfs:
      - /tmp:size=64m,mode=1777
    healthcheck:
      test: [CMD, curl, -fsS, http://127.0.0.1:8080/healthz]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 5m
    environment:
      HOME: /app
      CPR_SERVER_HOST: 0.0.0.0
      CPR_SERVER_PORT: '8080'
      CPR_DATABASE_URL: '${pg_url}'
      CPR_REDIS_URL: '${redis_url}'
      CPR_DEPLOYMENT_MODE: docker
      CPR_UPDATE_REPOSITORY: '${update_repo}'
      CPR_GITHUB_API_BASE: https://api.github.com/repos
      CPR_UPDATE_EXE_PATH: /app/bin/codex-proxy-rs
      CPR_WEB_DIST_DIR: /app/web/dist
      CPR_ENABLE_SELF_RESTART: 'true'
    logging:
      driver: json-file
      options:
        max-size: '10m'
        max-file: '5'

networks:
  shared:
    name: ${SHARED_NETWORK}
    external: true

configs:
  cpr_config:
    file: ./config.yaml
YAML
}

setup_runtime_dirs() {
  log "准备持久化目录并设置 UID/GID (10001) 访问权限"
  mkdir -p -- "${RUNTIME_DIR}/data" "${RUNTIME_DIR}/logs"
  # 仅设置顶层目录与配置文件的属组和权限，保留容器内 cpr(10001) 创建的子目录所有权
  run_root chown "$(id -u):10001" -- "${RUNTIME_DIR}/data" "${RUNTIME_DIR}/logs" "$CONFIG_FILE"
  run_root chmod 0770 -- "${RUNTIME_DIR}/data" "${RUNTIME_DIR}/logs"
  run_root chmod 0640 -- "$CONFIG_FILE"
  chmod 0600 -- "$PROD_COMPOSE_FILE"
}

cmd_init() {
  cmd_preflight

  local redis_password db_password generated_admin=0
  redis_password="$(read_env_value "$SHARED_ENV_FILE" "REDIS_PASSWORD")"

  if [[ -f "$CONFIG_FILE" ]]; then
    warn "检测到已有 ${CONFIG_FILE}，保留现有数据库凭据与管理员密码，并同步连接地址（port=${CPR_HOST_PORT}, redis_db=${CPR_REDIS_DB}）。"
    db_password="$(read_existing_db_password)" \
      || die "无法从现有 ${CONFIG_FILE} 解析 store.database.password，请人工检查配置。"
    validate_store_password "store.database.password" "$db_password"
    ensure_postgres_role_and_db "$db_password"
    local pg_url="postgres://${CPR_DB_USER}@${SHARED_PG_SERVICE}:5432/${CPR_DB_NAME}"
    local redis_url="redis://${SHARED_REDIS_SERVICE}:6379/${CPR_REDIS_DB}"
    python3 - "$CONFIG_FILE" "$redis_password" "$pg_url" "$redis_url" <<'PY'
import re
import sys

path, redis_pw, pg_url, redis_url = sys.argv[1:5]

def sq(val: str) -> str:
    return "'" + val.replace("'", "''") + "'"

with open(path, "r", encoding="utf-8") as fh:
    text = fh.read()

updated = text
for pattern, repl in (
    (r"^(\s*url:\s*)'postgres://(?:''|[^'])*'", rf"\1{sq(pg_url)}"),
    (r"^(\s*url:\s*)'redis://(?:''|[^'])*'", rf"\1{sq(redis_url)}"),
    (r"^(\s*password:\s*&redis_password\s*)'(?:''|[^'])*'", rf"\1{sq(redis_pw)}"),
):
    updated, _ = re.subn(pattern, repl, updated, count=1, flags=re.MULTILINE)

if updated != text:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(updated)
PY
  else
    db_password="$(openssl rand -hex 24)"
    if [[ -z "$ADMIN_PASSWORD" ]]; then
      ADMIN_PASSWORD="$(openssl rand -hex 16)"
      generated_admin=1
    fi
    validate_store_password "store.database.password" "$db_password"
    validate_admin_password "$ADMIN_PASSWORD"

    ensure_postgres_role_and_db "$db_password"
    log "生成生产配置文件 ${CONFIG_FILE}"
    write_config_yaml "$db_password" "$redis_password" "$ADMIN_PASSWORD"
  fi

  log "生成生产 Compose 编排文件 ${PROD_COMPOSE_FILE}"
  write_prod_compose
  setup_runtime_dirs

  log "校验 Docker Compose 配置语法"
  prod_compose config --quiet

  if (( generated_admin == 1 )); then
    printf '\n'
    printf '%b=============================================%b\n' "$GREEN" "$NC"
    printf ' 初始管理员账号: %s\n' "$ADMIN_USERNAME"
    printf ' 初始管理员密码: %s\n' "$ADMIN_PASSWORD"
    printf '%b 请立即妥善保存上述密码（仅首次创建数据库管理员时生效）。%b\n' "$YELLOW" "$NC"
    printf '%b=============================================%b\n\n' "$GREEN" "$NC"
  fi
}

read_release_version() {
  local version_file="${INSTALL_DIR}/release/version.yaml"
  [[ -f "$version_file" ]] || { printf ''; return 0; }
  python3 - "$version_file" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    for line in fh:
        m = re.match(r"^\s*version:\s*['\"]?v?([^'\"\s]+)['\"]?\s*$", line)
        if m:
            print(m.group(1), end="")
            break
PY
}

cmd_build() {
  check_base_requirements
  [[ -f "$PROD_COMPOSE_FILE" && -f "$CONFIG_FILE" ]] \
    || die "尚未初始化生产配置，请先执行: bash deploy/deploy-prod.sh init"

  local version git_sha build_time branch
  version="${CPR_VERSION:-$(read_release_version)}"
  git_sha="${CPR_GIT_SHA:-$(git -C "$INSTALL_DIR" rev-parse HEAD 2>/dev/null || printf 'unknown')}"
  branch="$(git -C "$INSTALL_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown')"
  build_time="${CPR_BUILD_TIME:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

  log "从源码构建生产镜像 ${CPR_IMAGE} (branch=${branch}, version=${version:-unknown}, sha=${git_sha:0:9})"
  DOCKER_BUILDKIT=1 \
  CPR_VERSION="$version" \
  CPR_GIT_SHA="$git_sha" \
  CPR_BUILD_TIME="$build_time" \
  CPR_WEB_BASE_PATH="$CPR_WEB_BASE_PATH" \
    prod_compose build codex-proxy-rs
}

probe_base_url() {
  local host="$CPR_BIND_HOST"
  case "$host" in
    0.0.0.0|"") host="127.0.0.1" ;;
    "::")       host="[::1]" ;;
    *:*)        [[ "$host" == \[*\] ]] || host="[${host}]" ;;
  esac
  printf 'http://%s:%s' "$host" "$CPR_HOST_PORT"
}

wait_for_service() {
  local deadline=$((SECONDS + WAIT_TIMEOUT))
  local ready_code="" health_code="" base_url
  base_url="$(probe_base_url)"

  info "等待网关完成数据库迁移并监听 ${base_url}/readyz（超时 ${WAIT_TIMEOUT}s）..."
  while (( SECONDS < deadline )); do
    ready_code="$(curl -g -s -o /dev/null -w '%{http_code}' --max-time 5 "${base_url}/readyz" || true)"
    health_code="$(curl -g -s -o /dev/null -w '%{http_code}' --max-time 5 "${base_url}/healthz" || true)"
    if [[ "$ready_code" == "204" && "$health_code" == "204" ]]; then
      log "服务就绪校验通过: /readyz=204, /healthz=204"
      return 0
    fi
    sleep 3
  done

  warn "等待超时：/readyz=${ready_code:-ERR}, /healthz=${health_code:-ERR}"
  warn "最近容器启动日志："
  prod_compose logs --tail=100 codex-proxy-rs || true
  return 1
}

cmd_up() {
  local recreate_flag=()
  if [[ "${1:-}" == "--force-recreate" ]]; then
    recreate_flag=(--force-recreate)
  elif [[ -n "${1:-}" ]]; then
    die "up 仅支持可选参数 --force-recreate，收到：${1}"
  fi

  check_base_requirements
  [[ -f "$PROD_COMPOSE_FILE" && -f "$CONFIG_FILE" ]] \
    || die "尚未初始化生产配置，请先执行: bash deploy/deploy-prod.sh init"

  docker image inspect "$CPR_IMAGE" >/dev/null 2>&1 \
    || die "本地不存在镜像 ${CPR_IMAGE}，请先执行: bash deploy/deploy-prod.sh build"

  setup_runtime_dirs
  prod_compose config --quiet

  log "启动 codex-proxy-rs 应用容器（仅单容器，不改动共享 PostgreSQL / Redis）"
  prod_compose up -d --no-build --no-deps "${recreate_flag[@]}" codex-proxy-rs
  wait_for_service
  prod_compose ps
}

cmd_deploy() {
  cmd_init
  cmd_build
  cmd_up

  printf '\n'
  printf '%b=============================================%b\n' "$GREEN" "$NC"
  printf '%b Codex Proxy RS (ray 分支) 生产部署完成%b\n' "$GREEN" "$NC"
  printf '%b=============================================%b\n' "$GREEN" "$NC"
  printf '本机监听地址:   http://%s:%s\n' "$CPR_BIND_HOST" "$CPR_HOST_PORT"
  printf '安装目录:       %s\n' "$INSTALL_DIR"
  printf '应用配置:       %s\n' "$CONFIG_FILE"
  printf '编排文件:       %s\n' "$PROD_COMPOSE_FILE"
  printf '共享网络:       %s (%s / %s db=%s)\n' "$SHARED_NETWORK" "$SHARED_PG_SERVICE" "$SHARED_REDIS_SERVICE" "$CPR_REDIS_DB"
  printf '应用日志目录:   %s/logs\n' "$RUNTIME_DIR"
  printf '\n'
}

cmd_restart() {
  check_base_requirements
  log "重启 codex-proxy-rs 容器"
  prod_compose restart codex-proxy-rs
  wait_for_service
}

cmd_stop() {
  check_base_requirements
  log "停止 codex-proxy-rs 容器（保留数据目录与共享 PostgreSQL / Redis）"
  prod_compose stop codex-proxy-rs
}

cmd_status() {
  check_base_requirements
  prod_compose ps
  local ready_code health_code base_url
  base_url="$(probe_base_url)"
  ready_code="$(curl -g -s -o /dev/null -w '%{http_code}' --max-time 5 "${base_url}/readyz" || true)"
  health_code="$(curl -g -s -o /dev/null -w '%{http_code}' --max-time 5 "${base_url}/healthz" || true)"
  info "HTTP 探针 (${base_url}): /readyz=${ready_code:-ERR}, /healthz=${health_code:-ERR}"
}

cmd_logs() {
  check_base_requirements
  info "注意：启用文件日志时 stdout 仅输出启动日志，业务日志请查看 ${RUNTIME_DIR}/logs/"
  prod_compose logs -f --tail=200 codex-proxy-rs
}

main() {
  local action="${1:-}"
  shift || true
  case "$action" in
    preflight) cmd_preflight ;;
    init)      cmd_init ;;
    build)     cmd_build ;;
    up)        cmd_up "$@" ;;
    deploy)    cmd_deploy ;;
    restart)   cmd_restart ;;
    stop)      cmd_stop ;;
    status)    cmd_status ;;
    logs)      cmd_logs ;;
    -h|--help|help|"")
      usage
      [[ -n "$action" ]] || exit 1
      ;;
    *)
      usage >&2
      die "未知命令：${action}"
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
