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

## 四、常见报错

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `refusing to allow a Personal Access Token to create or update workflow` | 令牌缺 `workflow` 权限 | 重新签发并勾上 `workflow` |
| `xcodebuild: error: ... requires a provisioning profile` | 配了 Secrets 但材料不全（p12 与两份 profile 必须成对） | 删掉 Secrets 走未签名分支，或按 `编译成IPA与自签侧载.md` 补齐 |
| run 里 `Detect signing assets` 报材料不完整 | 同上 | 同上 |
| `IPA 结构不正确：缺少 Payload/*.app` | 归档没产物 | 看 `Archive` 步骤日志，多为 scheme/设备参数问题 |
| `Verification failed` 之类签名报错 | profile 缺 `com.apple.developer.networking.networkextension` | 到开发者后台给 App 与扩展两个 App ID 勾上 Network Extensions，重下 profile |

## 五、装到手机上还要什么

未签名 IPA 只是半成品：`packet-tunnel-provider` 能力只在付费 Apple Developer Program（个人
$99/年）里开放。免费 Apple ID 能签装，但隧道注册会失败（`NEVPNErrorDomain error 1/4`），
免流不会生效。想让它真跑起来，付费账号是硬门槛。