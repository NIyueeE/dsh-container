#!/usr/bin/env bash
# 容器健康检查: dsh web(内部端口)与 Caddy 反代(3081)都必须返回预期的
# 未登录状态, 而不只是 TCP 可连接 —— 500/502 也代表栈不可用。
# dsh web 对无会话的根请求返回 401; 未启用访问控制时 Caddy 的登录重定向返回
# 302; 配置访问控制(DSH_PROXY_USER + DSH_PROXY_PASSWORD)时无凭据必须返回 401
# (不是 302, 否则说明 forward_auth 没挂在前面), 并且还要求代理鉴权服务在 unix
# socket 上回 200、Caddy 的 /login 登录页回 200(鉴权服务挂掉时经过 forward_auth
# 的路径全是 502; /api/remote.mux 与不在允许列表的 Host 分别由 dsh 自己与 403
# 处理)。
# --noproxy 保证容器里配置了 HTTP(S)_PROXY 时健康检查仍直连回环。
# 内部端口取 entrypoint 解析 --port 后写入 pid1 环境的 DSH_WEB_PORT(容器以
# USER dsh 运行, 与 pid1 同 uid, 可读 /proc/1/environ); 兜底 3080。
set -u

# pid1(entrypoint)的环境变量值, 取第一条。
pid1_env() {
  tr '\0' '\n' < /proc/1/environ 2>/dev/null | sed -n "s/^$1=//p" | head -n1
}

port="${DSH_WEB_PORT:-3080}"
env_port="$(pid1_env DSH_WEB_PORT)"
[ -n "$env_port" ] && port="$env_port"

# 是否启用访问控制: 与 dsh-web 的判据一致(两个变量都在才是启用)。
proxy_user="$(pid1_env DSH_PROXY_USER)"
proxy_password="$(pid1_env DSH_PROXY_PASSWORD)"
auth_enabled=0
if [ -n "$proxy_user" ] && [ -n "$proxy_password" ]; then
  auth_enabled=1
fi

# 只看 TCP 可连接会把 500/502 甚至错误服务误判为健康; 校验预期的鉴权状态码:
# 直连 dsh 根路径无 cookie 是 401; Caddy 无 cookie 是 302(登录重定向), 配置了
# 访问控制时则是 401(curl 不带 Accept: text/html, 所以不是 302 /login)。
direct_code="$(curl -sS --noproxy '*' --max-time 5 -o /dev/null -w '%{http_code}' \
  "http://127.0.0.1:${port}/" 2>/dev/null || true)"
if [ "$direct_code" != "401" ]; then
  echo "healthcheck: dsh on 127.0.0.1:${port} returned '${direct_code:-none}', expected 401" >&2
  exit 1
fi

proxy_code="$(curl -sS --noproxy '*' --max-time 5 -o /dev/null -w '%{http_code}' \
  "http://127.0.0.1:3081/" 2>/dev/null || true)"
if [ "$auth_enabled" = 1 ]; then
  expected_proxy=401
else
  expected_proxy=302
fi
if [ "$proxy_code" != "$expected_proxy" ]; then
  echo "healthcheck: Caddy on 127.0.0.1:3081 returned '${proxy_code:-none}', expected $expected_proxy (auth_enabled=$auth_enabled)" >&2
  exit 1
fi

# 启用访问控制时(与 supervisor 同一判据: 两个变量都在), 代理鉴权服务必须回 200。
# 并且 /login 必须由它渲染出 200 登录页 —— 只看 socket 的 /health 会漏掉 Caddy
# 没把 /login 路由给鉴权服务的情况; 只看状态码: 连接成功但回 404/500 也代表不可用。
if [ "$auth_enabled" = 1 ]; then
  auth_sock=/tmp/dsh-caddy/proxy-auth.sock
  auth_code="$(curl -sS --noproxy '*' --unix-socket "$auth_sock" --max-time 5 -o /dev/null \
    -w '%{http_code}' http://localhost/health 2>/dev/null || true)"
  if [ "$auth_code" != "200" ]; then
    echo "healthcheck: proxy auth on ${auth_sock} returned '${auth_code:-none}', expected 200" >&2
    exit 1
  fi
  login_code="$(curl -sS --noproxy '*' --max-time 5 -o /dev/null -w '%{http_code}' \
    "http://127.0.0.1:3081/login" 2>/dev/null || true)"
  if [ "$login_code" != "200" ]; then
    echo "healthcheck: Caddy /login returned '${login_code:-none}', expected 200" >&2
    exit 1
  fi
fi
