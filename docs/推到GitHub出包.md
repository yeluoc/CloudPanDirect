# 推到 GitHub，用 Actions 出 IPA

沙箱里没有 Xcode，真正编译必须在 macOS 上做。GitHub Actions 的 `macos-14` 运行器就是一台现成的
Mac，本工程的 workflow 已经能在那上面归档并产出 IPA，且**不需要任何证书**（走未签名分支）。

## 一、两个前提

1. 仓库用 **public**：macOS 运行器在公开仓库上不计分钟数；私有仓库按 Linux 分钟的 10 倍计费。
2. 令牌权限：推 `.github/workflows/` 需要 **`workflow`** 权限。二选一即可
   - classic PAT：勾 `repo` + `workflow`；
   - fine-grained PAT：Contents = Read and write，Workflows = Read and write。

## 二、最少步骤

```bash
# 1) 建一个空仓库（网页上建也行，不要勾 README/.gitignore/LICENSE）
curl -s -X POST https://api.github.com/user/repos \
  -H "Authorization: Bearer $GITHUB_TOKEN" \
  -d '{"name":"CloudPanDirect","private":false}' >/dev/null

# 2) 推送本工程（在 CloudPanDirect/ 目录下）
git remote add origin "https://x-access-token:$GITHUB_TOKEN@github.com/<你的用户名>/CloudPanDirect.git"
git push -u origin main
```

推上去之后 **会自动触发**：workflow 的 `on.push.branches` 含 `main`。也可以到
Actions → Build IPA → Run workflow 手动触发。

3. 等 10～20 分钟（排队 + 归档），在该次 run 页面底部 **Artifacts** 下载
   `CloudPanDirect-ipa`，解压得到 `CloudPanDirect-unsigned.ipa`。
4. 安装：用 Sideloadly / 爱思助手 用你的证书重签一次即可（未签名包不能直接装）。

## 三、想连推送带取包一次做完

```bash
GITHUB_TOKEN=ghp_xxx REPO=你的用户名/CloudPanDirect CREATE=1 ./scripts/push-to-github.sh
```

脚本会建仓库、推送、轮询这次 run、把 IPA 下载到 `dist/`。令牌只作为命令环境变量使用，
不写入任何文件、不写进 `.git/config`。

## 四、签名版出包

签名版是 workflow 的主路径：只要 Secrets 齐，`Build IPA` 直接出**已签名、可安装**的 IPA，不用再自签。
`ci/ExportOptions.plist` 是导出配置的模板，CI 里由 `PlistBuddy` 按 Secrets 覆写 `method` / `teamID` /
`provisioningProfiles` 后再 `plutil -lint` 校验，不靠 YAML 里的 heredoc（缩进会把 `<?xml` 顶到行首之外，
plutil 直接判非法）。

### 需要的 Secrets

仓库 **Settings → Secrets and variables → Actions → New repository secret**：

| 名称 | 必填 | 内容与获取方式 |
| --- | --- | --- |
| `BUILD_CERTIFICATE_BASE64` | 是 | `.p12` 的 base64：`base64 -i cert.p12 \| pbcopy` |
| `P12_PASSWORD` | 是 | 导出 p12 时设的密码 |
| `PROVISIONING_PROFILE_APP_BASE64` | 是（手动签名） | 宿主 App `com.zaka.baidudirect` 的 `.mobileprovision` base64 |
| `PROVISIONING_PROFILE_EXT_BASE64` | 是（手动签名） | 扩展 `com.zaka.baidudirect.tunnel` 的 `.mobileprovision` base64 |
| `DEVELOPMENT_TEAM` | 是 | 10 位 Team ID（developer.apple.com → Membership） |
| `KEYCHAIN_PASSWORD` | 否 | 临时钥匙串口令，不填则随机生成 |
| `CODE_SIGN_IDENTITY_OVERRIDE` | 否 | 覆盖签名身份，默认按导出方式推：development → `Apple Development`，ad-hoc/app-store-connect/enterprise → `Apple Distribution` |
| `ASC_KEY_BASE64` / `ASC_KEY_ID` / `ASC_ISSUER_ID` | 否 | App Store Connect API Key，配了就走自动签名（`-allowProvisioningUpdates`），可省掉两份 profile |

不想手工编码上传，可以用仓库里的两个脚本（都会先做一致性校验，校验不过不会写任何 Secret）：

```bash
scripts/check-signing-assets.sh --p12 ~/Downloads/CloudPanDirect.p12 --p12-password '密码' \
  --app-profile ~/Downloads/App.mobileprovision --ext-profile ~/Downloads/Tunnel.mobileprovision \
  --team A1B2C3D4E5 --method development          # 只自检

scripts/push-signing-secrets.sh --p12 ~/Downloads/CloudPanDirect.p12 --p12-password '密码' \
  --app-profile ~/Downloads/App.mobileprovision --ext-profile ~/Downloads/Tunnel.mobileprovision \
  --team A1B2C3D4E5 --repo yeluoc/CloudPanDirect  # 自检 + 写入 Secrets
```

从零准备账号/证书/描述文件的完整步骤见 **《付费开发者账号签名指南.md》**。

### workflow 会做这几件事

1. `Detect signing assets` 判模式：`manual`（p12 + 两份 profile）/ `apikey`（p12 + API Key）/ `none`（都没有，出未签名包）；材料半齐直接报错退出，不会产出半个包。
2. `Validate signing assets`：调 `scripts/check-signing-assets.sh` 校验材料——证书身份与有效期、证书 OU 是否等于 Team、两份 profile 的 Team/Bundle ID/App Group/`packet-tunnel-provider`、profile 类型与导出方式是否匹配。任一项不对就当场失败，不会等到装到手机上才发现「App Group 可用：否」。
3. `Import signing assets`：p12 导入临时钥匙串（`security import` + `set-key-partition-list`），两份 profile 解出 UUID 后放进 `~/Library/MobileDevice/Provisioning Profiles/`。
4. `Prepare ExportOptions.plist`：拷贝模板 → 覆写 method/teamID/两个 Bundle ID 的 profile → `plutil -lint`。
5. `Archive`：`CODE_SIGN_STYLE=Manual`，宿主与扩展分别用 `PROFILE_APP` / `PROFILE_EXT` 指定的 profile（pbxproj 里对应 `$(PROFILE_APP)` / `$(PROFILE_EXT)`），并显式指定 `--keychain`。
6. `Export signed IPA`：`-exportArchive` 配上面的 ExportOptions，`method` 与你选的导出方式一致。
7. `Verify IPA`：查 `Payload/*.app`、`PlugIns/*.appex` 是否都在，`codesign --verify --deep --strict`，再单独校验扩展 entitlements 里确实有 `packet-tunnel-provider`——少了这一项，装上去隧道也起不来。
8. `Write build summary`：在 run 页面摘要里打签名模式、导出方式、签名身份、Team、两份 profile、IPA 体积与 SHA256。

### 两份描述文件的硬要求

- 宿主 App ID 与扩展 App ID 都要勾 **Network Extensions (Packet Tunnel)**；扩展还要与宿主同属一个 **App Group**（`group.com.zaka.baidudirect`）。
- 两份 profile 的 `method` 必须与你选的 `export_method` 对上：`development` 只认开发 profile，`ad-hoc` 要 Ad Hoc profile，混用会在 `-exportArchive` 阶段失败。
- `development` / `ad-hoc` 的 profile 只允许安装到其中登记过的设备 UDID。

## 五、常见报错

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `refusing to allow a Personal Access Token to create or update workflow` | 令牌缺 `workflow` 权限 | 重新签发并勾上 `workflow` |
| `xcodebuild: error: ... requires a provisioning profile` | 配了 Secrets 但材料不全（p12 与两份 profile 必须成对） | 删掉 Secrets 走未签名分支，或按 `编译成IPA与自签侧载.md` 补齐 |
| run 里 `Detect signing assets` 报材料不完整 | 同上 | 同上 |
| `IPA 结构不正确：缺少 Payload/*.app` | 归档没产物 | 看 `Archive` 步骤日志，多为 scheme/设备参数问题 |
| `扩展签名里没有 packet-tunnel-provider` | 扩展的 App ID / profile 没勾 Network Extensions | 开发者后台给扩展 App ID 勾上该能力，重新生成 profile |
| `-exportArchive` 报 method 不匹配 | profile 类型与 `export_method` 不一致 | 换成对应类型的 profile，或改导出方式 |
| `Verification failed` 之类签名报错 | profile 缺 `com.apple.developer.networking.networkextension` | 到开发者后台给 App 与扩展两个 App ID 勾上 Network Extensions，重下 profile |

## 五、装到手机上还要什么

未签名 IPA 只是半成品：`packet-tunnel-provider` 能力只在付费 Apple Developer Program（个人
$99/年）里开放。免费 Apple ID 能签装，但隧道注册会失败（`NEVPNErrorDomain error 1/4`），
免流不会生效。想让它真跑起来，付费账号是硬门槛。