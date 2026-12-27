#!/usr/bin/env bash
# 签名材料一致性校验：在构建之前把「Team / Bundle ID / 能力 / 类型 / 有效期」对不上的材料拦下来。
#
# 用法：
#   scripts/check-signing-assets.sh \
#     --p12 /path/CloudPanDirect.p12 --p12-password 'pass' \
#     --app-profile /path/App.mobileprovision \
#     --ext-profile /path/Tunnel.mobileprovision \
#     --team A1B2C3D4E5 --method development
#
# 只校验证书（自动签名模式）时可以只给 --p12/--p12-password/--team。
# 退出码：0 全部通过；1 存在 ❌ 项。
set -uo pipefail

APP_BUNDLE_ID="com.zaka.baidudirect"
EXT_BUNDLE_ID="com.zaka.baidudirect.tunnel"
APP_GROUP="group.com.zaka.baidudirect"
TEAM=""
METHOD="development"
P12=""
P12_PASSWORD=""
APP_PROFILE=""
EXT_PROFILE=""
SINGLE_APP="false"

ERRORS=0
WARNS=0

ok()   { printf '  \033[32m✅\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m❌\033[0m %s\n' "$*"; ERRORS=$((ERRORS + 1)); }
warn() { printf '  \033[33m⚠️ \033[0m %s\n' "$*"; WARNS=$((WARNS + 1)); }
sect() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --p12) P12="$2"; shift 2 ;;
    --p12-password) P12_PASSWORD="$2"; shift 2 ;;
    --app-profile) APP_PROFILE="$2"; shift 2 ;;
    --ext-profile) EXT_PROFILE="$2"; shift 2 ;;
    --team) TEAM="$2"; shift 2 ;;
    --method) METHOD="$2"; shift 2 ;;
    --app-id) APP_BUNDLE_ID="$2"; shift 2 ;;
    --ext-id) EXT_BUNDLE_ID="$2"; shift 2 ;;
    --group) APP_GROUP="$2"; shift 2 ;;
    --single-app) SINGLE_APP="true"; shift ;;
    -h|--help) usage ;;
    *) echo "未知参数：$1" >&2; usage ;;
  esac
done

printf '\033[1mCloudPanDirect 签名材料校验\033[0m\n'
printf '  Team=%s  导出方式=%s  宿主=%s  扩展=%s  AppGroup=%s\n' \
  "${TEAM:-未指定}" "$METHOD" "$APP_BUNDLE_ID" "$EXT_BUNDLE_ID" "$APP_GROUP"

case "$METHOD" in
  development|ad-hoc|app-store-connect|enterprise) ;;
  *) bad "--method 只能是 development / ad-hoc / app-store-connect / enterprise"; printf '\n结论：参数错误\n'; exit 1 ;;
esac

if ! command -v openssl >/dev/null 2>&1; then
  echo "缺少 openssl，无法校验" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "缺少 python3，无法解析证书与描述文件" >&2
  exit 1
fi

TMP=$(mktemp -d 2>/dev/null || mktemp -d -t cpd)
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- 证书（p12）
[ -n "$P12" ] || bad "没有给 --p12，跳过证书校验（手动签名也需要 p12）"

if [ -n "$P12" ]; then
  sect "证书（.p12）"
  if [ ! -f "$P12" ]; then
    bad "找不到文件：$P12"
  else
    LEAF="$TMP/leaf.pem"
    KEY="$TMP/key.pem"
    if openssl pkcs12 -in "$P12" -passin "pass:${P12_PASSWORD}" -nokeys -clcerts -out "$LEAF" >/dev/null 2>&1 \
       && [ -s "$LEAF" ]; then
      ok "p12 密码正确，已取出签名证书"
    else
      bad "p12 打不开：密码错或文件损坏"
    fi

    if openssl pkcs12 -in "$P12" -passin "pass:${P12_PASSWORD}" -nocerts -nodes -out "$KEY" >/dev/null 2>&1 \
       && grep -q "PRIVATE KEY" "$KEY" 2>/dev/null; then
      ok "p12 内含私钥（导出 ipa 需要）"
    else
      [ -s "${LEAF:-/dev/null}" ] && bad "p12 里只有证书没有私钥：重新导出时要勾上私钥"
    fi

    if [ -s "$LEAF" ]; then
      SUBJECT=$(openssl x509 -in "$LEAF" -noout -subject -nameopt RFC2253 2>/dev/null)
      ISSUER=$(openssl x509 -in "$LEAF" -noout -issuer -nameopt RFC2253 2>/dev/null)
      ENDDATE=$(openssl x509 -in "$LEAF" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
      printf '     证书：%s\n' "$SUBJECT"

      if [ "$METHOD" = "development" ]; then
        identity_re="Apple Development|iPhone Developer"
        want_identity="Apple Development（历史名 iPhone Developer）"
      else
        identity_re="Apple Distribution|iPhone Distribution"
        want_identity="Apple Distribution（历史名 iPhone Distribution）"
      fi
      if printf '%s' "$SUBJECT" | grep -qiE "$identity_re"; then
        ok "证书身份匹配 ${METHOD}：$want_identity"
      else
        if printf '%s' "$SUBJECT" | grep -qiE "Apple (Development|Distribution)|iPhone (Developer|Distribution)"; then
          bad "证书是另一种身份：导出方式 $METHOD 需要 $want_identity"
        else
          bad "证书不是 Apple 签发的开发/分发证书：$SUBJECT"
        fi
      fi

      if printf '%s' "$ISSUER" | grep -qi "Apple"; then
        ok "证书由 Apple 签发"
      else
        bad "证书签发者不是 Apple：$ISSUER"
      fi

      if [ -n "$TEAM" ]; then
        CERT_OU=$(printf '%s' "$SUBJECT" | tr ',' '\n' | sed -n 's/^OU=//p' | head -n 1)
        if [ "$CERT_OU" = "$TEAM" ]; then
          ok "证书 OU=$CERT_OU 与 Team ID 一致"
        else
          bad "证书 OU=${CERT_OU:-空} 与 Team ID=$TEAM 不一致（证书和账号不是同一 Team）"
        fi
      fi

      python3 - "$ENDDATE" "$TMP/cert-status" <<'PY'
import sys, datetime
raw, out = sys.argv[1], sys.argv[2]
try:
    exp = datetime.datetime.strptime(raw.strip(), "%b %d %H:%M:%S %Y %Z")
except Exception:
    print("UNKNOWN"); sys.exit(0)
days = (exp - datetime.datetime.utcnow()).days
open(out, "w").write(f"{days} {exp.date().isoformat()}")
PY
      if [ -s "$TMP/cert-status" ]; then
        read -r DAYS EXPDAY < "$TMP/cert-status"
        if [ "$DAYS" -lt 0 ] 2>/dev/null; then
          bad "证书已于 $EXPDAY 过期"
        elif [ "$DAYS" -lt 30 ] 2>/dev/null; then
          warn "证书 $EXPDAY 到期（剩 $DAYS 天），建议续期后重跑"
        else
          ok "证书有效期到 ${EXPDAY}（剩 ${DAYS} 天）"
        fi
      fi
    fi
  fi
fi

# ------------------------------------------------------- 描述文件（mobileprovision）
check_profile() {
  local profile="$1" kind="$2" bundle="$3" label="$4"
  sect "描述文件：$label"
  if [ -z "$profile" ]; then
    bad "没有提供 $label 的描述文件"
    return
  fi
  if [ ! -f "$profile" ]; then
    bad "找不到文件：$profile"
    return
  fi
  local plist="$TMP/$kind.plist"
  if ! openssl smime -inform der -verify -noverify -in "$profile" -out "$plist" >/dev/null 2>&1 || [ ! -s "$plist" ]; then
    bad "无法解码：不是有效的 .mobileprovision（CMS 签名结构）"
    return
  fi
  local rc=0
  python3 - "$plist" "$kind" "$bundle" "$TEAM" "$APP_GROUP" "$METHOD" "$label" <<'PY' || rc=$?
import plistlib, sys, datetime

plist_path, kind, bundle, team, group, method, label = sys.argv[1:8]
with open(plist_path, "rb") as fh:
    p = plistlib.load(fh)

errors = 0
warns = 0

def ok(m):
    print(f"  \033[32m✅\033[0m {label}: {m}")

def bad(m):
    global errors
    errors += 1
    print(f"  \033[31m❌\033[0m {label}: {m}")

def warn(m):
    global warns
    warns += 1
    print(f"  \033[33m⚠️ \033[0m {label}: {m}")

ent = p.get("Entitlements", {}) or {}
name = p.get("Name", "?")
uuid = p.get("UUID", "?")
ok(f"{name}（UUID {uuid}）")

teams = p.get("TeamIdentifier", [])
if isinstance(teams, str):
    teams = [teams]
if team:
    if team in teams:
        ok(f"Team 一致（{team}）")
    else:
        bad(f"Team 不一致：描述文件是 {', '.join(teams) or '空'}，期望 {team}")

app_id = ent.get("application-identifier", "")
if not app_id:
    bad("缺少 application-identifier")
elif app_id == f"{team}.{bundle}" or (team and app_id == f"{team}.{bundle}"):
    ok("Bundle ID 一致（显式 App ID）")
elif app_id.endswith(".*"):
    warn(f"用的是通配符 App ID（{app_id}）：Network Extensions / App Groups 需要显式 App ID")
elif team and app_id == f"{team}.{bundle}":
    ok("Bundle ID 一致")
else:
    bad(f"Bundle ID 不一致：描述文件是 {app_id}，期望 {team}.{bundle} 或 {bundle}")

ent_team = ent.get("com.apple.developer.team-identifier", team)
if team and ent_team and ent_team != team:
    bad(f"entitlement 里的 team-identifier={ent_team} 与 Team 不一致")

groups = ent.get("com.apple.security.application-groups", [])
if group in groups:
    ok(f"包含 App Group {group}")
else:
    bad(f"没有 App Group {group}（当前：{', '.join(groups) or '无'}）→ App 会一直显示「App Group 可用：否」")

if kind == "ext":
    caps = ent.get("com.apple.developer.networking.networkextension", [])
    if isinstance(caps, str):
        caps = [caps]
    if "packet-tunnel-provider" in caps:
        ok("包含 Network Extensions → packet-tunnel-provider")
    else:
        bad(f"缺 packet-tunnel-provider（当前：{', '.join(caps) or '无'}）→ 隧道起不来")

exp = p.get("ExpirationDate")
if isinstance(exp, datetime.datetime):
    days = (exp - datetime.datetime.utcnow()).days
    if days < 0:
        bad(f"描述文件已于 {exp.date()} 过期")
    elif days < 30:
        warn(f"描述文件 {exp.date()} 到期（剩 {days} 天）")
    else:
        ok(f"有效期到 {exp.date()}（剩 {days} 天）")

all_devices = bool(p.get("ProvisionsAllDevices", False))
devices = p.get("ProvisionedDevices") or []
get_task_allow = bool(ent.get("get-task-allow", False))
if all_devices:
    ptype = "enterprise"
elif get_task_allow:
    ptype = "development"
else:
    ptype = "ad-hoc" if devices else "app-store"

expected = {"development": {"development"}, "ad-hoc": {"ad-hoc"},
            "app-store-connect": {"app-store", "ad-hoc"}, "enterprise": {"enterprise"}}[method]
if ptype in expected:
    ok(f"类型 {ptype} 与导出方式 {method} 匹配")
else:
    bad(f"类型 {ptype} 与导出方式 {method} 不匹配：换同类型的描述文件，或改 export_method")

if ptype == "development" and not devices:
    bad("开发描述文件没有登记设备，装不上")
if ptype == "ad-hoc" and len(devices) == 0:
    warn("Ad Hoc 描述文件没有设备列表")
if ptype in ("development", "ad-hoc"):
    ok(f"已登记 {len(devices)} 台设备")

certs = p.get("DeveloperCertificates") or []
if certs:
    ok(f"绑定了 {len(certs)} 张证书")
else:
    bad("描述文件没绑定任何证书")

sys.exit(1 if errors else 0)
PY
  [ "$rc" -ne 0 ] && ERRORS=$((ERRORS + 1))
}

check_profile "$APP_PROFILE" app "$APP_BUNDLE_ID" "宿主"
if [ "$SINGLE_APP" = "true" ]; then
  printf '\n\033[1m== 描述文件：扩展（跳过：单 App 签名不需要）\033[0m\n'
else
  check_profile "$EXT_PROFILE" ext "$EXT_BUNDLE_ID" "扩展"
fi

# ------------------------------------------------------------------ 结论
printf '\n\033[1m== 结论\033[0m\n'
if [ "$ERRORS" -eq 0 ]; then
  printf '  \033[32m全部通过\033[0m（告警 %s 项）。可以上传 Secrets 或直接构建。\n' "$WARNS"
  exit 0
fi
printf '  \033[31m%d 项不通过\033[0m（告警 %s 项）。按上面的 ❌ 逐条修，再重跑本脚本。\n' "$ERRORS" "$WARNS"
exit 1