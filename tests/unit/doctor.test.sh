#!/usr/bin/env bash
# cb-doctor.sh：判级、退出码、JSON 形状、Ed25519 识别
. "$(dirname "$0")/../helper.sh"
setup
DOC="$ROOT/scripts/cb-doctor.sh"
export COINBASE_PORTFOLIO_ID="11111111-1111-1111-1111-111111111111"
# 测试必须能离线跑：不依赖 api.coinbase.com 的真实响应
export CB_DOCTOR_SKIP_NET=1

mkkey() {  # mkkey <path> <ec|ed25519>
  # PEM 的 BEGIN/END 标记拆开拼，避免仓库里出现完整私钥标记串
  # （secret-scan 会对完整标记报警，拆开后扫描仍然有效）
  local b='-----BEGIN EC PRIVATE' e='-----END EC PRIVATE'
  if [ "$2" = ec ]; then
    printf '{"name":"organizations/o/apiKeys/k","privateKey":"%s KEY-----\\nMHcCAQEE\\n%s KEY-----\\n"}' "$b" "$e" > "$1"
  else
    node -e 'const c=require("crypto");const s=Buffer.concat([c.randomBytes(32),c.randomBytes(32)]);console.log(JSON.stringify({id:"k",privateKey:s.toString("base64")}))' > "$1"
  fi
  chmod 600 "$1"
}

echo "离线开关：出网检查应记为 skip 而不是 fail"
out=$(COINBASE_KEY_FILE="$TESTDIR/ec.json" NODE_OPTIONS=--dns-result-order=ipv4first bash "$DOC" 2>&1)
assert_contains "$out" "已跳过出网检查" "CB_DOCTOR_SKIP_NET=1 时跳过出网检查"
if printf '%s' "$out" | grep -q '✗ net.edge'; then bad "跳过时不应报失败"; else ok "跳过时不报失败"; fi

echo "ECDSA key：key.type 通过"
mkkey "$TESTDIR/ec.json" ec
out=$(COINBASE_KEY_FILE="$TESTDIR/ec.json" NODE_OPTIONS=--dns-result-order=ipv4first bash "$DOC" 2>&1)
assert_contains "$out" "ECDSA" "识别为 ECDSA"
assert_not_contains "$out" "必须换 ECDSA" "不该报 Ed25519 错误"

echo "通过数只统计通过的检查"
mkdir -p "$TESTDIR/node22" "$TESTDIR/empty-home"
printf '#!/bin/sh\necho v22.0.0\n' > "$TESTDIR/node22/node"
chmod +x "$TESTDIR/node22/node"
out=$(HOME="$TESTDIR/empty-home" PATH="$TESTDIR/node22:$PATH" COINBASE_KEY_FILE="$TESTDIR/ec.json" \
  NODE_OPTIONS=--dns-result-order=ipv4first bash "$DOC")
passed=$(printf '%s\n' "$out" | grep -c '^✓ ')
warned=$(printf '%s\n' "$out" | grep -c '^! ')
assert_contains "$out" "${passed} 项通过，${warned} 项警告" "警告和跳过都不计入通过数"

echo "Ed25519 key：必须明确判失败"
mkkey "$TESTDIR/ed.json" ed25519
out=$(COINBASE_KEY_FILE="$TESTDIR/ed.json" NODE_OPTIONS='' bash "$DOC" 2>&1); rc=$?
assert_contains "$out" "Ed25519" "识别为 Ed25519"
assert_contains "$out" "不支持" "说明不受支持"
assert_exit "$rc" "2" "有失败项时退出码 2"

echo "--json 是合法 JSON 且字段齐全"
COINBASE_KEY_FILE="$TESTDIR/ec.json" bash "$DOC" --json 2>/dev/null > "$TESTDIR/out.json"
assert_eq "$(python3 -c 'import json;d=json.load(open("'$TESTDIR/out.json'"));print("ok" if {"ok","failed","warned","checks"}<=set(d) else "missing")')" "ok" "顶层字段齐全"
assert_eq "$(python3 -c 'import json;d=json.load(open("'$TESTDIR/out.json'"));print(all({"check","status","message"}<=set(c) for c in d["checks"]))')" "True" "每条检查字段齐全"

echo "--json 保留跨行建议和路径中的制表符"
missing_key="$TESTDIR/"$'missing\tkey\nfile'
COINBASE_KEY_FILE="$missing_key" NODE_OPTIONS='' bash "$DOC" --json > "$TESTDIR/multiline.json"
assert_exit "$?" 2 "缺少 key 时 JSON 模式仍返回失败"
if python3 - "$TESTDIR/multiline.json" "$missing_key" <<'PYTHON'
import json, sys
with open(sys.argv[1]) as stream:
    checks = json.load(stream)["checks"]
by_id = {row["check"]: row for row in checks}
assert all(row["status"] in {"ok", "warn", "fail", "skip"} for row in checks)
assert by_id["key.file"]["message"] == "找不到 key 文件：" + sys.argv[2]
assert "\n" in by_id["node.ipv4"]["hint"] and "修法：" in by_id["node.ipv4"]["hint"]
PYTHON
then
  ok "每个检查只占一条记录，字段内的换行和制表符原样保留"
else
  bad "JSON 字段内容或记录边界错误"
fi

echo "--quiet 不打印通过的项"
out=$(COINBASE_KEY_FILE="$TESTDIR/ed.json" bash "$DOC" --quiet 2>&1)
assert_not_contains "$out" "✓ env.node" "quiet 隐藏通过项"
assert_contains "$out" "Ed25519" "quiet 仍显示失败项"

echo "关键检查项必须存在"
out=$(COINBASE_KEY_FILE="$TESTDIR/ec.json" bash "$DOC" 2>&1)
for c in env.node cli.coinbase node.ipv4 net.edge key.type api.permissions; do
  assert_contains "$out" "$c" "包含检查 ${c}"
done

echo "风控两项：限额没设要说出来，守卫没装要说出来"
out=$(COINBASE_KEY_FILE="$TESTDIR/ec.json" bash "$DOC" 2>&1)
assert_contains "$out" "risk.limits" "包含 risk.limits 检查"
assert_contains "$out" "没有设置任何限额" "没设限额时明确告警（而不是显示绿灯）"
assert_contains "$out" "guard.off" "包含守卫检查"
assert_contains "$out" "没有守卫" "用的是桩 coinbase —— 应该报没有守卫"

echo "守卫在位时应该报 guard.on / guard.selfheal"
GHOME="$TESTDIR/gh"; mkdir -p "$GHOME/guardbin" "$GHOME/bin"
printf '#!/usr/bin/env bash\n# CB_GUARD_V1\necho guard\n' > "$GHOME/guardbin/coinbase"; chmod 755 "$GHOME/guardbin/coinbase"
printf '// proxy\n' > "$GHOME/guardbin/coinbase-mcp-proxy.mjs"
printf '#!/usr/bin/env bash\n' > "$GHOME/bin/coinbase-guard"; chmod 755 "$GHOME/bin/coinbase-guard"
out=$(HOME="$GHOME" PATH="$GHOME/guardbin:$PATH" COINBASE_KEY_FILE="$TESTDIR/ec.json" bash "$DOC" 2>&1)
assert_contains "$out" "guard.on" "守卫在位时报 guard.on"
assert_contains "$out" "守卫在位" "说清 orders create 与 mcp 都过闸门"
assert_contains "$out" "guard.selfheal" "自愈副本也在时报 guard.selfheal"

echo "守卫在但代理没了 —— 必须判失败（mcp 会 exit 78）"
rm -f "$GHOME/guardbin/coinbase-mcp-proxy.mjs"
out=$(HOME="$GHOME" PATH="$GHOME/guardbin:$PATH" COINBASE_KEY_FILE="$TESTDIR/ec.json" bash "$DOC" 2>&1); rc=$?
assert_contains "$out" "guard.proxy" "代理缺失时报 guard.proxy"
assert_exit "$rc" 2 "代理缺失属于失败项"

echo "skills：谎报没捆绑 vs 真的没装"
mkdir -p "$TESTDIR/home/.claude/skills/demo"
out=$(HOME="$TESTDIR/home" CB_DOCTOR_SKIP_NET=1 bash "$ROOT/scripts/cb-doctor.sh" 2>&1)
assert_contains "$out" "skills.claude" "报出 claude 侧 skill 数"
assert_contains "$out" "skills.bundled" "检查包内 skills 是否可见"

# 让桩谎报"没有捆绑 skills" —— 这必须是失败项，因为它意味着 CLI 找不到自己的资源
STUB_SKILLS="No bundled skills found." HOME="$TESTDIR/home" CB_DOCTOR_SKIP_NET=1 \
  bash "$ROOT/scripts/cb-doctor.sh" > "$TESTDIR/sk.txt" 2>&1
assert_contains "$(cat "$TESTDIR/sk.txt")" "skills.bundled" "谎报时仍然报这一项"
assert_contains "$(cat "$TESTDIR/sk.txt")" "import.meta.url" "解释根因"

echo "systemd：仅检查已安装服务，失败和停止均需告警"
cat > "$STUB_DIR/systemctl" <<'STUB'
#!/usr/bin/env bash
unit=${!#}
case "$unit" in
  tg-agent) state=${TG_STATE:-failed} ;;
  coinbase-stack) state=${STACK_STATE:-inactive} ;;
  *) exit 1 ;;
esac
case "$1" in
  show)
    if [ "$state" = missing ]; then
      printf 'LoadState=not-found\nActiveState=inactive\n'
    else
      printf 'LoadState=loaded\nActiveState=%s\n' "$state"
    fi ;;
  is-active)
    printf '%s\n' "$state"
    [ "$state" = active ] || exit 3 ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$STUB_DIR/systemctl"
out=$(bash "$DOC" --quiet)
assert_contains "$out" "tg-agent failed" "已安装的中继服务失败时发出告警"
assert_contains "$out" "coinbase-stack inactive" "已安装的自检服务停止时发出告警"
out=$(TG_STATE=active STACK_STATE=missing bash "$DOC")
assert_contains "$out" "tg-agent active" "运行中的中继服务通过"
assert_not_contains "$out" "relay.stack" "未安装的可选服务不告警"

finish
