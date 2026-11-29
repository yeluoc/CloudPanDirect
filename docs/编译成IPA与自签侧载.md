# 编译成 IPA 与自签侧载

本工程包含网络扩展（NetworkExtension），这一点决定了打包和签名的每一步，先看第 1 节再动手。

## 一、必须先知道的两个前提

**1. 签名必须用付费开发者账号。** `packet-tunnel-provider` 属于 Network Extensions 能力，Apple
只在付费 Apple Developer Program（个人 $99/年）里开放。免费 Apple ID 生成的证书无法为 App ID
启用该能力，签出来的包会装不上、或装上后 VPN 配置注册失败（报 `NEVPNErrorDomain error 1/4`）。
免费账号的 7 天自签只适用于不含扩展的普通 App，不适用于本工程。

**2. Development 签名的包只能装在已登记设备上。** 用开发证书导出的 IPA 里带着 provisioning
profile，profile 里列了允许安装的设备 UDID。换新设备要先把它加进账号（付费账号可在
developer.apple.com 手动加 UDID，免费账号只能连 Xcode 自动注册），再重新签名。

## 二、方式一：Xcode 直接运行（最快的验证路径）

真机调试不需要先产出 IPA，验证代码能不能跑通走这条路：

1. 打开 `CloudPanDirect.xcodeproj`，两个 target 的 Signing & Capabilities 都选你的 Team。
2. 确认 App Groups 与 Network Extensions 两项都没有红色报错。
3. 数据线连真机，选设备后按 `⌘R`。
4. 手机上「设置 → 通用 → VPN 与设备管理」信任开发者证书，再回 App 打开开关。

## 三、方式二：Xcode 归档导出 IPA

1. 顶部设备选择器选 **Any iOS Device (arm64)**，不要选模拟器。
2. 菜单 `Product → Archive`，等待归档完成，Organizer 自动弹出。
3. 选中刚生成的归档，点右侧 **Distribute App**。
4. 选 **Release Testing**（要出 Ad Hoc 包）或 **Debugging**（要出 Development 包），Next。
5. 签名方式选 **Automatically manage signing**，选中 Team，Next。
6. 确认 App 与扩展两个 target 的签名信息都正确，**Export**，选择导出目录，得到
   `CloudPanDirect.ipa`。

这是唯一能得到「已签名、可直接安装」IPA 的路径。

## 四、方式三：命令行归档并手工封装未签名 IPA

适合排错和接 CI。产物是**未签名**的 IPA，装之前还要走第五节的签名流程。

在工程根目录（与 `CloudPanDirect.xcodeproj` 同级）执行：

```bash
xcodebuild archive \
  -project CloudPanDirect.xcodeproj \
  -scheme CloudPanDirect \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -archivePath build/CloudPanDirect.xcarchive \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" PROVISIONING_PROFILE_SPECIFIER=""

mkdir -p build/ipa/Payload
cp -R build/CloudPanDirect.xcarchive/Products/Applications/CloudPanDirect.app build/ipa/Payload/
cd build/ipa && zip -qry ../CloudPanDirect-unsigned.ipa Payload
```

封装后必须确认扩展被嵌进去了：

```bash
unzip -l build/CloudPanDirect-unsigned.ipa | grep PlugIns
# 应能看到 Payload/CloudPanDirect.app/PlugIns/CloudPanDirectTunnel.appex/…
```

少了 `.appex`，说明工程里「Embed Foundation Extensions」阶段没生效，装到手机上会连不上，
表现为开关一打开就断开。

## 五、方式四：GitHub Actions 直接出 IPA

仓库里已放好 `.github/workflows/build-ipa.yml`，推到 GitHub 后在 Actions 页 `Run workflow`，
结束在 Artifacts 里下载 `CloudPanDirect-ipa`，并对主 App 与内嵌 `.appex` 都做
`codesign --verify --deep --strict` 校验。

### 5.1 工作流的三种签名模式

工作流按仓库 Secrets 自动判断，日志第一段会打印命中哪种：

| 模式 | 触发条件 | 结果 |
| --- | --- | --- |
| `manual` | p12 + 宿主与扩展两份描述文件 | 手动签名，导出可安装 IPA |
| `apikey` | p12 + App Store Connect API Key | 自动签名并自动生成描述文件 |
| `none` | 三类材料都没配 | 出未签名 IPA，仍需第六节自签 |
| `incomplete` | 只配了一部分 | 直接失败并说明缺什么，避免误以为已签名 |

手动签名模式下，工程里宿主与扩展两个 target 的 `PROVISIONING_PROFILE_SPECIFIER` 已分别指向
`$(PROFILE_APP)` 与 `$(PROFILE_EXT)`，工作流把两份 profile 的 UUID 传进去；Archive 与 Export
两个阶段必须用同一对 profile，否则会签出「宿主与扩展签名不匹配」的包，装上后扩展加载失败。

### 5.2 需要配置的 Secrets

| Secret | manual | apikey | 说明 |
| --- | --- | --- | --- |
| `BUILD_CERTIFICATE_BASE64` | 必填 | 必填 | `.p12` 做 base64：`openssl base64 -A -in cert.p12` |
| `P12_PASSWORD` | 必填 | 必填 | 导出 `.p12` 时设置的密码 |
| `DEVELOPMENT_TEAM` | 必填 | 必填 | 10 位 Team ID |
| `PROVISIONING_PROFILE_APP_BASE64` | 必填 | — | 宿主 App 的 `.mobileprovision` 做 base64 |
| `PROVISIONING_PROFILE_EXT_BASE64` | 必填 | — | 网络扩展的 `.mobileprovision` 做 base64 |
| `ASC_KEY_BASE64` | — | 必填 | API Key `.p8` 做 base64 |
| `ASC_KEY_ID` | — | 必填 | API Key 的 Key ID |
| `ASC_ISSUER_ID` | — | 必填 | API Key 的 Issuer ID |
| `KEYCHAIN_PASSWORD` | 可选 | 可选 | 临时钥匙串密码，缺省随机生成 |
| `CODE_SIGN_IDENTITY` | 可选 | 可选 | 签名标识，缺省 `Apple Development`；分发证书改成 `Apple Distribution` |

API Key 在 App Store Connect → 用户和访问 → 集成 → App Store Connect API 创建，权限选
**App Manager**，`.p8` 只能下载一次。

### 5.3 出包前必须补齐的账号侧能力

只建了 App ID 还不够，以下两步没做，任何签名模式都会在归档阶段失败：

1. **开能力**：developer.apple.com → Certificates, Identifiers & Profiles → Identifiers →
   选中 `com.zaka.baidudirect` → 勾 **Network Extensions**（至少 Packet Tunnel）与 **App Groups**；
   对 `com.zaka.baidudirect.tunnel` 做同样的勾选。
2. **建 App Group**：在同一页 App Groups 里创建 `group.com.zaka.baidudirect`，并把两个 App ID
   都关联进去；组名要与工程 entitlements 和 `AppGroup.identifier` 完全一致。
3. **重新下载 profile**：改完能力后，旧的 `.mobileprovision` 里没有新 entitlement，必须
   Profiles → 新建 Development（或 Ad Hoc）→ 选对应 App ID → 选证书 → 选设备 → 下载两份。
   漏了第 3 步，归档会报
   `Provisioning profile ... doesn't include the com.apple.developer.networking.networkextension entitlement`。

### 5.4 导出方式要与 profile 类型匹配

`export_method` 可选 `development`、`ad-hoc`、`app-store-connect`、`enterprise`，必须与手上
描述文件的类型一致：Development profile 配 `development`，Ad Hoc profile 配 `ad-hoc`，
混用会在 `-exportArchive` 阶段报 profile 类型不匹配。

- **development / ad-hoc**：只能装到账号里已登记的设备，适合自用与侧载，对应第六节。
- **app-store-connect**：出的是上传包，不能直接侧载。
- **enterprise**：需企业账号，含网络扩展仍需能力审批。

### 5.5 不进 CI 也能出包：本地一键脚本

`scripts/build-ipa.sh` 把你手上的 p12 与两份描述文件直接跑成 IPA，不需要 API Key：

```bash
./scripts/build-ipa.sh \
  --p12 cert.p12 --p12-password '你的密码' \
  --app-profile app.mobileprovision \
  --ext-profile ext.mobileprovision \
  --team-id ABCDE12345 \
  --method development
```

脚本按顺序做这些事，任一步失败即停并给出原因：

1. 校验入参与非 macOS 环境（缺 `xcodebuild` 会直接提示换机器）；
2. 解析两份描述文件，核对 `application-identifier` 与 Bundle ID 是否对应，并检查扩展描述
   文件里有 `com.apple.developer.networking.networkextension`；
3. 把两份 profile 装到 `~/Library/MobileDevice/Provisioning Profiles`，把 p12 导入一个
   临时钥匙串（退出时自动删除，不动你日常的登录钥匙串）；
4. 归档 → `-exportArchive` 导出 → 校验 `Payload/*.app` 与内嵌 `.appex` → `codesign --verify`；
5. 打印产物路径：`dist/export/CloudPanDirect.ipa`。

只需未签名包时加 `--unsigned`，跳过全部签名步骤。其它参数（`--identity`、`--configuration`、
`--output`、`--app-bundle-id`、`--ext-bundle-id`）见 `--help`。

## 六、自签侧载

拿到 IPA（自己 Xcode 导出的已签名包可跳过本节，直接安装）后，用免费/付费账号重新签名：

### 6.1 AltStore（可自动续签）

1. Mac/Windows 装 AltServer，Windows 另需 iTunes 与 iCloud，装完重启。
2. 数据线连设备并「信任此电脑」，点菜单栏 AltServer 图标 → Install AltStore → 输入 Apple ID。
3. 手机上「设置 → 通用 → VPN 与设备管理」信任 AltStore 的开发者证书。
4. 在 AltStore 的 My Apps 里 `+` 导入 IPA 完成签名安装。
5. 手机与电脑保持同一 WiFi，AltServer 会在到期前自动重签。

### 6.2 iloader / 爱思助手（一次性签名，不自动续签）

1. 登录 Apple ID（双重认证账号需填 6 位验证码；爱思里手机号账号前面加 `86`）。
2. 导入 IPA → 开始签名 → 导出已签名 IPA → 安装到设备。
3. 手机上「设置 → 通用 → VPN 与设备管理」信任对应证书。
4. 到期后重复一遍，或在工具里清理旧证书和 App ID 腾配额。

### 6.3 配额与有效期

- 免费账号：证书 7 天过期，同时最多 3 个侧载 App（本工程用不了，见第一节）。
- 付费个人账号：开发证书与 profile 有效期 1 年，设备数量上限 100 台/年，App ID 不受 3 个限制。
- 扩展与宿主 App 共用同一份 profile，签名时**两个 target 必须同签**，只签主 App 会导致扩展
  加载失败。

## 七、安装后的必要设置

1. **信任证书**：设置 → 通用 → VPN 与设备管理 → 开发者 App → 信任。
2. **允许 VPN 配置**：首次打开开关时系统弹窗要求授权，必须允许；否则
   `NETunnelProviderManager` 保存配置失败。
3. **确认扩展存在**：设置 → 通用 → VPN 与设备管理 → 应能看到「云盘直连」的 VPN 配置条目。

## 八、排错表

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 提示「无法安装，App 需要更新」 | IPA 未签名或签名与设备不匹配 | 重新签名，确认 profile 含该设备 UDID |
| 打开开关立刻断开 | 扩展未嵌入或扩展签名缺失 | `unzip -l` 检查 `PlugIns/*.appex`，两个 target 一起签 |
| 注册 VPN 配置报 `NEVPNErrorDomain 1` | App ID 未启用 Network Extensions | 用付费账号在 developer.apple.com 为该 App ID 勾选该能力后重新生成 profile |
| 注册报 `NEVPNErrorDomain 4` | 扩展 Bundle ID 与 `providerBundleIdentifier` 不一致 | 校验 `TunnelConstants.providerBundleIdentifier` = 扩展真实 Bundle ID |
| App 显示「未安装配置」 | 首次启动未成功保存配置 | 关掉 App 重进，确认已信任证书并允许 VPN 权限 |
| 能连但流量没被改写 | 目标应用不遵循系统代理 | 本工程的代理模式限制，见 `README.md` 已知限制 |
| Xcode 报 App Group 不可用 | 组名与 Team 不匹配 | 改成 `group.<TeamID>.baidudirect`，同步改两份 entitlements 与 `AppGroup.identifier` |
| CI 报 `No profiles for 'com.zaka.baidudirect.tunnel' were found` | App ID 未创建，或未开启 Network Extensions | 在开发者后台补齐两个 App ID 与能力后重跑 |
| 归档报 `doesn't include the com.apple.developer.networking.networkextension entitlement` | 描述文件是在开启能力之前下载的 | 重新生成并下载两份 profile，替换 Secrets 后重跑 |
| 归档报 `Provisioning profile ... doesn't match bundle identifier` | profile 与 Bundle ID 对不上 | 脚本会提前拦截；CI 里检查两份 profile 是否放反 |
| `-exportArchive` 报 method 与 profile 不匹配 | `export_method` 与描述文件类型不一致 | Development 配 `development`，Ad Hoc 配 `ad-hoc` |
| 装上后扩展不加载、开关立刻断开 | 宿主与扩展用了不同来源的 profile | 两份 profile 同账号同 Team 生成，且一起参与 Archive 与 Export |
| CI 报 `Provisioning profile doesn't include signing certificate` | 上传的 p12 与描述文件不是同一账号/同一证书 | 用该 Team 重新导出证书并重新生成 profile |
| CI 的 `codesign --verify` 失败 | p12 导出时未包含私钥，或证书链不全 | 在钥匙串里导出「证书+私钥」为 p12，重新上传 Secret |
| CI 走成了未签名模式 | `BUILD_CERTIFICATE_BASE64` 或 `ASC_KEY_BASE64` 为空 | Secrets 补齐后重跑，日志里会有告警提示 |
| `-exportArchive` 报 method 不支持 | Xcode 15 起 `app-store` 改名为 `app-store-connect` | 用工作流里给出的四个可选值 |

## 九、验证边界

工程在 Linux 沙箱内编写完成，环境没有 macOS、Xcode 与 iOS SDK，因此以下四项**未经验证**，
首次在 Mac 或 CI 上必须自己走一遍：编译是否零报错、归档是否成功嵌入扩展、真机上代理改写是否
生效、工作流与 `scripts/build-ipa.sh` 在真实 macOS 上是否一次跑通（两者只做了语法与参数分支校验，
没有真正执行过 xcodebuild 与签名）。
遇到报错优先按第八节定位，仍无法解决时把完整报错行贴出来再排查。