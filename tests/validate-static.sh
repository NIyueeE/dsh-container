#!/usr/bin/env bash
# 静态门禁(单一来源): ci.yml 的 light job(以及 publish.yml 复用的同一条)、
# 本地 `just lint` 都跑这一套。轻门只做静态检查(含 TypeScript 类型检查与鉴权
# 服务的单元测试), 永不构建镜像; 首次运行需要 npm registry 装检查用工具链。
#
# 用法:
#   tests/validate-static.sh                 # 完整(CI; 需要 docker + sudo/systemd)
#   tests/validate-static.sh --no-runtime    # 跳过 compose/quadlet(本地 just lint)
#
# 重门(构建 + smoke)不在本脚本里: 它是 smoke.yml 调用的 tests/smoke.sh,
# 因为静态检查不能代替行为验证。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

run_runtime=1
if [ "${1:-}" = "--no-runtime" ]; then
  run_runtime=0
  shift
fi
if [ "$#" -ne 0 ]; then
  echo "usage: tests/validate-static.sh [--no-runtime]" >&2
  exit 64
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "validate-static: shellcheck is required (Debian/Ubuntu: apt install shellcheck)" >&2
  exit 1
fi

echo "== shell syntax and lint"
bash -n container/*.sh tests/*.sh
shellcheck --severity=warning container/*.sh tests/*.sh

echo "== container-adapt plugin contract and JS syntax"
node tests/plugin-unit.mjs
node --check container/plugin/index.js
node --check container/plugin/lib/client.js
echo "== proxy auth strict type-check and unit test"
# 代理鉴权服务是 TypeScript(strict 加一组额外开关, 见 tsconfig.json)。检查用工具链
# 不在镜像里: 按精确版本装进缓存目录、装一次后复用, 版本号进目录名 —— 否则改了版本
# 也不会重装, 会静默跑旧 tsc。
#   1. tsc --noEmit: 纯类型检查;
#   2. 同一份源码 emit 到临时目录再跑单元测试 —— 不依赖 runner 的 Node 能否直接跑 .ts。
TSC_VERSION=7.0.2
TYPES_NODE_VERSION=24.19.5
tsc_prefix="${XDG_CACHE_HOME:-$HOME/.cache}/dsh-container-ts-$TSC_VERSION-node$TYPES_NODE_VERSION"
if [ ! -x "$tsc_prefix/node_modules/.bin/tsc" ]; then
  command -v npm >/dev/null 2>&1 || { echo "validate-static: npm is required to provision typescript@$TSC_VERSION" >&2; exit 1; }
  npm install --prefix "$tsc_prefix" --no-fund --no-audit --ignore-scripts --save-exact \
    "typescript@$TSC_VERSION" "@types/node@$TYPES_NODE_VERSION" >/dev/null \
    || { echo "validate-static: cannot provision typescript@$TSC_VERSION and @types/node@$TYPES_NODE_VERSION" >&2; exit 1; }
fi
tsc="$tsc_prefix/node_modules/.bin/tsc"
"$tsc" --noEmit -p tsconfig.json --typeRoots "$tsc_prefix/node_modules/@types"
emit_dir="$(mktemp -d)"
trap 'rm -rf "$emit_dir"' EXIT
"$tsc" -p tsconfig.json --noEmit false --outDir "$emit_dir" --typeRoots "$tsc_prefix/node_modules/@types"
node "$emit_dir/tests/proxy-auth-unit.mjs"
node --check tests/newest-tag.mjs tests/semver.mjs tests/newest-upstream.mjs tests/compare-tags.mjs
# semver 稳定版必须高于同核心预发布版; 预发布版在没有稳定版时才是最新。
[ "$(NEW_TAG=dsh-v0.2.1 EXISTING=$'dsh-v0.2.1\ndsh-v0.2.1-rc.2' node tests/newest-tag.mjs)" = "true" ] \
  || { echo "newest-tag: stable tag was not treated as newest" >&2; exit 1; }
[ "$(NEW_TAG=dsh-v0.2.1-rc.2 EXISTING=$'dsh-v0.2.1\ndsh-v0.2.1-rc.2' node tests/newest-tag.mjs)" = "false" ] \
  || { echo "newest-tag: prerelease tag outranked its stable tag" >&2; exit 1; }
# Containerfile 的 latest 默认值走同一条排序: 稳定版优先于同核心预发布版。
[ "$(printf 'dsh-v0.2.1-rc.2\ndsh-v0.2.1-alpha.1\ndsh-v0.2.1\n' | node tests/newest-upstream.mjs)" = "dsh-v0.2.1" ] \
  || { echo "newest-upstream: stable tag was not treated as newest" >&2; exit 1; }
[ "$(printf 'dsh-v0.2.1-rc.2\ndsh-v0.2.1-alpha.1\n' | node tests/newest-upstream.mjs)" = "dsh-v0.2.1-rc.2" ] \
  || { echo "newest-upstream: prerelease was not treated as newest without a stable tag" >&2; exit 1; }
[ "$(printf 'not-a-tag\nv0.2.1\n' | node tests/newest-upstream.mjs)" = "" ] \
  || { echo "newest-upstream: invalid tags were not rejected" >&2; exit 1; }
[ "$(NEW_TAG=dsh-v0.2.1-rc.2 EXISTING=$'dsh-v0.2.0\ndsh-v0.2.1-rc.2' node tests/newest-tag.mjs)" = "true" ] \
  || { echo "newest-tag: standalone prerelease was not newest" >&2; exit 1; }
# STRICT: 已存在的同名 tag 不算"更新"(发布守卫用它拒绝重发)。
[ "$(STRICT=1 NEW_TAG=dsh-v0.2.1 EXISTING=dsh-v0.2.1 node tests/newest-tag.mjs)" = "false" ] \
  || { echo "newest-tag: STRICT accepted an existing tag" >&2; exit 1; }
# backfill 的 latest 判定: 本仓库还没有这个 tag 时, 只要已有更新的 tag 就绝不能
# 抢 :latest; 反过来, 补一个确实最新的缺失 tag 时才允许移动。
[ "$(NEW_TAG=dsh-v0.4.0-rc.2 EXISTING=$'dsh-v0.4.1-alpha.1\ndsh-v0.4.0-rc.1' node tests/newest-tag.mjs)" = "false" ] \
  || { echo "newest-tag: an older backfill tag would move latest" >&2; exit 1; }
[ "$(NEW_TAG=dsh-v0.4.2 EXISTING=dsh-v0.4.1-alpha.1 node tests/newest-tag.mjs)" = "true" ] \
  || { echo "newest-tag: a genuinely newest backfill tag was not recognized" >&2; exit 1; }
# compare-tags: 上游更新的预发布 tag 必须被识别, 同一窗口内被跳过的中间 tag
# 也要列出来(否则 dsh-v0.4.0-rc.2 这种漏发不会被发现)。
[ "$(UPSTREAM_TAGS=$'dsh-v0.2.2-alpha.1\ndsh-v0.2.1' SELF_TAGS=dsh-v0.2.1-rc.3 node tests/compare-tags.mjs)" = '{"upstream":"dsh-v0.2.2-alpha.1","self":"dsh-v0.2.1-rc.3","upNewer":true,"pending":["dsh-v0.2.1","dsh-v0.2.2-alpha.1"],"skipped":["dsh-v0.2.1"],"missing":["dsh-v0.2.1","dsh-v0.2.2-alpha.1"]}' ] \
  || { echo "compare-tags: newer upstream tag / skipped tag not detected" >&2; exit 1; }
[ "$(UPSTREAM_TAGS=$'dsh-v0.4.0-rc.1\ndsh-v0.4.0-rc.2\ndsh-v0.4.1-alpha.1' SELF_TAGS=dsh-v0.4.0-rc.1 node tests/compare-tags.mjs)" = '{"upstream":"dsh-v0.4.1-alpha.1","self":"dsh-v0.4.0-rc.1","upNewer":true,"pending":["dsh-v0.4.0-rc.2","dsh-v0.4.1-alpha.1"],"skipped":["dsh-v0.4.0-rc.2"],"missing":["dsh-v0.4.0-rc.2","dsh-v0.4.1-alpha.1"]}' ] \
  || { echo "compare-tags: missed intermediate tag was not reported" >&2; exit 1; }
[ "$(UPSTREAM_TAGS=$'dsh-v0.4.0-rc.2\ndsh-v0.4.1-alpha.1' SELF_TAGS=$'dsh-v0.4.0-rc.2\ndsh-v0.4.1-alpha.1' node tests/compare-tags.mjs)" = '{"upstream":"dsh-v0.4.1-alpha.1","self":"dsh-v0.4.1-alpha.1","upNewer":false,"pending":[],"skipped":[],"missing":[]}' ] \
  || { echo "compare-tags: up-to-date tags were not reported as equal" >&2; exit 1; }
# 最新版已发布、但上一窗口跳过的中间 tag 仍未镜像: 必须还在 missing 里,
# 否则 tracker issue 一关就再也没人提醒(rc.2 就是这样被漏掉的)。
[ "$(UPSTREAM_TAGS=$'dsh-v0.4.0-alpha.3\ndsh-v0.4.0-rc.1\ndsh-v0.4.0-rc.2\ndsh-v0.4.1-alpha.1' SELF_TAGS=$'dsh-v0.4.0-alpha.1\ndsh-v0.4.0-alpha.2\ndsh-v0.4.0-rc.1\ndsh-v0.4.1-alpha.1' node tests/compare-tags.mjs)" = '{"upstream":"dsh-v0.4.1-alpha.1","self":"dsh-v0.4.1-alpha.1","upNewer":false,"pending":[],"skipped":[],"missing":["dsh-v0.4.0-rc.2"]}' ] \
  || { echo "compare-tags: already-skipped rc.2 was not kept in the missing window" >&2; exit 1; }

echo "== documentation"
python3 tests/validate-docs.py links
python3 tests/validate-docs.py parity

echo "== removed auto-update remnants"
# 排除本脚本和 workflow 自身: 它们包含下面这些模式字符串。
if grep -RIn --exclude-dir=.git --exclude='validate-static.sh' --exclude='*.yml' \
     -E 'DSH_AUTO_UPDATE|dsh-update|update-dsh|DSH_VERSION|@deepseek-ai/dsh@' .; then
  echo "found references to removed dsh auto-update / npm install" >&2
  exit 1
fi
if grep -rnE 'DSH_AUTO_UPDATE[ =:]|dsh-update\.sh|update-dsh[ :]|DSH_VERSION[ =:]' .github/workflows/; then
  echo "workflow still references removed dsh auto-update / npm install" >&2
  exit 1
fi

echo "== GHCR cleanup guard"
# 多架构镜像的平台子 manifest 和 attestation 在 GHCR 里就是 untagged version,
# 用 actions/delete-package-versions 的 delete-only-untagged-versions 清它们,
# 只会留下空壳 index, 所有 tag 的 pull 全部 404 (2026-11-23 的事故)。
if grep -rnE '^[[:space:]]*delete-only-untagged-versions[[:space:]]*:' .github/workflows/; then
  echo "workflow prunes untagged GHCR versions, which breaks multi-arch indexes" >&2
  exit 1
fi

echo "== smoke.sh fail-closed audit"
# smoke 里允许 `|| true` 只用于 trap/日志/探针, 且必须标注原因(见文件头的约定);
# 未标注的宽容写法会让"失败被吞掉"悄悄回归。
if grep -nE '\|\| true' tests/smoke.sh | grep -v '# ok:'; then
  echo "tests/smoke.sh: every '|| true' needs a '# ok: <reason>' annotation" >&2
  exit 1
fi

if [ "$run_runtime" = 1 ]; then
  echo "== compose example"
  docker compose -f examples/compose.yaml config --quiet

  echo "== quadlet example"
  sudo mkdir -p /etc/containers/systemd
  sudo cp examples/dsh.container /etc/containers/systemd/
  sudo systemctl daemon-reload
  systemctl cat dsh.service >/dev/null
else
  echo "== compose/quadlet checks skipped (--no-runtime)"
fi

echo "validate-static: PASS"
