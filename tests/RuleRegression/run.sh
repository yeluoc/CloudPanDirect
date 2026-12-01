#!/usr/bin/env bash
# 规则层回归：只依赖 Foundation，macOS（Xcode 自带 swiftc）与 Linux Swift 工具链都能跑。
# v87：编译集合补上 ConfigStore（AppGroup/GatewaySlotPreference 依赖）与 DirectAllowlist
#      （RuleEngine 的名单判断依赖），否则 v79/v84 之后这条测试编译不过。
# 用法：./tests/RuleRegression/run.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

if ! command -v swiftc >/dev/null 2>&1; then
  echo "找不到 swiftc：macOS 上装 Xcode Command Line Tools，Linux 上装 swift.org 工具链" >&2
  exit 1
fi

BIN="${TMPDIR:-/tmp}/cloudpandirect-rules-test"
swiftc -O -o "$BIN" \
  Shared/ProxyConfig.swift \
  Shared/ConfigStore.swift \
  Shared/DirectAllowlist.swift \
  Shared/RuleEngine.swift \
  Shared/TemplateExpander.swift \
  Shared/HTTPMessage.swift \
  tests/RuleRegression/main.swift

"$BIN"