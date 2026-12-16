#!/bin/bash
# V1 Direct 端到端测试：在这台 Mac 上同时开两只「测试用」宠物（dtest-a / dtest-b），
# 走直连（回环地址）互相发消息、跑「测试」按钮。和正式版完全分开：
#   - 设置在 lulupet.dtest-a / lulupet.dtest-b 里，记录在 ~/Library/Application Support/LuluPet/dtest-*/
#   - 用单独的测试配对码，且直连不经过任何服务器
#
#   scripts/test_direct_pair.sh start         先开 B（dtest-b），再开 A（dtest-a）并自动「测试」+ 发一条消息
#   scripts/test_direct_pair.sh stop          关掉两只测试宠物
#   scripts/test_direct_pair.sh reset         关掉并清空测试用的设置与记录（正式版不受影响）
#   scripts/test_direct_pair.sh check         比较两只宠物的记录是否一致
#
# 默认用 .build/debug/LuluPet（先 swift build）；也可以用 LULU_BIN 指定别处的二进制。
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILES=(dtest-a dtest-b)
SUPPORT="$HOME/Library/Application Support/LuluPet"
CODE=PHKBN6B2AS88JF44K7388RDF
A_DEV=AF1347D8-D50A-4225-BD9F-0A9230E2F09C
B_DEV=0357D2C7-CF85-4931-AB68-53353B764CE6
BIN=${LULU_BIN:-.build/debug/LuluPet}
MSG=${LULU_DIRECT_MSG:-直连端到端}

stop() {
    for p in "${PROFILES[@]}"; do pkill -f -- "--profile $p" 2>/dev/null || true; done
}

# 只在设置不存在时写入（role、测试配对码、直连地址与端口、设备号）.
seed() {
    local profile=$1 role=$2 dev=$3 listen=$4 peer=$5
    if defaults read "lulupet.$profile" config >/dev/null 2>&1; then return 0; fi
    local hex
    hex=$(python3 -c 'import json,sys; print(json.dumps({"role":sys.argv[1],"pairCode":sys.argv[2],"databaseURL":"","server":"direct","directPeerHost":"127.0.0.1","directListenPort":int(sys.argv[3]),"directPeerPort":int(sys.argv[4])}).encode().hex())' "$role" "$CODE" "$listen" "$peer")
    defaults write "lulupet.$profile" config -data "$hex"
    defaults write "lulupet.$profile" deviceId "$dev"
    defaults write "lulupet.$profile" showInDock -bool false
}

launch() {  # profile, log, extra args...
    local profile=$1 log=$2; shift 2
    LULU_RESOURCES="$PWD/Resources" "$BIN" --profile "$profile" --offscreen --presence-fast "$@" > "$log" 2>&1 &
}

wait_for() {  # log, pattern, timeout seconds
    local log=$1 pattern=$2 limit=$3 i=0
    until grep -q "$pattern" "$log" 2>/dev/null; do
        i=$((i + 1)); [ "$i" -ge "$limit" ] && return 1
        /bin/sleep 1
    done
}

case "${1:-}" in
start)
    [ -x "$BIN" ] || { echo "找不到 $BIN，先 swift build（或用 LULU_BIN=... 指定）"; exit 1; }
    stop
    seed dtest-a lulu "$A_DEV" 12061 12062
    seed dtest-b lumei "$B_DEV" 12062 12061
    launch dtest-b "$SUPPORT/dtest-b.log"
    wait_for "$SUPPORT/dtest-b.log" "connection:" 30 || { echo "B 没起来，看 $SUPPORT/dtest-b.log"; exit 1; }
    /bin/sleep 1   # 等 listener 真正 ready
    launch dtest-a "$SUPPORT/dtest-a.log" --demo-test-direct 6 --auto-send "text:${MSG}@9"
    echo "已开两只直连测试宠物（dtest-a / dtest-b）。"
    if wait_for "$SUPPORT/dtest-a.log" "demo: 测试" 30; then
        grep "demo: 测试" "$SUPPORT/dtest-a.log" | tail -1
    else
        echo "「测试」没跑完，看 $SUPPORT/dtest-a.log"
    fi
    if wait_for "$SUPPORT/dtest-b/history.jsonl" "$MSG" 30; then echo "B 已收到消息「${MSG}」"; else echo "B 没收到消息，看两边的日志"; fi
    echo "比较记录：scripts/test_direct_pair.sh check ｜ 关掉：scripts/test_direct_pair.sh stop"
    ;;
stop)
    stop
    echo "直连测试宠物已关掉"
    ;;
reset)
    stop
    for p in "${PROFILES[@]}"; do
        defaults delete "lulupet.$p" 2>/dev/null || true
        rm -f "$HOME/Library/Preferences/lulupet.$p.plist"
        rm -rf "${SUPPORT:?}/$p"
    done
    echo "测试用的设置和记录都清掉了（正式版没动）"
    ;;
check)
    python3 - "$SUPPORT/dtest-a/history.jsonl" "$SUPPORT/dtest-b/history.jsonl" <<'PY'
import json, sys
def load(p):
    out = []
    for line in open(p):
        m = json.loads(line)
        out.append((m.get("id"), m.get("kind"), m.get("text"), m.get("trip")))
    return out
a, b = load(sys.argv[1]), load(sys.argv[2])
print(f"A {len(a)} 条 / B {len(b)} 条")
if a == b:
    print("两边记录一致 ✓")
else:
    print("两边记录不一致 ✗")
    only_a, only_b = [x for x in a if x not in b], [x for x in b if x not in a]
    for x in only_a: print("  只在 A:", x)
    for x in only_b: print("  只在 B:", x)
    sys.exit(1)
PY
    ;;
*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    ;;
esac
