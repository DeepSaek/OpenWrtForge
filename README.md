# OpenWrtForge

基于官方 **OpenWrt Release + ImageBuilder** 的 GitHub Actions 快速构建仓库。

## 为什么不用每次从零编译

官方 Release 已经编译好内核、基础系统与官方源软件包。本仓库采用 **ImageBuilder + 双层缓存** 的方式打包固件：

1. **ImageBuilder 压缩包缓存**（`.cache/ib`）：按 `version + target + subtarget` 命中缓存，免去重复下载。
2. **软件包缓存**（`.cache/dl`）：同时兼容 OpenWrt 25.12+ 的 `apk` 与 24.10 及更早版本的 `opkg`。新增插件时只下载增量包。
3. **后续扩展路线**：如果后续需要加入官方源没有的第三方插件，只需引入 **OpenWrt SDK** 单独编译并缓存对应 `.apk` / `.ipk`，再放入 `custom-packages/` 由 ImageBuilder 统一打包，依然无需从零编译完整源码。

## 目录说明

- `config/target.env`：版本策略（默认 `latest` 自动拉取最新正式 Release）、目标架构与 Profile、`PKG_ARCH`、根分区大小及默认 `root` 密码（当前公开设为 `@DeepSaek`）。
- `config/packages.txt`：需要追加或移除的软件包（每行一个，`-pkg` 表示移除默认包）。
- `config/external-releases.txt`：每次构建自动拉取的最新外部 GitHub Release 预编译包来源（默认集成 `fw876/helloworld` 与 `jerrykuku/luci-theme-argon` 最新版，支持 `pin` 强制锁定外部版本）。
- `config/external-apk-feeds.txt`：每次构建自动从外部 APK 源拉取并缓存的预编译包（默认集成 `iStore` 商店生态：`luci-app-store`、`taskd`、`luci-app-quickstart` 等）。
- `config/disabled-services.txt`：首启默认禁用的服务列表。
- `files/`：覆盖到固件根文件系统的配置与脚本（默认包含 `files/etc/uci-defaults/99-custom-defaults`：旁路由模式 `10.10.10.100/24`、网关 `10.10.10.1`、阿里 DNS `223.5.5.5`/`223.6.6.6`、关闭 LAN DHCPv4/v6/RA、开启 LAN 动态伪装与 MSS 钳制、时区 `Asia/Shanghai`、简体中文及 Argon 主题）。
- 密码覆盖方式：默认读取 `config/target.env` 中的 `ROOT_PASSWORD`；若配置了同名 GitHub Actions Secret，会优先使用 Secret。
- `custom-packages/`：第三方或自编 `.apk` / `.ipk` 包存放目录。
- `scripts/resolve.sh`：自动解析最新正式版 Release、ImageBuilder 下载地址、包格式/架构与外部 Release tag（兼容 `.tar.zst` 与 `.tar.xz`）。
- `scripts/fetch-external-packages.sh`：拉取并缓存外部 GitHub Release 中匹配当前架构的预编译包。
- `scripts/build.sh`：校验下载、挂载缓存、打包固件（`x86/64` 自动输出 `ext4`/`squashfs` 的 `.img.gz`、`.qcow2`、`.vdi`、`.vhdx`、`.vmdk`、`ISO` 与 `rootfs.cpio.gz` 并刷新 `sha256sums`）并输出构建摘要。

## 使用方式

- 触发方式：推送 `config/`、`files/`、`custom-packages/`、`scripts/` 或工作流文件的改动到 `main` 分支自动构建、每天定时 `cron: 0 20 * * *`（UTC）构建，也支持在 GitHub Actions 页面手动触发 `Build OpenWrt`。
- 构建完成后默认直接发布至 GitHub Releases（标签格式 `vYYYY.MM.DD`，同日重跑自动覆盖更新该标签），产物文件名保持当前仓库命名，Release 说明与旧版仓库一致；避免重复上传 Artifacts。
- 手动触发时可通过 `publish_release` 开关决定发布位置：关闭后改为上传至 Actions Artifacts（保留 14 天）。
