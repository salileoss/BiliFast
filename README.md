<div align="center">
  <img src="docs/icons/cat.png" width="140" height="140" alt="BiliFast 图标" />
  <h1>BiliFast</h1>
  <p><b>还是熟悉的味道，就是快了亿点点。</b></p>

  [![平台](https://img.shields.io/badge/%E5%B9%B3%E5%8F%B0-iPhone%20%7C%20iPad-black?style=flat-square&logo=apple)](#-安装)
  [![系统](https://img.shields.io/badge/%E7%B3%BB%E7%BB%9F-iOS%2026%2B-555555?style=flat-square)](#-安装)
  [![引擎](https://img.shields.io/badge/%E5%BC%95%E6%93%8E-BTR-fb7299?style=flat-square)](https://github.com/MrTangLuyao/Bilibili-thread-ripper)
  [![安装](https://img.shields.io/badge/%E5%AE%89%E8%A3%85-IPA-0D96F6?style=flat-square)](#-安装)

  [**安装**](#-安装) · [功能](#-功能) · [常见问题](#-常见问题) · [播放原理](#-播放原理) · [实测](#-实测) · [Releases](https://github.com/KaiC5504/BiliFast/releases)

  <!-- 截图都是我们自己的 App（Windows 版，未登录），不放官方 App 的截图。 -->
  <img src="docs/screenshots/home.png" width="15.5%" alt="首页" />
  <img src="docs/screenshots/video.png" width="15.5%" alt="视频页" />
  <img src="docs/screenshots/landscape.png" width="64.1%" alt="全屏" />
</div>

BiliFast 是一个从零开始写的第三方 B 站客户端，用 Flutter 开发，不是在官方 App 上打补丁。目标就两个：

- **界面和官方一样**：每个页面都对照官方 iPhone App 的截图和录屏做过像素级比对，图标、加载动画、占位图这些素材也直接取自官方 App，用起来没有适应成本。
- **播放更快**：内置 [Bilibili 线程撕裂者](https://github.com/MrTangLuyao/Bilibili-thread-ripper)（BTR）下载引擎的 Dart 移植版，视频分段同时从多个 CDN 节点拉取，播放用系统自带的 AVPlayer。

## 📦 安装

需要 iOS / iPadOS 26 及以上。到 [Releases](https://github.com/KaiC5504/BiliFast/releases) 下载最新的 IPA，用下面任一种方式安装（免费 Apple ID 签名的 App 每 7 天要续签一次）。

<details open>
<summary><b>SideStore（推荐，续签不用电脑）</b></summary>

1. 用电脑装好 SideStore（iOS 27 及以上可以按 [SideInstaller](https://github.com/FrizzleM/SideInstaller) 的步骤，不用电脑）
2. 从 App Store 下载 LocalDevVPN
3. 打开 LocalDevVPN，在 SideStore 的 My Apps 里点 +，选下载好的 IPA

续签：打开 LocalDevVPN，在 SideStore 里刷新。

</details>

<details>
<summary><b>电脑签名（Sideloadly / AltServer）</b></summary>

用 Sideloadly 或 AltServer 把 IPA 签名装到手机上。每 7 天用电脑重签一次；AltServer 开着、手机和电脑在同一 Wi-Fi 下会自动续签。

</details>

<details>
<summary><b>已有证书（付费开发者账号 / Feather）</b></summary>

用付费开发者账号，或 Feather 等签名工具里已有的证书签名安装，到证书过期前都不用管。

</details>

<details>
<summary><b>更新</b></summary>

在 SideStore、AltStore Classic 或 Feather 里添加源，之后新版本直接在里面更新：

```
https://github.com/KaiC5504/BiliFast/releases/latest/download/source.json
```

也可以下载新版 IPA，用同一种方式覆盖安装，数据会保留。每个版本的更新内容写在 Releases 里。

</details>

## ✨ 功能

### 播放
- [x] BTR 多节点并行下载，支持 4K、8K、真彩 HDR、杜比视界
- [x] 画中画，退出视频页也能继续播
- [x] 后台听视频：锁屏、切到后台继续播，锁屏上有封面、进度条和上一个 / 下一个，支持后台连播
- [x] 手势调节亮度、音量、进度，双击暂停，长按倍速
- [x] 清晰度、倍速、选集面板，播放结束页
- [x] 竖屏模式：上下滑切换视频，清屏，长按倍速可锁定；评论和简介在底部面板里看，视频不停
- [x] 按住进度条显示预览图
- [x] 视频章节：进度条上的章节点，全屏可打开章节列表跳转
- [x] Hi-Res 无损音质（大会员）
- [x] 记住播放进度，并同步到历史记录
- [x] 播放设置：详情页是否直接播放、直接全屏，流量下是否自动播放，竖屏视频用不用竖屏模式，全屏是否显示同时在看人数，是否优先 HDR

### 弹幕
- [x] 弹幕设置：字体大小（小窗、全屏、竖屏分开调）、不透明度、速度、显示区域、按类型屏蔽
- [x] 人像防挡：弹幕不挡人（视频本身支持才有）
- [x] 屏蔽词与账号同步
- [x] 当前弹幕列表，可点赞、屏蔽
- [x] 横屏、竖屏、小窗都能发弹幕，支持颜色和位置
- [x] 可选记住弹幕开关

### 视频页
- [x] 简介、标签、合集、分 P、相关推荐
- [x] 点赞、投币、收藏、不喜欢
- [x] 评论区：富文本、表情、图片、@、草稿
- [x] 点 UP 主头像弹出卡片，不打断播放

### 首页、动态、搜索
- [x] 官方推荐流，支持个性化推荐和不感兴趣，大卡片自动播放，可以关掉或默认静音
- [x] 每次刷新的视频数量可调
- [x] 热门
- [x] 动态：全部 / 视频、最常访问（正在直播的 UP 主排在最前）、图文、转发，视频自动播放，底栏显示新动态数
- [x] 搜索：热搜、搜索历史、联想词、综合筛选、用户

### 直播
- [x] 直播推荐、分区、我的关注正在直播
- [x] 直播间：弹幕、醒目留言、高能榜、大航海，发弹幕和表情，切换清晰度
- [x] 直播也能画中画、锁屏播放

### 消息
- [x] 回复与@、收到喜欢、新增粉丝，可直接回复、点赞
- [x] 私信聊天，发文字和表情，左滑置顶、删除
- [x] 一键已读、消息设置
- [x] 推送通知：点赞、评论、@、私信、关注的 UP 主更新，显示对方头像

### 我的
- [x] 个人数据、会员卡、常用入口
- [x] 装扮：首页、我的、底栏都会换成你穿戴的装扮
- [x] UP 主空间、个人空间（空间头图、收藏集视频）
- [x] 我的好友：关注、粉丝、搜索、取消关注、特别关注
- [x] 收藏夹、稍后再看（支持批量管理）、历史记录
- [x] 收藏夹、稍后再看连续播放：正序、倒序、随机，支持列表循环
- [x] 离线缓存：视频保存在本地，原视频下架也能看，弹幕一并保存；切到后台继续下载
- [x] 收藏夹一键缓存全部，也可以收藏后自动缓存（默认仅Wi-Fi）
- [x] 设置：播放、首页推荐、推送、BTR 加速与 CDN 节点、图片缓存
- [x] 应用图标：猫猫或小电视，随时切换
- [x] 深色模式：一键切换，也可以跟随系统
- [x] 液态玻璃底栏：底栏换成悬浮的玻璃样式，在 设置 → 界面设置 打开（默认关闭）
- [x] 自签安装：设置里显示签名到期时间，到期前一天提醒，有新版本会提示

### 计划中
- [ ] 番剧
- [ ] 完善 iPad 版

## ❓ 常见问题

<details>
<summary><b>和 BTR 是什么关系？</b></summary>

BiliFast 的下载引擎是从 BTR 移植过来的，在此基础上又做了提速；除此之外的部分都是我自己写的，和 BTR 原作者没有关系。遇到问题请在本仓库提 Issue。

</details>

<details>
<summary><b>登录安全吗？</b></summary>

登录走的是 B 站官方的登录页面，登录信息只保存在手机的钥匙串里。这个 App 没有自己的服务器，不会把数据发到别的地方。

</details>

<details>
<summary><b>为什么点「授权」会跳到官方 App？</b></summary>

个性化推荐、不感兴趣和「不喜欢」用的是官方 App 的接口，需要在官方 App 里确认授权。点「授权」后会跳转到官方 App，确认完再切回来就行。不授权也不影响使用，推荐会改用网页版的推荐流。

</details>

<details>
<summary><b>能和官方 App 同时安装吗？</b></summary>

可以，两者互不影响。

</details>

<details>
<summary><b>为什么不上 App Store 或 TestFlight？</b></summary>

TestFlight 公开测试被苹果拒了，第三方 B 站客户端过不了审，所以只能自签安装 IPA。

</details>

<details>
<summary><b>iPad 能用吗？</b></summary>

能装，但 iPad 版还在早期开发阶段：目前只适配了首页、视频页和全屏播放，其他页面暂时是 iPhone 布局拉宽，很多功能还没做完。

</details>

## ⚡ 播放原理

<p align="center">
  <img src="docs/diagrams/playback.svg" width="100%" alt="B 站 CDN 节点（多个同时）→ BTR 引擎（后台 isolate）→ 本地 HLS 服务（运行在手机上）→ AVPlayer（系统播放器：画中画、HDR、杜比视界）；引擎负责节点健康检测、失败重试、优先最快节点" />
</p>

引擎运行在独立的 isolate 里，所有视频页共用一个。对播放器来说，它拿到的只是一个普通的 HLS 流，所以画中画、HDR、杜比视界都和系统自带 App 表现一致。

## 🚀 实测

<p align="center">
  <img src="docs/speed/seek.svg" width="100%" alt="拖进度条：BiliFast 一般 3 秒接上，直连一般要 15 秒以上" />
</p>

## 🛠️ 开发

代码在 Windows 上编写和测试，iOS 版由 GitHub Actions 构建并发布 IPA。

- Flutter 3.47.7，用 [fvm](https://fvm.app) 管理版本：`fvm flutter test`、`fvm flutter analyze`
- `python scripts/gate.py` 一键跑完全部检查：引擎、App、工作流、Swift 语法检查，以及运行真实引擎的 Windows 版
- Windows 版会以 iPhone 尺寸的窗口运行，每次发版前都会在上面把改动过的按钮逐个点一遍
- 想提 PR：先看 [CONTRIBUTING.md](CONTRIBUTING.md)；命令和代码规范在 [AGENTS.md](AGENTS.md)，用 AI 写代码的话让它先读这个文件

`lib/` 是 App 本体；`packages/bili_core/` 是纯 Dart 代码，包括 API 客户端、BTR 引擎和本地 HLS 服务、弹幕、日志和业务逻辑。设计上的取舍记录在 `docs/` 里。

## 🔒 隐私

不收集任何数据，没有服务器、统计、广告或追踪。详见[隐私政策](docs/privacy.md)。

自签安装时：
- 每次启动、以及点「检查更新」时，会向 GitHub 查一次有没有新版本。GitHub 能看到你的 IP 地址，开发者收不到任何信息。
- 通知权限只用来在签名到期前一天提醒你，你同意后才会申请。

## 📜 许可证

代码以 [GPL-3.0](LICENSE) 发布：可以自由使用、修改和分发，但分发修改版时必须以 GPL-3.0 公开完整源码，并保留原作者的版权声明。修改版请勿使用 BiliFast 的名称和图标。

不在许可范围内：`assets/` 中取自哔哩哔哩官方 App 的素材，版权归哔哩哔哩所有。移植自线程撕裂者的引擎代码同时保留其 MIT 许可证（`packages/bili_core/lib/src/engine/LICENSE-BTR.txt`）。

## 📄 声明与致谢

本项目是非官方的个人项目，仅供学习交流和个人使用，与哔哩哔哩官方无关。App 使用你自己的账号访问 B 站的公开接口，不会绕过账号本身的权限。哔哩哔哩的名称、素材及内容版权归哔哩哔哩所有。

- [Bilibili 线程撕裂者](https://github.com/MrTangLuyao/Bilibili-thread-ripper)：下载引擎的来源，MIT 许可证，移植的代码中保留了原版权声明
- [PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus)：B 站接口行为的参考，部分官方素材也取自这里（见 `assets/README.md`），未使用其代码
- [lottie](https://pub.dev/packages/lottie)、[cupertino_http](https://pub.dev/packages/cupertino_http)、[pigeon](https://pub.dev/packages/pigeon) 以及 `pubspec.yaml` 中的其他依赖
