# CarWithin 1.2.0 + iOS 16 本机 CarPlay 修复（GitHub Actions 自编译）

本仓库基于 **CarWithin v1.2.0（build 28）** 官方源码，把社区
`JohnWick2011/CarWithin-ios16fix` 分支 `fix/ios16.5-pair-verify-auth-setup` 的 iOS 16 修复
**人工移植到了 1.2.0**，并附带 GitHub Actions 工作流，在 GitHub 提供的 macOS runner 上
直接编出未签名 IPA。目标是解决 **iOS 16.3 上「本机 CarPlay 不出画面 / 浏览器一直等待关键帧」（issue #245）**。

## 移植的修复内容

| 文件 | 改动 |
|---|---|
| `Sources/TDSCarKitCore/Pairing.swift` | Pair-Verify 遇到未知/陈旧的控制器密钥时不再抛错断开，而是返回 TLV8 `(6,2)(7,1)` 让 iPhone 重新 pair-setup |
| `App/AirPlayCredentials.swift` | 新增 `resetIdentity()`：只轮换 AirPlay 接收端 pi/pk 并清掉旧控制端配对记录，保留 MFi 身份 |
| `App/CarPlayInfo.swift` | `/info` 主屏补 `viewAreaStatusBarEdge`、`viewAreaTransitionControl`、`adjacentViewAreas` |
| `App/CarPlayMediaSession.swift` | iOS 16 本机会话（`useUptimeClock`）按 iPhone 提议回 `enabledFeatures`（明确回应 `h.264Level5.1`），修复 iPhone 到 RECORD 却不发 type-110 视频 SETUP；对时日志 |
| `App/MediaSockets.swift` | `MediaTiming` 增加 NTP 收发计数、RTT 和诊断摘要 |
| `App/NativeReceiver.swift` | Bonjour 注册回调 `onAirPlayServiceRegistered`；等待 RTSP 响应发送完成再关控制连接（`pendingResponseSends`）；Pair-Verify 通过但无 `/auth-setup` 时回调 `onVerifiedNoAuth`；`/pair-setup`、`/pair-verify` 的 Content-Type 改为 `application/octet-stream`；补 /info、RECORD、SETUP 等诊断日志 |
| `App/SameDeviceProbe.swift` | 0x4301 延后到 AirPlay Bonjour 注册后再发（`bonjourDidRegister` / `scheduleStart` / `beginStart`），先带 Wi-Fi 参数组、5 秒无连接改为省略 Wi-Fi 重试一次，`startDelay = 2.0s` |
| `App/ReceiverViewController.swift` | 等 `_airplay._tcp` 注册后再启动 iAP2；收到 `onVerifiedNoAuth` 时自动轮换一次 AirPlay 身份并重启（只自动一次） |
| `Tests/TDSCarKitCoreTests/PairingTests.swift` | 同步更新 Pair-Verify 未知/陈旧控制器的新断言 |

（其余 1.2.0 功能：副屏纯地图、BMS 悬浮窗、九号/极核稳定性优化等全部保留。）

## 在 GitHub 上编译（3 步）

1. 在 GitHub 新建一个**空仓库**（Private 或 Public 均可，Public 才能用免费的 macOS runner；Private 也会消耗 Actions 分钟数）。
2. 把本目录推上去：

   ```sh
   git remote add origin https://github.com/<你的用户名>/<仓库名>.git
   git push -u origin main
   ```

3. 打开仓库的 **Actions** 页面 → 左侧选 **“Build unsigned IPA (CarWithin 1.2.0 + iOS 16 fix)”** → 右上角 **Run workflow** → 选 `main` → Run。
   等 5–10 分钟构建完成后，在该次运行的 **Artifacts** 区域下载 `CarWithin-1.2.0-ios16fix-unsigned`（zip，解压得到 `CarWithin-1.2.0-ios16fix-unsigned.ipa`）。

> 工作流会自动从官方 v1.2.0 IPA 里取出 `certificate.p7b`、`leaf.cer`、`private.x963`
> 放到 `App/BundledIdentity/`，否则编出来的 App 没有 MFi 配件身份，本机 CarPlay 认证会失败。
> 这三个文件来自官方公开发布包，不随本仓库提交（`.gitignore` 已忽略）。

## 装到 iPhone 上

- 产物是 **未签名 IPA**，需自行签名安装（TrollStore（巨魔）/ 自签证书 + 爱思助手 / AltStore / Sideloadly 等）。
- 工作流固定 Bundle ID 为 `com.hanlinzhou.SameDeviceCarPlayPoC`（与官方一致）。覆盖升级时保持同一 Bundle ID 和签名配置，可保留设置与配对流。
- 系统要求 iOS/iPadOS 16.0+，已针对 **iOS 16.3** 的本机 CarPlay 会话做适配。

## 安装后如果首次不成功

按社区修复版作者的建议：

1. 启动本机 CarPlay 连接过程中**断开 Wi-Fi 再重新连上**一次；
2. 若画面仍不出，查看 App 内连接日志：移植的日志会显示「Bonjour 注册状态」「0x4301 参数」「已接受 RECORD」「时钟同步」「Pair-Verify 诊断」等信息，把日志贴出来即可进一步定位；
3. 也可到「设置 → 诊断与实验」里找实验开关（1.2.0 可能没有这一项，以实际界面为准）。

## 说明

- 本仓库修改仅用于个人设备维护学习；CarWithin 原项目为 AGPL-3.0-only，详见 `LICENSE`。
- 编译环境需要在 GitHub Actions 的 macOS runner 上完成，本地 Linux 无法验证编译；如果 Actions 构建报错，把报错日志发出来继续修。
