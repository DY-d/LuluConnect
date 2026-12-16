#!/usr/bin/env bash
# 把 LuluPet 打包成可以发给另一台 Mac 的独立 App（内部测试用）。
#
# 和 scripts/build_app.sh 的区别：
#   - 产物固定叫 Lulu.app / Lulu-macOS.zip（发给对方时名字更清楚）；
#   - 默认就是 Release 构建，并在打包前跑一次 `swift run LuluCoreTests`（内部测试也要包是好的）；
#   - 打包后自动做结构 / 签名 / 资源 / 敏感数据检查，并打印两台 Mac 的使用步骤；
#   - 不签名成 Developer ID（内部测试用 ad-hoc 签名，对方首次打开需要在「隐私与安全性」里放行）。
#
# 用法:
#   scripts/package_macos.sh                  # Release 构建 + 测试 + 打包 + 检查
#   scripts/package_macos.sh --no-test        # 跳过测试（已经跑过、只想重新打包时）
#   scripts/package_macos.sh --no-build       # 用已有的 .build/.../LuluPet 直接打包
#   scripts/package_macos.sh --universal      # 同时构建 arm64 + x86_64，生成通用 App（更慢）
#   scripts/package_macos.sh --keep-quarantine# 保留 quarantine 属性（默认会清掉，见下）
#
# 环境变量:
#   LULU_APP_NAME     App 名字（默认 Lulu）
#   LULU_ZIP_NAME     压缩包名字（默认 Lulu-macOS）
#   LULUPET_BIN       指定一个已构建好的二进制（等价于 --no-build 的手动版）
#   LULU_RESOURCES    素材根目录（默认仓库里的 Resources/）
#
# 生成:
#   dist/Lulu.app          独立 App（含 Resources、Info.plist、图标、ad-hoc 签名）
#   dist/Lulu-macOS.zip    发给另一台 Mac 的压缩包
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

APP_NAME="${LULU_APP_NAME:-Lulu}"
ZIP_NAME="${LULU_ZIP_NAME:-Lulu-macOS}"
APP="dist/${APP_NAME}.app"
ZIP="dist/${ZIP_NAME}.zip"
RES="${LULU_RESOURCES:-$ROOT/Resources}"
ICNS="assets/AppIcon.icns"

RUN_TEST=1
DO_BUILD=1
UNIVERSAL=0
KEEP_QUARANTINE=0
SMOKE=0
for arg in "$@"; do
  case "$arg" in
    --no-test) RUN_TEST=0 ;;
    --no-build) DO_BUILD=0 ;;
    --universal) UNIVERSAL=1 ;;
    --keep-quarantine) KEEP_QUARANTINE=1 ;;
    --smoke) SMOKE=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "error: unknown argument '$arg' (try --help)" >&2; exit 2 ;;
  esac
done
if [[ -n "${LULUPET_BIN:-}" ]]; then DO_BUILD=0; fi

ok()   { printf '  ✓ %s\n' "$*"; }
warn() { printf '  ! %s\n' "$*" >&2; }
die()  { printf '\n✗ %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

[[ "$(uname -s)" == "Darwin" ]] || die "只能在 macOS 上打包"
OS_VER="$(sw_vers -productVersion)"
[[ "${OS_VER%%.*}" -ge 14 ]] || die "需要 macOS 14 或更新，你的是 $OS_VER"
command -v swift >/dev/null || die "找不到 swift，请先安装 Command Line Tools：xcode-select --install"
[[ -d "$RES" ]] || die "找不到素材目录：${RES}（仓库里应该自带 Resources/）"
[[ -f "$ICNS" ]] || die "找不到 App 图标：$ICNS"
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION 格式不对：'$VERSION'"
NATIVE_ARCH="$(uname -m)"

step "环境：macOS $OS_VER / ${NATIVE_ARCH}，LuluPet $VERSION ($BUILD)"

# ---------------------------------------------------------------- 1. 构建
BIN_DIR="$(swift build -c release --show-bin-path 2>/dev/null || true)"
if [[ "$DO_BUILD" == "1" ]]; then
  if [[ "$UNIVERSAL" == "1" ]]; then
    step "swift build -c release（arm64 + x86_64 通用）"
    swift build -c release --product LuluPet --arch arm64 --arch x86_64
    BIN="$(swift build -c release --show-bin-path)/LuluPet"
    lipo -info "$BIN" | grep -q "architectures:.*arm64.*x86_64\|architectures:.*x86_64.*arm64" \
      || die "通用构建没有同时包含 arm64 与 x86_64"
    ok "通用二进制：$(lipo -info "$BIN" | sed 's/.*: //')"
  else
    step "swift build -c release（${NATIVE_ARCH}）"
    swift build -c release --product LuluPet
    BIN="$(swift build -c release --show-bin-path)/LuluPet"
  fi
elif [[ -n "${LULUPET_BIN:-}" ]]; then
  BIN="$LULUPET_BIN"
else
  BIN="$BIN_DIR/LuluPet"
fi
[[ -x "$BIN" ]] || die "找不到可执行文件：$BIN"
ok "二进制：$BIN"
file "$BIN" | grep -q "Mach-O" || die "这不是一个 Mach-O 可执行文件：$BIN"

# ---------------------------------------------------------------- 2. 测试
if [[ "$RUN_TEST" == "1" ]]; then
  step "swift run LuluCoreTests"
  swift run LuluCoreTests | tail -5
  ok "测试通过"
fi

# ---------------------------------------------------------------- 3. 打包
step "组装 $APP"
rm -rf "$APP" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/${APP_NAME}"

# 素材（sprites / clips / stickers / sounds / changelog / reactions）
cp -R "$RES"/. "$APP/Contents/Resources/"
[[ -f "$APP/Contents/Resources/changelog.json" ]] || warn "Resources 里没有 changelog.json（更新日志页会空）"

# 图标
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

# Info.plist：菜单栏 App（LSUIElement），版本号来自 VERSION，构建号来自 git 提交数
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>噜噜桌宠</string>
    <key>CFBundleIdentifier</key>
    <string>com.lulupet.app</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocationUsageDescription</key>
    <string>噜噜桌宠只在你打开「使用我现在的位置」时，用你所在的城市来显示天气；精确位置不会离开这台 Mac，也不会分享给 TA。</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>噜噜桌宠只在你打开「使用我现在的位置」时，用你所在的城市来显示天气；精确位置不会离开这台 Mac，也不会分享给 TA。</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
ok "Info.plist"

# 清掉源码树可能带来的 quarantine / 扩展属性，避免对方解压后被 Gatekeeper 拦
if [[ "$KEEP_QUARANTINE" == "0" ]]; then
  xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
  xattr -dr com.apple.provenance "$APP" 2>/dev/null || true
fi

# ---------------------------------------------------------------- 4. 签名（ad-hoc）
step "codesign（ad-hoc，内部测试用）"
codesign --force --deep -s - "$APP"
codesign --verify --deep --strict "$APP"
ok "签名有效（ad-hoc）"

# ---------------------------------------------------------------- 5. 打包后检查
step "检查产物"
[[ -x "$APP/Contents/MacOS/${APP_NAME}" ]] || die "App 里没有可执行文件"
[[ -d "$APP/Contents/Resources/Sprites" && -d "$APP/Contents/Resources/Stickers" ]] \
  || die "App 里缺少 Sprites / Stickers 素材"
[[ -f "$APP/Contents/Resources/changelog.json" ]] || warn "App 里没有 changelog.json"
[[ -f "$APP/Contents/Resources/AppIcon.icns" ]] || warn "App 里没有 AppIcon.icns"

# 不能把开发/测试数据打进包（真正的用户数据在 ~/Library，不在 .app 里）
if grep -rIl --exclude-dir=.build -e "dtest-a" -e "dtest-b" -e "PHKBN6B2AS88JF44K7388RDF" "$APP" 2>/dev/null | grep -q .; then
  die "App 里发现了测试数据（dtest / 测试配对码）"
fi
ok "无测试数据 / 无 dtest 配置"

# 敏感信息粗查：不要把配对码、密钥写死在包里（只扫文本文件，跳过二进制与素材）
if grep -rIn --binary-files=without-match -E "R1-[A-Z0-9]{8,}|update_signing_key|BEGIN PRIVATE KEY" \
     --exclude-dir=Sprites --exclude-dir=Stickers --exclude-dir=Clips --exclude-dir=Couples --exclude-dir=Sounds \
     "$APP/Contents" 2>/dev/null | grep -v "AppIcon.icns" | grep -q .; then
  warn "App 的文本文件里出现了疑似配对码 / 密钥，请检查（可能是正常文案，人工确认）"
else
  ok "未发现明文配对码 / 私钥"
fi

# ---------------------------------------------------------------- 6. 压缩
step "压缩 $ZIP"
# 用 --norsrc --noextattr 避免 ._ AppleDouble 与扩展属性；--keepParent 保留 Lulu.app 顶层目录
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"
[[ -f "$ZIP" ]] || die "压缩失败"
if [[ "$KEEP_QUARANTINE" == "0" ]]; then
  xattr -d com.apple.quarantine "$ZIP" 2>/dev/null || true
fi

# 不带 --profile 时 App 用哪个设置域名（用于提醒本机数据）：NSUserDefaults.standard 的域名就是 bundle id
STANDARD_DOMAIN="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null)"
[[ -n "$STANDARD_DOMAIN" ]] || STANDARD_DOMAIN="com.lulupet.app"

step "完成"
du -sh "$APP" | sed "s|^|  App:  |"
du -sh "$ZIP" | sed "s|^|  ZIP:  |"
printf '\n  App：  %s/%s\n' "$ROOT" "$APP"
printf '  ZIP：  %s/%s\n' "$ROOT" "$ZIP"
cat <<EOF

产物：
  App：  $ROOT/$APP
  ZIP：  $ROOT/$ZIP   （发给另一台 Mac：隔空投送 / 微信 / U盘都行）

两台 Mac 快速开始（直连 Tailscale，不用服务器）：
  1) 两台 Mac 都装 Tailscale，登录同一个 tailnet；各自记下对方的 Tailscale IP：
       tailscale ip -4        # 形如 100.x.y.z
  2) 解压 Lulu-macOS.zip，把 Lulu.app 拖进「应用程序」。
  3) 首次打开会被 Gatekeeper 拦（这是 ad-hoc 签名，正常）：
       - macOS 15+：双击 → 点「完成」→ 系统设置 → 隐私与安全性 → 找到「已阻止 Lulu」→ 点「仍要打开」；
       - macOS 14：在「应用程序」里右键点 Lulu → 打开 → 再点「打开」。
  4) 两个人都选「直连（Tailscale，不用服务器）」：
       - 一个人生成配对码，发给另一个人；
       - A 的「对端地址」填 B 的 Tailscale IP，B 的「对端地址」填 A 的 Tailscale IP；
       - 「本机监听端口」和「对端端口」两边都保持 12060；
       - 点「测试」，看到「连接正常 ✓」就通了，然后就能传话。

⚠︎  重要（在打包用的这台 Mac 上）：
  不带 --profile 启动时，App 用的是系统标准设置（域名 ${STANDARD_DOMAIN}）和
  ~/Library/Application Support/LuluPet/default/。如果这台 Mac 上已经有你在用的噜噜数据，
  直接打开 Lulu.app 会沿用那套数据（不是全新开始）。
  想干净地自测：先用 --profile 起一个临时档，例如
      "$APP/Contents/MacOS/$APP_NAME" --profile smoke
  或者在 系统设置 → 通用 → 登录项 里确认没有旧的噜噜在跑，再打开。

架构：本包只包含当前 Mac 的架构（${NATIVE_ARCH}）。对方的 Mac 芯片不同（Intel）时，重新运行一次
  scripts/package_macos.sh --universal   # 或把对方架构告诉我，我帮你出包
EOF

# 可选：用一次性 profile 启动一次，确认能开、能建独立设置，测完自动清理（不碰本机数据）
if [[ "$SMOKE" == "1" ]]; then
  SMOKE_PROFILE="pkgsmoke-$$"
  step "冒烟测试：$APP --profile $SMOKE_PROFILE"
  "$APP/Contents/MacOS/$APP_NAME" --profile "$SMOKE_PROFILE" --offscreen >/tmp/${APP_NAME}-smoke.log 2>&1 &
  SMOKE_PID_VALUE=$!
  sleep 6
  if kill -0 "$SMOKE_PID_VALUE" 2>/dev/null; then
    ok "App 已启动（pid ${SMOKE_PID_VALUE}），独立设置域名 lulupet.$SMOKE_PROFILE"
    defaults read "lulupet.$SMOKE_PROFILE" deviceId >/dev/null 2>&1 && ok "已生成独立 deviceId"
    defaults read "lulupet.$SMOKE_PROFILE" config >/dev/null 2>&1 \
      && warn "smoke profile 里已有 config（说明它沿用了旧数据）" \
      || ok "smoke profile 无 config（全新开始，符合预期）"
  else
    warn "App 启动后 6 秒内退出了，看 /tmp/${APP_NAME}-smoke.log"
  fi
  kill "$SMOKE_PID_VALUE" 2>/dev/null || true
  sleep 1
  defaults delete "lulupet.$SMOKE_PROFILE" 2>/dev/null || true
  rm -f "$HOME/Library/Preferences/lulupet.$SMOKE_PROFILE.plist"
  rm -rf "$HOME/Library/Application Support/LuluPet/$SMOKE_PROFILE"
  rm -f "$HOME/Library/Logs/LuluPet/LuluPet-$SMOKE_PROFILE.log" "$HOME/Library/Logs/LuluPet/${APP_NAME}-$SMOKE_PROFILE.log"
  ok "冒烟测试数据已清理（lulupet.$SMOKE_PROFILE / LuluPet/${SMOKE_PROFILE}）"
fi

