#!/usr/bin/env bash
# dsh-container 镜像冒烟测试(唯一的重门): 端到端验证镜像身份与行为 ——
# launch token 登录重定向、浏览器会话 cookie、Host/Origin/Sec-Fetch-Site 围栏、
# 客户端产物、遥测默认关闭、工具链分层布局、内置常用工具、容器内 podman 运行期
# 环境、supervisor 重启、登录页访问控制、以及 provenance/OCI labels/平台的一致性。
# 由 .github/workflows/smoke.yml 调用(ci 的 main 重门与 publish 发布门共用同一份);
# 本地 `just test` 走同一脚本。
#
# 用法: tests/smoke.sh <image> --expect-dsh-tag dsh-vX.Y.Z --expect-platform linux/<arch>
#                          [--expect-dsh-version X.Y.Z] [--diagnostic-dir DIR]
#   <image>                 本地镜像(load/已构建)或已推送引用(可含 @sha256:)
#   --expect-dsh-tag        必填: 镜像 provenance 必须记录的构建 tag
#   --expect-platform       必填: linux/amd64 或 linux/arm64, 必须与镜像平台一致
#   --expect-dsh-version    可选: 镜像内 dsh --version 必须等于该版本(不含 dsh-v)
#   --diagnostic-dir        诊断产物目录, 默认 /tmp/smoke-diag
# 退出码: 0 = 全绿; 1 = 断言失败(诊断见 diagnostic-dir); 64 = 用法错误
#
# 诊断产物: smoke-diagnostic.json(逐 check 耗时 / 失败点 / 容器日志尾 / 复现命令),
#           smoke-diagnostic.md(人读版), 由 workflow 作为 artifact 保留 14 天。
#
# 环境变量:
#   DOCKER    docker 二进制, 默认 docker; podman 用户可 DOCKER=podman
#   SMOKE_STRICT=1  GitHub Actions 中设置: 诊断写入 $GITHUB_STEP_SUMMARY 并输出注解
#   依赖: curl, awk, sed, jq(宿主侧诊断), python3(容器侧)
#
# SC2016: 本文件大量使用 `"$DOCKER" exec "$cid" sh -c '...'` 形式, 单引号是
# **故意**的 —— 里面的 $ 必须留给容器内的 sh 展开, 而不是在宿主 shell 展开。
# shellcheck disable=SC2016
set -euo pipefail

DOCKER="${DOCKER:-docker}"
command -v jq >/dev/null 2>&1 || { echo "error: jq is required on the host" >&2; exit 1; }
image=""
expect=""
expect_tag=""
expect_platform=""
DIAG_DIR="${SMOKE_DIAG_DIR:-/tmp/smoke-diag}"

usage() {
  cat >&2 <<'EOF'
usage: tests/smoke.sh <image> --expect-dsh-tag dsh-vX.Y.Z --expect-platform linux/amd64|linux/arm64
                       [--expect-dsh-version X.Y.Z] [--diagnostic-dir DIR]
EOF
  exit 64
}

while [ $# -gt 0 ]; do
  case "$1" in
    --expect-dsh-version)   [ $# -ge 2 ] || usage; expect="$2"; shift 2 ;;
    --expect-dsh-version=*) expect="${1#*=}"; shift ;;
    --expect-dsh-tag)       [ $# -ge 2 ] || usage; expect_tag="$2"; shift 2 ;;
    --expect-dsh-tag=*)     expect_tag="${1#*=}"; shift ;;
    --expect-platform)      [ $# -ge 2 ] || usage; expect_platform="$2"; shift 2 ;;
    --expect-platform=*)    expect_platform="${1#*=}"; shift ;;
    --diagnostic-dir)       [ $# -ge 2 ] || usage; DIAG_DIR="$2"; shift 2 ;;
    --diagnostic-dir=*)     DIAG_DIR="${1#*=}"; shift ;;
    -h|--help) usage ;;
    *)
      if [ -z "$image" ]; then
        image="$1"; shift
      else
        echo "unexpected argument: $1" >&2
        usage
      fi
      ;;
  esac
done
[ -n "$image" ] || usage
[ -n "$expect_tag" ] || { echo "error: --expect-dsh-tag is required" >&2; usage; }
case "$expect_platform" in
  linux/amd64|linux/arm64) ;;
  *) echo "error: --expect-platform must be linux/amd64 or linux/arm64" >&2; usage ;;
esac
mkdir -p "$DIAG_DIR"

cid=""
auth_cid=""
proxy_cid=""
custom_cid=""
cookie_jar="$(mktemp)"
cookie_relogin="$(mktemp)"
auth_cookie_jar="$(mktemp)"
auth_dsh_jar="$(mktemp)"
basic_jar="$(mktemp)"
auth_tmp="$(mktemp -d)"
trap '"$DOCKER" rm -f "$cid" "$auth_cid" "$proxy_cid" "$custom_cid" >/dev/null 2>&1 || true; rm -f "$cookie_jar" "$cookie_relogin" "$auth_cookie_jar" "$auth_dsh_jar" "$basic_jar"; rm -rf "$auth_tmp"' EXIT  # ok: cleanup

CHECKS_FILE="$DIAG_DIR/checks.jsonl"
: > "$CHECKS_FILE"
CURRENT_CHECK="startup"
CHECK_OPEN=0
CHECK_START="$(date +%s%3N)"
FAILURE_REPORTED=0
dsh_version=""
image_platform=""
prov_revision=""
prov_version=""

# 逐 check 记录耗时(JSON Lines); section 关掉上一个 check 即视为通过。
record() { # <id> <pass|fail> <ms> <message>
  jq -cn --arg id "$1" --arg status "$2" --argjson ms "$3" --arg msg "$4" \
    '{id:$id,status:$status,ms:$ms,message:$msg}' >> "$CHECKS_FILE"
}

section() { # <id>
  if [ "$CHECK_OPEN" = 1 ]; then
    record "$CURRENT_CHECK" pass "$(( $(date +%s%3N) - CHECK_START ))" ""
  fi
  CURRENT_CHECK="$1"
  CHECK_START="$(date +%s%3N)"
  CHECK_OPEN=1
  printf '=== [smoke] CHECK %s\n' "$CURRENT_CHECK"
}

container_logs_json() {
  local out='{}' pair name id tail
  for pair in "main:$cid" "auth:$auth_cid" "proxy:$proxy_cid"; do
    name="${pair%%:*}"; id="${pair#*:}"
    [ -n "$id" ] || continue
    tail="$("$DOCKER" logs --tail 60 "$id" 2>&1 || true)"  # ok: log-dump
    out="$(jq -c --arg n "$name" --arg l "$tail" '. + {($n): $l}' <<<"$out")"
  done
  printf '%s' "$out"
}

write_diagnostics() { # <pass|fail> <message>
  local status="$1" msg="$2" checks logs repro
  checks="[$(paste -sd, "$CHECKS_FILE")]"
  logs="$(container_logs_json)"
  repro="DOCKER=${DOCKER} tests/smoke.sh ${image} --expect-dsh-tag ${expect_tag} --expect-platform ${expect_platform}"
  jq -n --arg status "$status" --arg image "$image" \
        --arg platform "${image_platform:-$expect_platform}" \
        --arg dsh_tag "$expect_tag" --arg version "$dsh_version" \
        --arg check "$CURRENT_CHECK" --arg message "$msg" \
        --argjson checks "$checks" --argjson logs "$logs" --arg repro "$repro" \
    '{schema:1, ok:($status=="pass"), image:$image, platform:$platform, dsh_tag:$dsh_tag,
      dsh_version:$version,
      failed_check:(if $status=="fail" then $check else null end),
      message:(if $status=="fail" then $message else null end),
      checks:$checks, container_logs:$logs, repro:$repro}' \
    > "$DIAG_DIR/smoke-diagnostic.json"
  {
    printf '# smoke %s: %s\n\n' "$status" "$image"
    echo "| field | value |"
    echo "|---|---|"
    echo "| image | \`${image}\` |"
    echo "| platform | \`${image_platform:-$expect_platform}\` |"
    echo "| expected tag | \`${expect_tag}\` |"
    echo "| dsh version | \`${dsh_version:-unknown}\` |"
    if [ "$status" = fail ]; then
      echo "| failed check | \`${CURRENT_CHECK}\` |"
      printf '| message | %s |\n' "$msg"
    fi
    echo
    echo "## Checks"
    echo
    jq -r '.[] | "- `\(.id)` — \(.status) (\(.ms) ms)\(if .message != "" then ": " + .message else "" end)"' \
      <<<"$checks"
    if [ "$status" = fail ]; then
      echo
      echo "## Reproduce"
      echo
      echo '```sh'
      echo "$repro"
      echo '```'
      echo
      echo "Container log tails: \`container_logs\` in smoke-diagnostic.json, or smoke.log."
    fi
  } > "$DIAG_DIR/smoke-diagnostic.md"
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -w "${GITHUB_STEP_SUMMARY}" ]; then
      cat "$DIAG_DIR/smoke-diagnostic.md" >> "$GITHUB_STEP_SUMMARY"
    fi
    if [ "$status" = fail ]; then
      echo "::error title=smoke(${image_platform:-$expect_platform})::${CURRENT_CHECK}: ${msg}"
    fi
  fi
}

# 失败辅助: 记录失败点(行号 + 容器日志尾)后退出, 便于一次定位到具体断言。
die() {
  local msg="$*"
  FAILURE_REPORTED=1
  # 诊断写入自身的非零不应再触发 ERR trap(否则会重复/递归报告)。
  trap - ERR
  record "$CURRENT_CHECK" fail "$(( $(date +%s%3N) - CHECK_START ))" "${msg} (line ${BASH_LINENO[0]})"
  printf '=== [smoke] FAIL [%s] %s (line %s)\n' "$CURRENT_CHECK" "$msg" "${BASH_LINENO[0]}" >&2
  write_diagnostics fail "$msg"
  exit 1
}

# 非显式断言的命令失败也走同一份诊断: 否则 `set -e` 会在 docker inspect、
# 管道或临时文件操作失败时直接退出, artifact 里只剩一份没有 check 的日志。
on_unexpected_error() {
  local status="$1" line="$2" msg
  trap - ERR
  set +e
  if [ "$FAILURE_REPORTED" = 1 ]; then
    exit "$status"
  fi
  FAILURE_REPORTED=1
  msg="unexpected command failure (exit $status, line $line)"
  printf '=== [smoke] FAIL [%s] %s\n' "$CURRENT_CHECK" "$msg" >&2
  record "$CURRENT_CHECK" fail "$(( $(date +%s%3N) - CHECK_START ))" "$msg" || true  # ok: best-effort failure reporting
  write_diagnostics fail "$msg" || true  # ok: best-effort failure reporting
  exit "$status"
}

trap 'on_unexpected_error "$?" "$LINENO"' ERR


# 桥接 + 端口映射, 与默认部署方式一致(对外端口 3081)。
section "startup"
# 起容器失败(镜像不存在/没有 docker/端口占用)也要走诊断路径, 不被 set -e 静默吞掉。
if ! cid="$("$DOCKER" run -d --rm --name dsh-smoke -p 3081:3081 \
      -e DSH_HOME=/tmp/dsh-smoke-home \
      "$image" 2>/tmp/dsh-smoke-run.err)"; then
  tail -n 20 /tmp/dsh-smoke-run.err >&2 || true  # ok: log-dump
  die "failed to start the smoke container: $(tail -n 1 /tmp/dsh-smoke-run.err)"
fi

# dsh web 启动后会把登录 URL(?token=...)打印到容器日志; 插件把同一个 token
# 写到 /tmp/dsh-caddy/launch-token, Caddy 用它把浏览器首次访问 302 到
# /?token=...。这里取日志 token, 同时验证 Caddy 的 Location 与它一致。
running() { [ "$("$DOCKER" inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]; }
token=""
for _ in $(seq 1 60); do
  token="$("$DOCKER" logs "$cid" 2>&1 | grep -o 'token=[A-Za-z0-9_-]*' | head -n1 | cut -d= -f2 || true)"  # ok: log-dump
  [ -n "$token" ] && break
  running "$cid" || { "$DOCKER" logs --tail 30 "$cid" >&2 || true; die "container exited before printing a login token"; }  # ok: log-dump
  sleep 2
done
[ -n "$token" ] || { "$DOCKER" logs --tail 30 "$cid" >&2 || true; die "no login token printed by dsh web"; }  # ok: log-dump

# 栈引导顺序: dsh web 先行, 插件写出 launch token 后 dsh-web 才拉起 Caddy。
# token 出现后等 3081 可连通再继续, 消除引导竞态。
proxy_up=0
for _ in $(seq 1 60); do
  if curl -s -o /dev/null http://127.0.0.1:3081/ 2>/dev/null; then proxy_up=1; break; fi
  running "$cid" || { "$DOCKER" logs --tail 30 "$cid" >&2 || true; die "container exited before the proxy became ready"; }  # ok: log-dump
  sleep 1
done
[ "$proxy_up" = 1 ] || die "the proxy on 127.0.0.1:3081 did not become reachable within 60s"

section "runtime.args"
# entrypoint / dsh-web 的端口契约必须在启动 dsh 前失败关闭 —— 缺值、0、3081、
# 越界都不能进入服务栈。每个用例有界执行, 即使回归成阻塞启动也不会挂住重门。
expect_bad_port() { # <case> <expected message> <args...>
  local case_id="$1" expected="$2"
  shift 2
  local log
  log="$(mktemp)"
  local status=0
  set +e
  timeout 20 "$DOCKER" run --rm --name "dsh-smoke-port-$case_id" "$image" "$@" >"$log" 2>&1
  status=$?
  set -e
  "$DOCKER" rm -f "dsh-smoke-port-$case_id" >/dev/null 2>&1 || true  # ok: cleanup
  if [ "$status" = 0 ] || [ "$status" = 124 ]; then
    tail -n 20 "$log" >&2 || true  # ok: log-dump
    rm -f "$log"
    die "invalid port case '$case_id' did not fail fast (status $status)"
  fi
  grep -F -- "$expected" "$log" >/dev/null \
    || { tail -n 20 "$log" >&2 || true; rm -f "$log"; die "invalid port case '$case_id' lacked the expected message"; }  # ok: log-dump
  rm -f "$log"
}
expect_bad_port missing "--port requires a value" --port
expect_bad_port zero "--port 0 is not supported" --port 0
expect_bad_port proxy-port "conflicts with the exposed Caddy proxy port" --port 3081
expect_bad_port too-large "must be between 1 and 65535" --port 65536
expect_bad_port nonnumeric "must be a number" --port nope
# 独立执行 dsh-web 也不能绕过 entrypoint 的校验。
if "$DOCKER" exec "$cid" dsh-web --port 0 >/tmp/dsh-smoke-direct-port.log 2>&1; then
  die "dsh-web --port 0 unexpectedly started"
fi
grep -F "must be between 1 and 65535" /tmp/dsh-smoke-direct-port.log >/dev/null \
  || die "dsh-web --port 0 failed without the expected range error"

# 有效自定义内部端口: 外部仍固定 3081, Caddy 必须转发到 --port。
custom_cid="$("$DOCKER" run -d --rm --name dsh-smoke-custom-port \
  -p 127.0.0.1:3084:3081 -e DSH_HOME=/tmp/dsh-smoke-custom-home \
  "$image" --port 8080)"
custom_ready=0
for _ in $(seq 1 60); do
  custom_code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3084/ 2>/dev/null || true)"  # ok: probe-asserted-below
  if [ "$custom_code" = "302" ]; then custom_ready=1; break; fi
  running "$custom_cid" || { "$DOCKER" logs --tail 30 "$custom_cid" >&2 || true; die "custom-port container exited during startup"; }  # ok: log-dump
  sleep 1
done
[ "$custom_ready" = 1 ] || die "custom --port 8080 never served the login redirect through Caddy"
# exec 不会继承 pid1 运行期 export 的变量; 读 pid1 的 environ 才是 entrypoint
# 实际传给 dsh-web 的值(healthcheck 也用同一路径)。
"$DOCKER" exec "$custom_cid" sh -c 'tr "\0" "\n" < /proc/1/environ | grep -Fx "DSH_WEB_PORT=8080"' \
  || die "entrypoint did not forward the normalized custom port"
"$DOCKER" rm -f "$custom_cid" >/dev/null 2>&1 || true  # ok: cleanup
custom_cid=""

section "login.redirect"
# 1) 无会话 cookie 的 / 必须 302 到 /?token=...; 不能再像旧实现那样直接
# 返回页面(Caddy 不再注入 cookie)。Location 里的 token 必须与 dsh 日志一致。
redirect_headers="$(curl -sS -D - -o /dev/null http://127.0.0.1:3081/)"
printf '%s' "$redirect_headers" | grep -qi '^location: /?token=' \
  || die "GET / without a session cookie did not redirect to /?token=..."
redirect_status="$(printf '%s' "$redirect_headers" | sed -n '1s/.* \([0-9][0-9][0-9]\).*/\1/p')"
[ "$redirect_status" = "302" ] || die "GET / without a cookie returned $redirect_status, expected 302"
redirect_token="$(printf '%s' "$redirect_headers" | sed -n 's/^[Ll]ocation: \/?token=//p' | tr -d '\r')"
[ "$redirect_token" = "$token" ] \
  || die "Caddy redirect token does not match the dsh launch token"

section "login.cookie"
# 2) token 交换由浏览器完成: dsh 303 + Set-Cookie(HttpOnly/SameSite=Strict);
# 浏览器之后自己携带 cookie, Caddy 不再注入。
exchange_headers="$(curl -sS -D - -o /dev/null -c "$cookie_jar" \
  "http://127.0.0.1:3081/?token=$token")"
printf '%s' "$exchange_headers" | grep -qi '^HTTP/1.1 303' \
  || die "token exchange did not return 303"
printf '%s' "$exchange_headers" | grep -qi 'set-cookie:.*HttpOnly' \
  || die "token exchange Set-Cookie lacks HttpOnly"
printf '%s' "$exchange_headers" | grep -qi 'set-cookie:.*SameSite=Strict' \
  || die "token exchange Set-Cookie lacks SameSite=Strict"

# 3) 浏览器持有 cookie 后 / 返回完整页面。
proxied_open="$(curl -fsS -b "$cookie_jar" http://127.0.0.1:3081/)" \
  || die "GET / with the browser session cookie failed"
[[ "$proxied_open" == *'<title>DeepSeek Harness</title>'* ]] \
  || die "proxied / with the session cookie does not serve the app"
# 鉴权职责没有后退到 dsh: 3080 直连(绕过 Caddy)无 cookie 仍必须 401,
# 同网段容器/进程无法绕过代理直接使用。
direct_unauth="$("$DOCKER" exec "$cid" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3080/)"
[ "$direct_unauth" = "401" ] || die "direct dsh (3080) without cookie returned $direct_unauth, expected 401"

section "workspace.bootstrap"
# UI 默认 workspace bootstrap: dsh 通过 xdg-user-dir 解析系统 Documents 目录。
# 镜像必须带 xdg-user-dirs, entrypoint 必须提供 ~/Documents + user-dirs.dirs;
# 否则首屏会显示 "Unable to create default workspace"。
"$DOCKER" exec "$cid" sh -c 'test "$(xdg-user-dir DOCUMENTS)" = "$HOME/Documents" && test -d "$HOME/Documents"' \
  || die "xdg-user-dir DOCUMENTS is not provisioned by the image/entrypoint"
workspace_body="$(curl -sS -b "$cookie_jar" -X POST \
  http://127.0.0.1:3081/api/workspace/initializeDefault \
  -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"workspace/initializeDefault","payload":{"args":{}}}')"
[[ "$workspace_body" == *'"ok":true'* ]] \
  || die "workspace/initializeDefault failed: $workspace_body"
[[ "$workspace_body" == *'Documents/deepseek-harness/default-workspace'* ]] \
  || die "default workspace is not under Documents: $workspace_body"

section "http.cache"
# 首页必须 no-store: 防止镜像升级后浏览器沿用旧前端。
# 上游的索引入口有两个(dist 根 + 配置的 index path, 即 / 与 /index.html),
# 两个都必须禁缓存 —— 否则从 /index.html 进入的浏览器会缓存旧启动清单。
curl -sS -o /dev/null -D - -b "$cookie_jar" http://127.0.0.1:3081/ | grep -qi 'cache-control: no-store' \
  || die "GET / response lacks Cache-Control: no-store"
curl -sS -o /dev/null -D - -b "$cookie_jar" http://127.0.0.1:3081/index.html | grep -qi 'cache-control: no-store' \
  || die "GET /index.html response lacks Cache-Control: no-store (index entry caching not covered)"

section "client.boot"
# 会话内页面: 标题与前端补丁。先取回整个 index 再做包含判断,
# 避免 curl | grep -q 的 SIGPIPE/静默失败。
index_html="$(curl -fsS -b "$cookie_jar" http://127.0.0.1:3081/)" \
  || die "GET / with session cookie failed"
[[ "$index_html" == *'<title>DeepSeek Harness</title>'* ]] \
  || die "served index.html does not contain the expected title"
# 客户端 half 必须被 client-modules 扫描进 __DSH_BOOT__(Plugins 页的内置卡片);
# 这只是发现性断言, 卡片内容由 Playwright/人工预览覆盖。
[[ "$index_html" == *'"@dsh-container/adapt"'* ]] \
  || die "client half @dsh-container/adapt missing from __DSH_BOOT__"
# 客户端的 hero/侧栏图标由插件的 package asset 替换; 两条都验证可达, 失败时
# 样式里的 background-image 会 404 且默认图标已被隐藏, 卡片会缺图标。
for icon_variant in light dark; do
  icon_url="http://127.0.0.1:3081/plugins/@dsh-container/adapt/assets/container-adapt-icon-$icon_variant.svg"
  icon_status="$(curl -sS -b "$cookie_jar" -o /dev/null -w '%{http_code}' "$icon_url")"
  [ "$icon_status" = "200" ] || die "product mark $icon_variant returned $icon_status, expected 200"
done

section "static.assets"
# /assets/* 是 Vite 构建的内容哈希产物, 但 dsh 自己不给这棵树发任何缓存头
# (实测无 Cache-Control/ETag/Last-Modified) —— 少了 Caddy 补的 immutable, 浏览器
# 每次导航都要重下约 475 KiB 的 shell 资源。这里用索引里真正引用的第一个 assets
# JS 条目验证: 路径可达(200) 且响应带 immutable 头。资源请求同样要带会话 cookie。
asset_path="$(printf '%s' "$index_html" | grep -o 'assets/[A-Za-z0-9._-]\+\.js' | head -n1)"
[ -n "$asset_path" ] || die "served index references no hashed /assets JS entry"
asset_status="$(curl -sS -b "$cookie_jar" -o /dev/null -w '%{http_code}' "http://127.0.0.1:3081/$asset_path")"
[ "$asset_status" = "200" ] || die "GET /$asset_path returned $asset_status, expected 200"
asset_headers="$(curl -sS -b "$cookie_jar" -o /dev/null -D - "http://127.0.0.1:3081/$asset_path" | tr -d '\r')"
printf '%s\n' "$asset_headers" | grep -qi '^cache-control: public, max-age=31536000, immutable$' \
  || die "GET /$asset_path lacks the immutable Cache-Control header (hashed asset caching not applied)"
[ "$(printf '%s\n' "$asset_headers" | grep -ci '^cache-control:')" = "1" ] \
  || die "GET /$asset_path has multiple Cache-Control headers (upstream no-cache would defeat immutable caching)"
# 压缩由 Caddy 统一做: 主反代先删除 Accept-Encoding 让 dsh 返回 identity, 再按
# 浏览器协商输出 zstd 或 gzip。zstd 只可能来自 Caddy(dsh 只支持 gzip), 因此这条
# 同时验证了 header_up -Accept-Encoding 与 encode 两边都在。
curl -sS -b "$cookie_jar" -o /dev/null -D - -H 'Accept-Encoding: zstd' \
  "http://127.0.0.1:3081/$asset_path" \
  | grep -qi '^content-encoding: zstd' \
  || die "GET /$asset_path with Accept-Encoding: zstd is not zstd-compressed by Caddy"
curl -sS -b "$cookie_jar" -o /dev/null -D - -H 'Accept-Encoding: gzip' \
  "http://127.0.0.1:3081/$asset_path" \
  | grep -qi '^content-encoding: gzip' \
  || die "GET /$asset_path with Accept-Encoding: gzip is not gzip-compressed by Caddy"

section "health"
# HEALTHCHECK 本身也要能被 Docker 判为 healthy。
health=""
for _ in $(seq 1 40); do
  health="$("$DOCKER" inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null || true)"  # ok: probe-asserted-below
  if [ "$health" = "healthy" ]; then break; fi
  sleep 2
done
[ "$health" = "healthy" ] || die "container health status is '$health', expected healthy"

section "toolchain.versions"
# 工具链与 dsh 版本; 发布构建必须与官方仓库 tag 的版本号一致。
dsh_version="$("$DOCKER" exec "$cid" dsh --version | head -n1 | tr -d '\r\n' | sed 's/^v//')"
echo "$dsh_version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+' \
  || die "dsh --version output '$dsh_version' is not a semver"
if [ -n "$expect" ]; then
  [ "$dsh_version" = "$expect" ] \
    || die "dsh version '$dsh_version' does not match expected version $expect"
fi
"$DOCKER" exec "$cid" node --version | grep -Eq '^v[0-9]+\.' \
  || die "node version check failed"
"$DOCKER" exec "$cid" cargo --version | grep -Eq '^cargo [0-9]+\.' \
  || die "cargo version check failed"
"$DOCKER" exec "$cid" uv --version | grep -Eq '^uv [0-9]+\.' \
  || die "uv version check failed"
"$DOCKER" exec "$cid" pnpm --version | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+' \
  || die "pnpm version check failed"
"$DOCKER" exec "$cid" podman --version | grep -Eq '^podman version [0-9]+\.' \
  || die "podman version check failed"
"$DOCKER" exec "$cid" gh --version | grep -Eq '^gh version [0-9]+\.' \
  || die "gh version check failed"

# 内置常用 CLI 工具(系统层烘干): agent 高频命令开箱可用, 不依赖容器内现装
# —— runtime apt install 落在可写层, 容器重建即丢, 所以常用的必须进镜像。
# fd 是 Debian fd-find(fdfind)的系统层真名别名。
# 第二组是本镜像运维面更依赖的诊断工具: 网络栈(Caddy→dsh、嵌套 podman 的
# slirp4netns)与进程排查。tcpdump/iftop/mtr 刻意不在其中 —— 容器没有
# CAP_NET_RAW, 装了也抓不到包(docs/tools.md § Built-in tools)。
# just/shellcheck 让仓库自己的 justfile 与 lint 在容器内可跑。
"$DOCKER" exec "$cid" sh -c '
  for t in rg fd patch zip less vi nano ssh rsync wget tree htop sqlite3 tmux crun; do
    command -v "$t" >/dev/null || { echo "missing built-in tool: $t" >&2; exit 1; }
  done
  for t in dig nc socat traceroute iperf3 nft file ncdu strace zstd lz4 bc sponge pv uuidgen xdg-user-dir just shellcheck; do
    command -v "$t" >/dev/null || { echo "missing built-in diagnostics tool: $t" >&2; exit 1; }
  done
  python3 --version
  fd --version
  crun --version
  git lfs version
' || die "built-in tool check failed"

# yq 经 uv tool 装进镜像(非 apt): 二进制软链在 /usr/local/bin, venv 在
# /opt/uv-tools。它是 kislyuk 的 Python yq(4.x, 调用 /usr/bin/jq 处理 JSON),
# 因此版本行会顺带打印 jq 的版本。
"$DOCKER" exec "$cid" sh -c '
  test -x /usr/local/bin/yq || { echo "yq shim missing" >&2; exit 1; }
  test -d /opt/uv-tools/yq || { echo "yq venv missing" >&2; exit 1; }
  yq --version
' | grep -Eq '^yq [0-9]+\.' || die "yq is not the expected uv-tool install"

# pnpm 全局安装契约: pnpm 把可执行文件放在 $PNPM_HOME/bin, PATH 必须包含它。
# 断言解析结果 + PATH 成员, 而不是真去装一个包 —— 后者要拉 npm registry,
# 会让冒烟测试多一个网络依赖; 而"目录不在 PATH"正是 pnpm 自己报错拒装的
# 原因(旧镜像的回归: 装出来的命令不可见)。不设 pipefail 时管道右侧的
# grep 退出码即整条管道的结果, 符合这里的判据。
"$DOCKER" exec "$cid" sh -c '
  home="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
  pnpm_home="${PNPM_HOME:-$home/.local/share/pnpm}"
  bin="$(pnpm bin -g)" || exit 1
  test "$bin" = "$pnpm_home/bin" || { echo "pnpm global bin is \"$bin\", expected \"$pnpm_home/bin\"" >&2; exit 1; }
  case ":$PATH:" in
    *":$bin:"*) ;;
    *) echo "pnpm global bin \"$bin\" is not on PATH; pnpm add -g would refuse to install" >&2; exit 1 ;;
  esac
' || die "pnpm global install contract check failed"

section "podman.runtime"
# 容器内 rootless podman 运行期契约(podman 5.4.2 实测):
# XDG_RUNTIME_DIR 由 entrypoint provision; /etc/subuid、/etc/subgid 各自必须
# 只有一行 dsh 区间(重复行使 newuidmap 写出重叠映射, 内核 EINVAL, rootless
# podman 建不了 userns); 镜像不再导出 _CONTAINERS_USERNS_CONFIGURED=1 ——
# podman 5.x 下该变量让 rootless 侧跳过 userns 创建而 store/network 不初始化,
# 之后每条命令 nil panic; containers.conf 预设 slirp4netns + 空 default_sysctls。
"$DOCKER" exec "$cid" sh -c 'tr "\0" "\n" < /proc/1/environ | grep -Fx "XDG_RUNTIME_DIR=/run/user/1000"' \
  || die "entrypoint did not export XDG_RUNTIME_DIR=/run/user/1000"
"$DOCKER" exec "$cid" sh -c 'test -d /run/user/1000 && test -O /run/user/1000' \
  || die "XDG_RUNTIME_DIR not provisioned (or not owned by the runtime user)"
"$DOCKER" exec "$cid" sh -c 'test "$(grep -c "^dsh:100000:65536$" /etc/subuid)" = 1 && test "$(grep -c "^dsh:100000:65536$" /etc/subgid)" = 1' \
  || die "subuid/subgid must carry the dsh range exactly once (duplicates break newuidmap)"
"$DOCKER" exec "$cid" sh -c '! tr "\0" "\n" < /proc/1/environ | grep -Fxq "_CONTAINERS_USERNS_CONFIGURED=1"' \
  || die "_CONTAINERS_USERNS_CONFIGURED must NOT be set (breaks podman 5.x rootless)"
"$DOCKER" exec "$cid" sh -c 'grep -q "^default_rootless_network_cmd = \"slirp4netns\"$" /etc/containers/containers.conf' \
  || die "containers.conf must preset the rootless network command to slirp4netns"

section "layout.three-zone"
# 分层布局: 工具链是镜像系统层真二进制(/usr/local/bin, /opt/rust),
# 卷上只有可写缓存与自装区 —— 路径解析与读写边界都必须成立。
"$DOCKER" exec "$cid" sh -c '
  home="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
  cargo_home="${CARGO_HOME:-$home/.cargo}"
  pnpm_home="${PNPM_HOME:-$home/.local/share/pnpm}"
  test "$(command -v uv)" = "/usr/local/bin/uv"
  test "$(command -v pnpm)" = "/usr/local/bin/pnpm"
  test "$(command -v cargo)" = "/usr/local/bin/cargo"
  test -d "${RUSTUP_HOME:-/opt/rust/rustup}/toolchains"
  # rustup 运行期必须能写 RUSTUP_HOME(settings/tmp/downloads/toolchains);
  # 容器重建后属主回到 root 的回归由 entrypoint 自愈兜底, 这里断言结果。
  test -w "${RUSTUP_HOME:-/opt/rust/rustup}"
  test -w "$cargo_home"
  test -w "$home/.local/bin"
  mkdir -p "$cargo_home/registry/cache" "$cargo_home/registry/index" "$pnpm_home"
' || die "toolchain/user-layer layout check failed"

section "layout.volume-shadowing"
# 旧卷工具副本不得遮蔽镜像真二进制: 种入旧 uv 后 PATH 镜像优先仍解析到
# /usr/local/bin/uv(清理不进镜像, 手动步骤见 docs/releasing.md)。
"$DOCKER" exec "$cid" sh -c 'home="$(getent passwd "$(id -u)" | cut -d: -f6)"; printf "#!/bin/sh\necho \"uv 0.0.1 (fake-old)\"\n" > "$home/.local/bin/uv" && chmod +x "$home/.local/bin/uv"'
"$DOCKER" exec "$cid" sh -c 'test "$(command -v uv)" = "/usr/local/bin/uv"' \
  || die "a stale volume uv copy shadows the image-provided uv"
"$DOCKER" exec "$cid" sh -c 'home="$(getent passwd "$(id -u)" | cut -d: -f6)"; rm -f "$home/.local/bin/uv"'
# Caddy 代理已在容器内运行(保留 Host/Origin + token 登录重定向)
"$DOCKER" exec "$cid" sh -c 'pgrep -x caddy >/dev/null' \
  || die "caddy process not found inside the container"
section "telemetry.default-off"
# 遥测默认关闭: entrypoint 必须把 DSH_TELEMETRY_MODE=DISABLED 传给 dsh web
# (用户点反馈时不会把完整会话上下文发往 harness-telemetry.deepseeksvc.com)。
# dsh web 是容器内唯一的常驻 node 进程(启动命令为 --profile web 形式,
# 不能按 "dsh web" 字样匹配; pgrep -f 会匹配到 exec 的 sh 自身)。
# dsh-web 在每次拉起子进程后把 PID 写进 /tmp/dsh-web.pid —— 直接读它, 不靠
# 进程名匹配(comm 会随 Node/上游改动而变, 曾经因此误报 "process not found")。
dsh_pid="$("$DOCKER" exec "$cid" cat /tmp/dsh-web.pid 2>/dev/null || true)"  # ok: probe-asserted-below
if [ -z "$dsh_pid" ] || ! "$DOCKER" exec "$cid" sh -c 'kill -0 "$1" 2>/dev/null' _ "$dsh_pid"; then
  # 失败时把容器内进程表打进日志/诊断: 下次同类失败不用再猜进程名或命名空间。
  "$DOCKER" exec "$cid" ps -ef >&2 2>&1 || true  # ok: log-dump
  die "dsh web pid is missing or not running (pid '${dsh_pid:-<unset>}' from /tmp/dsh-web.pid)"
fi
"$DOCKER" exec "$cid" sh -c 'tr "\0" "\n" < "/proc/$1/environ" | grep -Fx "DSH_TELEMETRY_MODE=DISABLED"' _ "$dsh_pid" \
  || die "dsh web is not running with DSH_TELEMETRY_MODE=DISABLED"
# 持久临时目录: dsh/agent 的 os.tmpdir() 落在卷上, /tmp 保持临时语义
# (launch token/Caddyfile/PID 仍走 /tmp)。目录必须存在且为 0700。
"$DOCKER" exec "$cid" sh -c 'tr "\0" "\n" < "/proc/$1/environ" | grep -Fx "TMPDIR=/home/dsh/.dsh/tmp"' _ "$dsh_pid" \
  || die "dsh web is not running with TMPDIR=/home/dsh/.dsh/tmp"
"$DOCKER" exec "$cid" sh -c 'test "$(stat -c %a "$HOME/.dsh/tmp")" = 700 && test -w "$HOME/.dsh/tmp"' \
  || die "persistent TMPDIR ~/.dsh/tmp is missing or not 0700"
# dsh 必须解析到镜像内版本 (卷中旧 npm 副本若存在也不得遮蔽)。
"$DOCKER" exec "$cid" sh -c '[ "$(command -v dsh)" = "/usr/local/bin/dsh" ]' \
  || die "dsh does not resolve to the image-provided /usr/local/bin/dsh"
section "provenance"
"$DOCKER" exec "$cid" cat /etc/dsh-container/provenance.json | grep -q '"image":"ghcr.io/niyueee/dsh-container"' \
  || die "image provenance stamp missing or invalid"
# 镜像拥有全部工具链后, provenance 首次能如实记录实际工具版本
"$DOCKER" exec "$cid" jq -e '.tools.node and .tools.pnpm and .tools.rust and .tools.uv' \
  /etc/dsh-container/provenance.json >/dev/null \
  || die "provenance tool versions missing"

# 镜像身份: provenance / OCI labels / 平台 / 工具版本必须互相对齐。这取代了旧的
# 静态契约检查 —— 任何"构建参数丢了"或"架构错了"都会在这里红。
section "identity"
prov="$("$DOCKER" exec "$cid" cat /etc/dsh-container/provenance.json)"
jq -e '.schema == 1' <<<"$prov" >/dev/null || die "provenance schema is not 1"
[ "$(jq -r '.image' <<<"$prov")" = "ghcr.io/niyueee/dsh-container" ] \
  || die "provenance image name is wrong"
[ "$(jq -r '.dsh_tag' <<<"$prov")" = "$expect_tag" ] \
  || die "provenance dsh_tag '$(jq -r '.dsh_tag' <<<"$prov")' != expected '$expect_tag'"
prov_version="$(jq -r '.version' <<<"$prov")"
prov_revision="$(jq -r '.revision' <<<"$prov")"
[ -n "$prov_version" ] || die "provenance version is empty"
[ -n "$prov_revision" ] || die "provenance revision is empty"

labels="$("$DOCKER" inspect -f '{{json .Config.Labels}}' "$image")"
for key in org.opencontainers.image.title org.opencontainers.image.source \
           org.opencontainers.image.version org.opencontainers.image.revision \
           org.opencontainers.image.ref.name; do
  [ "$(jq -r --arg k "$key" '.[$k] // empty' <<<"$labels")" != "" ] \
    || die "OCI label $key is missing"
done
[ "$(jq -r '."org.opencontainers.image.source"' <<<"$labels")" = "https://github.com/niyueee/dsh-container" ] \
  || die "OCI source label is wrong"
[ "$(jq -r '."org.opencontainers.image.version"' <<<"$labels")" = "$prov_version" ] \
  || die "OCI version label != provenance version"
[ "$(jq -r '."org.opencontainers.image.revision"' <<<"$labels")" = "$prov_revision" ] \
  || die "OCI revision label != provenance revision"

image_platform="$("$DOCKER" inspect -f '{{.Os}}/{{.Architecture}}' "$image")"
[ "$image_platform" = "$expect_platform" ] \
  || die "image platform is '$image_platform', expected '$expect_platform'"

[ "$(jq -r '.tools.node' <<<"$prov")" = "$("$DOCKER" exec "$cid" node --version)" ] \
  || die "provenance node != node --version"
[ "$(jq -r '.tools.pnpm' <<<"$prov")" = "$("$DOCKER" exec "$cid" pnpm --version)" ] \
  || die "provenance pnpm != pnpm --version"
[ "$(jq -r '.tools.uv' <<<"$prov")" = "$("$DOCKER" exec "$cid" uv --version | awk '{print $2}')" ] \
  || die "provenance uv != uv --version"
[ "$(jq -r '.tools.rust' <<<"$prov")" = "$("$DOCKER" exec "$cid" rustc --version | awk '{print $2}')" ] \
  || die "provenance rust != rustc --version"

# 运行时身份: uid/HOME/cwd/sudo 都是 entrypoint 契约的一部分。
section "runtime.identity"
[ "$("$DOCKER" exec "$cid" id -u)" = "1000" ] || die "runtime uid is not 1000"
[ "$("$DOCKER" exec "$cid" id -un)" = "dsh" ] || die "runtime user is not dsh"
[ "$("$DOCKER" exec "$cid" sh -c 'printf %s "$HOME"')" = "/home/dsh" ] || die "HOME is not /home/dsh"
[ "$("$DOCKER" exec "$cid" pwd)" = "/home/dsh" ] || die "process cwd is not \$HOME"
[ "$("$DOCKER" exec "$cid" stat -c %U /home/dsh)" = "dsh" ] || die "/home/dsh is not owned by dsh"
"$DOCKER" exec "$cid" sudo -n true || die "passwordless sudo is not available"
[ "$("$DOCKER" exec "$cid" sudo -n id -u)" = "0" ] || die "sudo -n did not grant uid 0"

section "supervisor.files"
# supervisor 安全细节: launch token/Caddyfile 仅运行时用户可读;
# 未启用访问控制的 Caddyfile 只允许 header_up -Accept-Encoding(两个反代块删除
# 请求头让 Caddy 负责压缩), 不注入 cookie, 也不改写 Host/Origin; 必须有登录重定向。
"$DOCKER" exec "$cid" sh -c \
  '[ "$(stat -c %a /tmp/dsh-caddy/launch-token)" = "600" ] && [ "$(stat -c %a /tmp/dsh-caddy/Caddyfile)" = "600" ]' \
  || die "launch-token/Caddyfile permissions are not 0600"
"$DOCKER" exec "$cid" sh -c '
  f=/tmp/dsh-caddy/Caddyfile
  [ "$(grep -c header_up "$f")" = "2" ] &&
  [ "$(grep "header_up " "$f" | grep -vc "header_up -Accept-Encoding")" = "0" ] &&
  ! grep -qE "header_up[[:space:]]+[-]?(Host|Cookie|Origin)([[:space:]]|$)" "$f"
' \
  || die "Caddyfile rewrites/injects upstream headers, or lacks the compression-only header_up -Accept-Encoding"
"$DOCKER" exec "$cid" sh -c 'grep -q "redir @needsLogin" /tmp/dsh-caddy/Caddyfile' \
  || die "Caddyfile lacks the launch-token login redirect"
# launch token 由容器适配插件在 dsh 进程内写出。插件走 ctx.logger, 但本 profile
# 没有任何 console exporter, 因此插件自己注册了一个"只导出本插件日志"的
# exporter(见 index.js) —— 这一行同时钉住"日志确实落到了容器日志"。
"$DOCKER" logs "$cid" 2>&1 | grep -E 'dsh-container-adapt.*launch token written' \
  || die "container-adapt plugin did not write the launch token (or its log line is not visible)"
"$DOCKER" logs "$cid" 2>&1 | grep -F 'WARNING: the proxy listens on 0.0.0.0:3081 with NO authentication' \
  || die "no-auth proxy did not print the exposure warning"

section "api.fence"
# 特权 API(/api/settings/describe): 浏览器 cookie 经代理 200; 无 cookie 401;
# 3080 直连无 cookie 也必须 401 —— 同网段容器无法绕过代理拿特权接口。
settings_code="$(curl -sS -b "$cookie_jar" -o /dev/null -w '%{http_code}' -X POST \
  http://127.0.0.1:3081/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$settings_code" = "200" ] || die "proxied /api/settings/describe returned $settings_code, expected 200"
settings_nocookie="$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
  http://127.0.0.1:3081/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$settings_nocookie" = "401" ] || die "proxied API without cookie returned $settings_nocookie, expected 401"
direct_api="$("$DOCKER" exec "$cid" curl -s -o /dev/null -w '%{http_code}' -X POST \
  http://127.0.0.1:3080/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$direct_api" = "401" ] || die "direct dsh (3080) /api without cookie returned $direct_api, expected 401"

section "settings.document"
# 设置 > 打开配置文件按钮隐藏: 容器无桌面, 上游 openSettingsDocument 无
# headless 兜底 —— 插件包 settingsController 实例的 describe, 上游 describe
# 即返回 hasDocument:false。
settings_body="$(curl -sS -b "$cookie_jar" -X POST http://127.0.0.1:3081/api/settings/describe \
  -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[[ "$settings_body" == *'"hasDocument":false'* ]] \
  || die "settings describe did not report hasDocument:false (button-hide fuse broken): $settings_body"
# 旧下载入口已删除: /download/settings.yaml 只应落到前端 SPA fallback
# (HTML 页面), 任何 content-disposition: attachment 响应都意味着端点回归。
dl_gone="$(curl -sS -b "$cookie_jar" -D - -o /dev/null http://127.0.0.1:3081/download/settings.yaml)"
printf '%s' "$dl_gone" | grep -qi 'content-disposition: attachment' \
  && die "removed download endpoint still serves /download/settings.yaml"

# 自 0.2.1-alpha.3 起不再注入 __DSH_TRANSPORT__ —— 0.2.1 上它唯一剩下的消费者
# 是设置文档 controller, 而按钮已由 hasDocument:false 隐藏; 这个负向断言防止
# 兼容层被无意间重新加回来。
[[ "$index_html" != *"__DSH_TRANSPORT__"* ]] \
  || die "served index unexpectedly carries the retired __DSH_TRANSPORT__ row"

section "host.allowlist"
# Host 允许列表: 默认只接受 loopback; 未授权的 dsh.test/evil.test 必须 403。
# 这正是 DNS rebinding 的防线 —— 不能像旧实现那样把任意 Host 改写成 loopback。
host_evil="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.test' http://127.0.0.1:3081/)"
[ "$host_evil" = "403" ] || die "Host: evil.test returned $host_evil, expected 403"
host_untrusted="$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: dsh.test' http://127.0.0.1:3081/)"
[ "$host_untrusted" = "403" ] || die "Host: dsh.test returned $host_untrusted, expected 403 (not in the allowlist)"
# Origin 围栏: 带合法 cookie 但 Origin 不是本 authority, dsh 必须 403。
origin_evil="$(curl -sS -b "$cookie_jar" -o /dev/null -w '%{http_code}' \
  -H 'Origin: http://evil.test' -X POST http://127.0.0.1:3081/api/settings/describe \
  -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$origin_evil" = "403" ] || die "API with evil Origin returned $origin_evil, expected 403"
# Sec-Fetch-Site 是围栏的第三个判据: 显式 cross-site 标签一律拒绝(与 Origin 无关)。
origin_cross="$(curl -sS -b "$cookie_jar" -o /dev/null -w '%{http_code}' \
  -H 'Sec-Fetch-Site: cross-site' -X POST http://127.0.0.1:3081/api/settings/describe \
  -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$origin_cross" = "403" ] || die "Sec-Fetch-Site: cross-site returned $origin_cross, expected 403"
section "plugin.install"
# 容器适配插件(container/plugin/)必须随镜像安装。镜像不再做构建期后处理
# (抽图 / minify / 重算 build record 都已删除), 因此只需 host 与 overlay 两个文件。
"$DOCKER" exec "$cid" sh -c 'test -f /opt/dsh-container-plugin/index.js && test -f /opt/dsh-container-plugin/overlay.yml && test -f /opt/dsh-container-plugin/lib/client.js && test -f /opt/dsh-container-plugin/lib/assets/container-adapt-icon-light.svg && test -f /opt/dsh-container-plugin/lib/assets/container-adapt-icon-dark.svg' \
  || die "container-adapt plugin files missing in the image"

section "sandbox.landlock"
# 沙箱后端: dsh 的 workspace-write 需要 bwrap 或 Landlock, 镜像刻意不装 bwrap
# (容器内 unprivileged userns 不可靠), 因此必须带上 static-musl 的 landlock-run。
# --probe 会真的建一个 Landlock ruleset 并验证内核执行了它 —— 只查文件存在不够:
# 内核无 Landlock 或被 seccomp 拦掉时, agent 的 bash 会 fail-closed(fail 在这里
# 比在发布流水线里盲跑好)。glob 兼容 amd64/arm64。
"$DOCKER" exec "$cid" sh -c 'for p in /opt/deepseek-harness/native/system/packages/linux-*/bin/landlock-run; do [ -x "$p" ] && exec "$p" --probe; done; exit 1' \
  || die "sandbox backend (landlock-run) missing or not enforced in the image"

section "client.assets"
# 客户端产物: 上游自己压缩 bundle, 并把客户端图片 emit 成 lib/assets 文件(由
# /plugins/<包名>/assets/... 提供), 镜像不再抽图或构建期改字节(运行期传输压缩由
# Caddy 做, 见 static.assets)。这里守住两条:
# 合并包里不得出现 >=100 KiB 的内联 base64 图, 且 settings-account 所在的初始
# combo 线上体积不得显著增长。合并包 URL 从服务端渲染的索引里取。
combo_url="$(grep -oE "plugins/\?\?[^\"' ]*" <<<"$index_html" | grep -m1 'dsh-client-ui-settings-account' || true)"  # ok: probe-asserted-below
# 服务端渲染的索引把 URL 里的 & 转义成 &amp; —— 直接拿去 curl 会 404(参数名变成
# "amp;rev")。注意 bash 的 ${var//pat/rep} 里替换串的 & 表示"匹配到的文本", 必须写成
# \& 才是字面量 &, 否则等于没替换。
combo_url="${combo_url//&amp;/\&}"
case "$combo_url" in
  ''|/*) ;;
  *) combo_url="/$combo_url" ;;
esac
[ -n "$combo_url" ] || die "settings-account combo bundle URL not found in served index"
case "$combo_url" in
  *'&rev='*) ;;
  *) die "extracted combo URL has no rev parameter (did the index escaping change?): ${combo_url:0:120}" ;;
esac
combo_body="$(mktemp)"
combo_bytes="$(curl -fsS -b "$cookie_jar" --compressed -o "$combo_body" -w '%{size_download}' "http://127.0.0.1:3081${combo_url}")" \
  || die "fetching the combined client bundle failed"
# 阈值是"解码后 >= 100 KiB" = base64 载荷 >= 136536 字符(4*ceil(102400/3))。
# 用 grep -oE + awk 而不是 `{136536,}` 这类巨大重复量词: 部分 grep(如 Debian 13 的
# 3.11)对这种量词直接报 "Regular expression too big" 并以 2 退出, 而 if 会把非零
# 当成"没命中", 断言就静默失效了。上游一旦把大图重新内联, 这里必然命中 ——
# 那是明确的回退信号, 不能在镜像里无补救地放过。
if grep -oE 'base64,[A-Za-z0-9+/=]+' "$combo_body" \
  | awk 'length($0) >= 136536 { hit = 1 } END { exit hit ? 0 : 1 }'; then
  die "served client bundle inlines a large base64 image (did upstream re-inline a client asset?)"
fi
# 体积断言: 0.3.0-rc.4 实测该 combo 约 1.9 MiB(gzip)/1.7 MiB(zstd) 线上字节
# (Caddy 压缩上游原始产物), 上限 3 MiB 留余量。上游显著增长或压缩被关掉(退回
# identity 约 4 MB+ 或 gzip 体积明显变大)时会在这里失败 —— 那正是需要重新测量
# 的信号。
[ "$combo_bytes" -lt 3145728 ] \
  || die "combined client bundle is ${combo_bytes} bytes compressed; expected < 3 MiB (re-measure if upstream grew)"
rm -f "$combo_body"

section "restart.supervisor"
# dsh web 守护/重启: dsh-restart 后 dsh-web 重新拉起, 新进程的 launch token 变化,
# Caddy 热更新 Location; 旧浏览器 cookie 仍有效(dsh 签名密钥持久化在卷上)。
"$DOCKER" exec "$cid" dsh-restart || die "dsh-restart failed"
token2=""
for _ in $(seq 1 90); do
  token2="$("$DOCKER" logs "$cid" 2>&1 | grep -o 'token=[A-Za-z0-9_-]*' | tail -n1 | cut -d= -f2 || true)"  # ok: log-dump
  if [ -n "$token2" ] && [ "$token2" != "$token" ]; then break; fi
  sleep 1
done
if [ -z "$token2" ] || [ "$token2" = "$token" ]; then
  die "dsh-restart did not produce a new launch token"
fi

# Caddy 必须把新的 Location 收敛到新 token(supervisor 通过 caddy reload 热更新)。
redirect2_ok=0
for _ in $(seq 1 30); do
  loc2="$(curl -sS -D - -o /dev/null http://127.0.0.1:3081/ | sed -n 's/^[Ll]ocation: //p' | tr -d '\r')"
  case "$loc2" in
    *"token=$token2") redirect2_ok=1; break ;;
  esac
  sleep 1
done
[ "$redirect2_ok" = 1 ] || die "Caddy redirect did not converge to the new launch token after dsh-restart"

# 旧 token 必须失效; 新 token 交换 303; 新浏览器会话可用。
old_token_code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3081/?token=$token" || true)"  # ok: probe-asserted-below
[ "$old_token_code" = "401" ] || die "stale launch token returned $old_token_code, expected 401"
exchange2="$(curl -sS -o /dev/null -w '%{http_code}' -c "$cookie_relogin" \
  "http://127.0.0.1:3081/?token=$token2" || true)"  # ok: probe-asserted-below
[ "$exchange2" = "303" ] || die "re-login after dsh-restart failed (last exchange=${exchange2:-none})"

# 会话跨 dsh web 重启存活: 重启前的浏览器 cookie 必须仍然 200(不依赖重新注入)。
survive=""
for _ in $(seq 1 15); do
  survive="$(curl -s -o /dev/null -w '%{http_code}' -b "$cookie_jar" http://127.0.0.1:3081/ || true)"  # ok: probe-asserted-below
  [ "$survive" = "200" ] && break
  sleep 1
done
[ "$survive" = "200" ] \
  || die "browser session cookie did not survive dsh-restart (code=$survive)"
settings_restart=""
for _ in $(seq 1 15); do
  settings_restart="$(curl -s -b "$cookie_jar" -o /dev/null -w '%{http_code}' -X POST \
    http://127.0.0.1:3081/api/settings/describe -H 'content-type: application/json' \
    --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}' || true)"  # ok: probe-asserted-below
  [ "$settings_restart" = "200" ] && break
  sleep 1
done
[ "$settings_restart" = "200" ] \
  || die "proxied /api/settings/describe after dsh-restart returned $settings_restart, expected 200"
index_restart="$(curl -fsS -b "$cookie_jar" http://127.0.0.1:3081/)" \
  || die "GET / after restart failed"
[[ "$index_restart" == *'<title>DeepSeek Harness</title>'* ]] \
  || die "served index.html after restart lacks the expected title"
[[ "$index_restart" != *"__DSH_TRANSPORT__"* ]] \
  || die "retired __DSH_TRANSPORT__ row reappeared after dsh web restart"

section "auth.login"
# 访问控制模式(DSH_PROXY_USER + DSH_PROXY_PASSWORD): 浏览器被 302 到 /login
# 账号密码页, 登录后签发代理会话 cookie; curl 与脚本仍可用 Authorization: Basic。
# 断言分六组:
#   1. 未登录: HTML 导航 302 /login(Location 不含 launch token), API 401,
#      任何响应都不带 WWW-Authenticate(浏览器不会弹原生框);
#   2. 登录页: 200 + CSP + 三个表单字段; 错误口令 200 且不建会话;
#   3. 正确口令 303 + cookie(HttpOnly/SameSite=Lax/Path=/; 勾选保持登录才有
#      Max-Age); 回跳只接受站内路径;
#   4. 带会话 cookie 完成 token 登录, root/API 200; curl -u 同样走通;
#      受信任的 Host dsh.test 也能登录; 未授权 Host 仍然 403;
#   5. WebSocket 只靠 dsh cookie;
#   6. 鉴权服务被杀后全站 502(fail-closed), supervisor 拉起后 /login 恢复 200。
auth_cid="$("$DOCKER" run -d --rm --name dsh-smoke-auth -p 127.0.0.1:3082:3081 \
  -e DSH_HOME=/tmp/dsh-smoke-auth-home \
  -e DSH_PUBLIC_URL=http://127.0.0.1:3082/ \
  -e DSH_TRUSTED_HOST=dsh.test \
  -e DSH_PROXY_USER=smoke \
  -e DSH_PROXY_PASSWORD=smoke-pass \
  "$image")"
auth_token=""
for _ in $(seq 1 60); do
  auth_token="$("$DOCKER" logs "$auth_cid" 2>&1 | grep -o 'token=[A-Za-z0-9_-]*' | head -n1 | cut -d= -f2 || true)"  # ok: log-dump
  [ -n "$auth_token" ] && break
  running "$auth_cid" || { "$DOCKER" logs --tail 30 "$auth_cid" >&2 || true; die "access-control container exited before printing a login token"; }  # ok: log-dump
  sleep 2
done
[ -n "$auth_token" ] || { "$DOCKER" logs --tail 30 "$auth_cid" >&2 || true; die "no login token printed by the access-control container"; }  # ok: log-dump
login_code=""
for _ in $(seq 1 60); do
  login_code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/login 2>/dev/null || true)"  # ok: probe-asserted-below
  [ "$login_code" = "200" ] && break
  running "$auth_cid" || { "$DOCKER" logs --tail 30 "$auth_cid" >&2 || true; die "access-control container exited before the login page became ready"; }  # ok: log-dump
  sleep 1
done
[ "$login_code" = "200" ] || die "login page returned ${login_code:-none}, expected 200"

# 1. 未登录的浏览器与 API。
nav_headers="$auth_tmp/nav_headers"
nav_code="$(curl -s -o /dev/null -D "$nav_headers" -w '%{http_code}' -H 'Accept: text/html' http://127.0.0.1:3082/session/abc)"
[ "$nav_code" = "302" ] || die "unauthenticated browser navigation returned $nav_code, expected 302 to /login"
nav_location="$(grep -i '^location:' "$nav_headers" | tr -d '\r' | sed 's/^[Ll]ocation:[[:space:]]*//')"
case "$nav_location" in
  /login\?next=*) ;;
  *) die "unauthenticated navigation went to '$nav_location', expected /login?next=..." ;;
esac
case "$nav_location" in *token=*) die "unauthenticated redirect leaked the launch token" ;; esac
if grep -qi '^www-authenticate:' "$nav_headers"; then
  die "unauthenticated response carries WWW-Authenticate (native dialog would appear)"
fi
unauth_api_headers="$auth_tmp/unauth_api_headers"
unauth_api="$(curl -s -o /dev/null -D "$unauth_api_headers" -w '%{http_code}' -X POST \
  http://127.0.0.1:3082/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$unauth_api" = "401" ] || die "unauthenticated API returned $unauth_api, expected 401"
if grep -qi '^www-authenticate:' "$unauth_api_headers"; then
  die "unauthenticated API carries WWW-Authenticate"
fi

# 2. 登录页与错误口令。
login_headers="$auth_tmp/login_headers"
login_body="$(curl -s -D "$login_headers" http://127.0.0.1:3082/login)"
grep -qi '^content-security-policy:.*default-src' "$login_headers" || die "login page lacks a Content-Security-Policy"
grep -qi '^cache-control:.*no-store' "$login_headers" || die "login page is cacheable"
for field in 'name="username"' 'name="password"' 'name="remember"'; do
  case "$login_body" in *"$field"*) ;; *) die "login page is missing $field" ;; esac
done
case "$login_body" in *token=*) die "login page leaked the launch token" ;; esac
wrong_headers="$auth_tmp/wrong_headers"
wrong_code="$(curl -s -o /dev/null -D "$wrong_headers" -w '%{http_code}' -X POST \
  -d 'username=smoke&password=wrong-password' http://127.0.0.1:3082/login)"
[ "$wrong_code" = "200" ] || die "wrong password returned $wrong_code, expected the form back (200)"
if grep -qi '^set-cookie:' "$wrong_headers"; then
  die "a failed login set a session cookie"
fi
# 跨站表单不能替用户登录(login CSRF): Sec-Fetch-Site: cross-site 的 POST 被拒。
csrf_headers="$auth_tmp/csrf_headers"
csrf_code="$(curl -s -o /dev/null -D "$csrf_headers" -w '%{http_code}' -X POST \
  -H 'Sec-Fetch-Site: cross-site' \
  -d 'username=smoke&password=smoke-pass' http://127.0.0.1:3082/login)"
[ "$csrf_code" = "403" ] || die "cross-site login POST returned $csrf_code, expected 403"
if grep -qi '^set-cookie:' "$csrf_headers"; then
  die "a cross-site login POST set a session cookie"
fi

# 3. 正确口令: 会话 cookie 的属性、"保持登录"、站内回跳。
login_ok_headers="$auth_tmp/login_ok_headers"
login_ok="$(curl -s -o /dev/null -D "$login_ok_headers" -w '%{http_code}' -X POST \
  -d 'username=smoke&password=smoke-pass&remember=1' 'http://127.0.0.1:3082/login?next=%2Fsession%2Fabc' \
  -c "$auth_cookie_jar")"
[ "$login_ok" = "303" ] || die "correct password returned $login_ok, expected 303"
login_ok_location="$(grep -i '^location:' "$login_ok_headers" | tr -d '\r' | sed 's/^[Ll]ocation:[[:space:]]*//')"
[ "$login_ok_location" = "/session/abc" ] || die "login redirected to '$login_ok_location', expected /session/abc"
session_cookie="$(grep -i '^set-cookie:' "$login_ok_headers" | tr -d '\r' | sed 's/^[Ss]et-[Cc]ookie:[[:space:]]*//')"
for attribute in 'HttpOnly' 'SameSite=Lax' 'Path=/' 'Max-Age=2592000'; do
  case "$session_cookie" in *"$attribute"*) ;; *) die "session cookie lacks $attribute: $session_cookie" ;; esac
done
session_only_headers="$auth_tmp/session_only_headers"
curl -s -o /dev/null -D "$session_only_headers" -X POST \
  -d 'username=smoke&password=smoke-pass' 'http://127.0.0.1:3082/login?next=%2F%2Fevil.test'
session_only_cookie="$(grep -i '^set-cookie:' "$session_only_headers" | tr -d '\r' | sed 's/^[Ss]et-[Cc]ookie:[[:space:]]*//')"
case "$session_only_cookie" in *Max-Age*) die "an unchecked remember box must not persist the cookie" ;; esac
offsite_location="$(grep -i '^location:' "$session_only_headers" | tr -d '\r' | sed 's/^[Ll]ocation:[[:space:]]*//')"
[ "$offsite_location" = "/" ] || die "an off-site next redirected to '$offsite_location', expected /"

# 4. 带会话 cookie 的浏览器流程: Caddy 302 到 token, dsh 303 Set-Cookie, 再 200。
auth_open="$(curl -sS -L -b "$auth_cookie_jar" -c "$auth_cookie_jar" \
  -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/)"
[ "$auth_open" = "200" ] || die "session-cookie browser flow returned $auth_open, expected 200"
auth_exchange="$(curl -sS -o /dev/null -w '%{http_code}' -b "$auth_cookie_jar" -c "$auth_cookie_jar" \
  "http://127.0.0.1:3082/?token=$auth_token")"
[ "$auth_exchange" = "303" ] || die "session-cookie token exchange returned $auth_exchange, expected 303"
auth_root="$(curl -sS -b "$auth_cookie_jar" -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/)"
[ "$auth_root" = "200" ] || die "session-cookie root returned $auth_root, expected 200"
auth_api="$(curl -sS -b "$auth_cookie_jar" -o /dev/null -w '%{http_code}' -X POST \
  http://127.0.0.1:3082/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$auth_api" = "200" ] || die "session-cookie API returned $auth_api, expected 200"

# curl -u 兼容: 不带会话 cookie, 只带 Authorization: Basic 也必须走通。
# 用独立的 cookie jar: dsh 的会话 cookie 绑定 authority, 混用会让下面的
# dsh.test 流程带着 127.0.0.1:3082 的 cookie 去请求另一个 authority。
basic_open="$(curl -sS -L -u smoke:smoke-pass -c "$basic_jar" -b "$basic_jar" \
  -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/)"
[ "$basic_open" = "200" ] || die "curl -u browser flow returned $basic_open, expected 200"
basic_wrong="$(curl -sS -u smoke:wrong-password -o /dev/null -w '%{http_code}' -X POST \
  http://127.0.0.1:3082/api/settings/describe -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$basic_wrong" = "401" ] || die "curl -u with a wrong password returned $basic_wrong, expected 401"

# 显式信任的 Host dsh.test: 登录与 API 都必须 200(同时覆盖 Caddy 允许列表和
# dsh --trusted-host 两侧一致)。
auth_dsh_open="$(curl -sS -L -u smoke:smoke-pass -H 'Host: dsh.test' \
  -c "$auth_dsh_jar" -b "$auth_dsh_jar" -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/)"
[ "$auth_dsh_open" = "200" ] || die "trusted Host dsh.test login returned $auth_dsh_open, expected 200"
auth_dsh_api="$(curl -sS -u smoke:smoke-pass -H 'Host: dsh.test' -b "$auth_dsh_jar" \
  -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:3082/api/settings/describe \
  -H 'content-type: application/json' \
  --data '{"type":"client-request","rpcId":"1","method":"settings/describe","payload":{"args":{}}}')"
[ "$auth_dsh_api" = "200" ] || die "trusted Host dsh.test API returned $auth_dsh_api, expected 200"
auth_evil="$(curl -sS -u smoke:smoke-pass -o /dev/null -w '%{http_code}' -H 'Host: evil.test' http://127.0.0.1:3082/)"
[ "$auth_evil" = "403" ] || die "untrusted Host on the access-control proxy returned $auth_evil, expected 403"
auth_evil_login="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: evil.test' http://127.0.0.1:3082/login)"
[ "$auth_evil_login" = "403" ] || die "untrusted Host reached the login page ($auth_evil_login), expected 403"

# Caddyfile 走 forward_auth; 不含 basicauth、bcrypt 哈希, 也不含明文口令(凭据只在
# 环境变量里, 由 dsh-web 传给鉴权服务)。grep -F 配 "\$2a\$" 在 sh 里是字面的
# `$2a$`, 避免把 $ 当成行尾锚点(正则写法 `$2[aby]$` 永远匹配不到 bcrypt 字段)。
"$DOCKER" exec "$auth_cid" sh -c '
  f=/tmp/dsh-caddy/Caddyfile
  grep -q forward_auth "$f" && ! grep -q basicauth "$f" &&
  ! grep -qF "\$2a\$" "$f" && ! grep -qF "\$2b\$" "$f" && ! grep -qF "\$2y\$" "$f" &&
  ! grep -qF "smoke-pass" "$f"
' || die "the access-control Caddyfile does not use forward_auth, or still carries basicauth/bcrypt/the password"
# Caddy 只补 X-Forwarded-Proto(外层 TLS 终结时用它决定 cookie 的 Secure)和
# 两个主反代的 header_up -Accept-Encoding(压缩统一由 Caddy 做); 不改写
# Host/Cookie —— 那会破坏 Host 围栏与 dsh 自己的会话。
"$DOCKER" exec "$auth_cid" sh -c '
  f=/tmp/dsh-caddy/Caddyfile
  [ "$(grep -c header_up "$f")" = "4" ] &&
  [ "$(grep "header_up " "$f" | grep -vE "header_up[[:space:]]+(X-Forwarded-Proto|-Accept-Encoding)([[:space:]]|$)" | wc -l)" = "0" ]
' || die "the access-control Caddyfile rewrites Host/Cookie, or has unexpected header_up lines"

# 5. WebSocket: 浏览器不保证给升级请求带代理凭据, 所以 Caddy 对 WS 路径不做代理
# 鉴权; dsh 的 SameSite=Strict cookie 仍是唯一凭据。
ws() { curl -sS --http1.1 -i --max-time 3 -o /tmp/dsh-smoke-ws.out \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
  -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
  "$@" http://127.0.0.1:3082/api/remote.mux >/dev/null 2>&1 || true; head -1 /tmp/dsh-smoke-ws.out; }  # ok: probe-asserted-below
ws_ok="$(ws -H 'Host: dsh.test' -b "$auth_dsh_jar")"
case "$ws_ok" in *'101 Switching Protocols'*) ;; *) die "cookie-only WebSocket handshake returned: $ws_ok" ;; esac
ws_denied="$(ws -H 'Host: dsh.test')"
case "$ws_denied" in *'401 Unauthorized'*) ;; *) die "WebSocket without cookie returned: $ws_denied" ;; esac
rm -f /tmp/dsh-smoke-ws.out

# 5b. 外层 TLS 终结: 转发 X-Forwarded-Proto: https 时会话 cookie 必须带 Secure。
xfp_headers="$auth_tmp/xfp_headers"
xfp_code="$(curl -s -o /dev/null -D "$xfp_headers" -w '%{http_code}' -X POST \
  -H 'X-Forwarded-Proto: https' -d 'username=smoke&password=smoke-pass' http://127.0.0.1:3082/login)"
[ "$xfp_code" = "303" ] || die "https-forwarded login returned $xfp_code, expected 303"
grep -qi '^set-cookie:.*; Secure' "$xfp_headers" \
  || die "a login behind X-Forwarded-Proto: https did not mark the cookie Secure"

# 5c. 登出: 只接受 POST(跨站链接/图片不能登出), 清掉 cookie 后重新要求登录。
logout_get="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/logout)"
[ "$logout_get" = "405" ] || die "GET /logout returned $logout_get, expected 405"
logout_headers="$auth_tmp/logout_headers"
logout_code="$(curl -s -o /dev/null -D "$logout_headers" -b "$auth_cookie_jar" -c "$auth_cookie_jar" \
  -X POST -w '%{http_code}' http://127.0.0.1:3082/logout)"
[ "$logout_code" = "303" ] || die "POST /logout returned $logout_code, expected 303"
grep -qi '^set-cookie:.*Max-Age=0' "$logout_headers" || die "logout did not clear the session cookie"
after_logout="$(curl -s -o /dev/null -w '%{http_code}' -b "$auth_cookie_jar" -H 'Accept: text/html' http://127.0.0.1:3082/)"
[ "$after_logout" = "302" ] || die "after logout the browser was not redirected to /login ($after_logout)"
# 没带代理会话 cookie 的 POST /logout 什么也不清: 跨站表单被 SameSite=Lax 扣下
# cookie 后, 不能靠响应里的 Set-Cookie 替浏览器登出。
nocookie_logout_headers="$auth_tmp/nocookie_logout_headers"
nocookie_logout="$(curl -s -o /dev/null -D "$nocookie_logout_headers" -w '%{http_code}' \
  -X POST http://127.0.0.1:3082/logout)"
[ "$nocookie_logout" = "303" ] || die "cookie-less POST /logout returned $nocookie_logout, expected 303"
if grep -qi '^set-cookie:' "$nocookie_logout_headers"; then
  die "cookie-less POST /logout cleared a cookie it was not given"
fi

# 6a. 先用一个独立会话登录: 下面的 fail-closed 组要验证"重启后旧会话仍有效",
#      而 5c 的登出已经清掉了 auth_cookie_jar, 不能拿它当证据。
persist_jar="$auth_tmp/persist.jar"
persist_login="$(curl -s -o /dev/null -w '%{http_code}' -c "$persist_jar" -X POST \
  -d 'username=smoke&password=smoke-pass' http://127.0.0.1:3082/login)"
[ "$persist_login" = "303" ] || die "could not sign in before the fail-closed check ($persist_login)"

# 6b. fail-closed: 鉴权服务挂掉时 Caddy 必须 502(不能放行), supervisor 随后拉起它。
#    pkill 匹配进程命令行里的 proxy-auth.mts; `[.]` 让模式文本本身不被匹配到
#    (既不会杀掉执行它的 sh, 也不会杀掉外层 smoke 的 bash)。
fail_closed="$("$DOCKER" exec "$auth_cid" sh -c 'pkill -f "proxy-auth[.]mts"; sleep 0.2; for i in 1 2 3 4 5; do curl -s --noproxy "*" -o /dev/null -w "%{http_code}" http://127.0.0.1:3081/login; echo; done' 2>/dev/null | grep -c '^502$' || true)"  # ok: probe-asserted-below
[ "$fail_closed" -ge 1 ] || die "requests did not fail closed (502) while the proxy auth service was down"
login_back=""
for _ in $(seq 1 20); do
  login_back="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3082/login 2>/dev/null || true)"  # ok: probe-asserted-below
  [ "$login_back" = "200" ] && break
  sleep 1
done
[ "$login_back" = "200" ] || die "the login page did not come back after the proxy auth service was killed (last: ${login_back:-none})"
# 先捕获再匹配: `docker logs | grep -q` 在 pipefail 下会被 SIGPIPE 变成 141。
auth_log="$("$DOCKER" logs "$auth_cid" 2>&1 || true)"  # ok: log-dump
case "$auth_log" in
  *'proxy auth exited; restarting'*) ;;
  *) die "the supervisor did not log a proxy auth restart" ;;
esac

# 6c. 会话密钥落盘在 $DSH_HOME: 鉴权服务重启后旧会话仍然有效。有效的代理会话
#     让浏览器导航走到 dsh 自己的 token 交换(302 到 /?token=...), 会话失效时
#     则是 302 到 /login?next=..., 所以断言 Location, 而不是状态码。
session_after="$("$DOCKER" exec "$auth_cid" sh -c 'stat -c %a /tmp/dsh-smoke-auth-home/container-proxy-auth/secret')"
[ "$session_after" = "600" ] || die "the proxy auth secret is not 0600 (got $session_after)"
persist_location="$(curl -sS -b "$persist_jar" -H 'Accept: text/html' -o /dev/null -D - \
  http://127.0.0.1:3082/ | tr -d '\r' | sed -n 's/^[Ll]ocation:[[:space:]]*//p')"
case "$persist_location" in
  *token=*) ;;
  *) die "the proxy session did not survive the auth restart (Location: '${persist_location:-none}')" ;;
esac

# 6b. HEALTHCHECK 必须跟着鉴权服务走: SIGSTOP 让它不应答但不退出(supervisor 不会
#     重启它), 探针要失败; SIGCONT 后必须恢复健康。
"$DOCKER" exec "$auth_cid" pkill -STOP -f 'proxy-auth[.]mts' \
  || die "could not stop the proxy auth service"
if "$DOCKER" exec "$auth_cid" /usr/local/bin/healthcheck >/dev/null 2>&1; then
  "$DOCKER" exec "$auth_cid" pkill -CONT -f 'proxy-auth[.]mts' >/dev/null 2>&1 || true  # ok: cleanup
  die "healthcheck passed while the proxy auth service was stopped"
fi
"$DOCKER" exec "$auth_cid" pkill -CONT -f 'proxy-auth[.]mts' \
  || die "could not resume the proxy auth service"
health_after=""
for _ in $(seq 1 10); do
  if "$DOCKER" exec "$auth_cid" /usr/local/bin/healthcheck >/dev/null 2>&1; then health_after=ok; break; fi
  sleep 1
done
[ "$health_after" = "ok" ] || die "healthcheck stayed unhealthy after the proxy auth service resumed"

# 只设置访问控制一半变量时必须 fail closed, 不能静默裸奔。
if timeout 30 "$DOCKER" run --rm --name dsh-smoke-partial-auth \
    -e DSH_HOME=/tmp/dsh-smoke-partial-home \
    -e DSH_PROXY_USER=smoke \
    "$image" >/tmp/dsh-partial-auth.log 2>&1; then
  echo "container with only DSH_PROXY_USER set unexpectedly started" >&2
  cat /tmp/dsh-partial-auth.log >&2 || true  # ok: probe-asserted-below
  exit 1
fi
grep -F 'must be set together' /tmp/dsh-partial-auth.log >/dev/null \
  || die "partial-auth container failed without the expected message"

section "proxy.env"
# 出站代理环境变量回归: network-proxy 文档会要求 HTTP(S)_PROXY; 容器内部探针
# 必须 --noproxy 直连回环, 否则 wait_for_dsh_port/健康检查会走代理并失败。
proxy_cid="$("$DOCKER" run -d --rm --name dsh-smoke-proxy -p 127.0.0.1:3083:3081 \
  -e DSH_HOME=/tmp/dsh-smoke-proxy-home \
  -e HTTP_PROXY=http://127.0.0.1:9 \
  -e HTTPS_PROXY=http://127.0.0.1:9 \
  -e ALL_PROXY=http://127.0.0.1:9 \
  -e NODE_USE_ENV_PROXY=1 \
  "$image")"
proxy_ready=0
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3083/ 2>/dev/null || true)"  # ok: probe-asserted-below
  if [ "$code" = "302" ] || [ "$code" = "401" ]; then proxy_ready=1; break; fi
  running "$proxy_cid" || { "$DOCKER" logs --tail 40 "$proxy_cid" >&2 || true; die "proxy-env container exited during startup"; }  # ok: log-dump
  sleep 1
done
[ "$proxy_ready" = 1 ] || { "$DOCKER" logs --tail 40 "$proxy_cid" >&2 || true; die "proxy-env container did not become reachable (internal probes went through HTTP_PROXY?)"; }  # ok: log-dump
proxy_health=""
for _ in $(seq 1 40); do
  proxy_health="$("$DOCKER" inspect -f '{{.State.Health.Status}}' "$proxy_cid" 2>/dev/null || true)"  # ok: probe-asserted-below
  [ "$proxy_health" = "healthy" ] && break
  sleep 2
done
[ "$proxy_health" = "healthy" ] || { "$DOCKER" logs --tail 40 "$proxy_cid" >&2 || true; die "proxy-env container health is '$proxy_health', expected healthy"; }  # ok: log-dump
"$DOCKER" rm -f "$proxy_cid" >/dev/null 2>&1 || true  # ok: cleanup
proxy_cid=""

section "restart.container"
# issue #12 回归(同容器重启路径): 旧实现把"cookie 文件被写了一次"当成就绪
# 信号, 复用旧 cookie 时插件不写盘, dsh-web 空等 120s 后 exit 1。新实现每次
# dsh 重启都删掉旧 token 并等新 token; 这里真等过 120s 窗口, 确认容器仍在运行、
# 旧浏览器 cookie 仍有效、代理可用。
"$DOCKER" restart "$cid" >/dev/null || die "docker restart failed"
restart_root=""
for _ in $(seq 1 60); do
  restart_root="$(curl -s -o /dev/null -w '%{http_code}' -b "$cookie_jar" http://127.0.0.1:3081/ || true)"  # ok: probe-asserted-below
  [ "$restart_root" = "200" ] && break
  running "$cid" || { "$DOCKER" logs --tail 40 "$cid" >&2 || true; die "container exited while coming back from docker restart"; }  # ok: log-dump
  sleep 1
done
[ "$restart_root" = "200" ] \
  || die "browser session after docker restart returned $restart_root, expected 200"
sleep 130
running "$cid" \
  || { "$DOCKER" logs --tail 40 "$cid" >&2 || true; die "container exited within 130s of docker restart (issue #12 regression)"; }  # ok: log-dump
restart_root_late="$(curl -s -o /dev/null -w '%{http_code}' -b "$cookie_jar" http://127.0.0.1:3081/ || true)"  # ok: probe-asserted-below
[ "$restart_root_late" = "200" ] \
  || die "browser session 130s after docker restart returned $restart_root_late, expected 200"

record "$CURRENT_CHECK" pass "$(( $(date +%s%3N) - CHECK_START ))" ""
CHECK_OPEN=0
write_diagnostics pass ""
printf 'SMOKE-OK image=%s platform=%s dsh=%s tag=%s\n' "$image" "$image_platform" "$dsh_version" "$expect_tag"
echo "=== [smoke] PASS: all checks passed for $image"
