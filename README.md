# 自定义视频封面 · 个人 Windows 构建

基于 [Arke](https://github.com/Koimsurai/Arke) 的非官方修改版，仅供仓库所有者个人使用。上游版权为 Copyright (C) 2026 Koimsurai。参见上游 [LICENSE](https://github.com/Koimsurai/Arke/blob/main/LICENSE) 和 [NOTICE](https://github.com/Koimsurai/Arke/blob/main/NOTICE)。

## 下载和核验

打开 [私有 Releases](https://github.com/Mingcai-ui/arke-custom-cover/releases)，从同一条记录下载 arke.exe 和 SHA256SUMS.txt。不要在官方安装目录里直接替换文件。将两个文件放入独立目录，在该目录的 PowerShell 中执行以下检查。

```powershell
if ((Get-FileHash .\arke.exe).Hash -ne ((Get-Content .\SHA256SUMS.txt -Raw) -split '\s+')[0]) { throw '文件校验失败' }
```

此构建未签名。哈希只用于核对文件内容。自动化不修改本机安装，不启动程序。退出其他 Arke 实例后再手动试用，检查选帧、刷新后显示、重启后保留和恢复默认封面。

## 运行方式

在 [Actions](https://github.com/Mingcai-ui/arke-custom-cover/actions/workflows/cover.yml) 手动选择 Run workflow。每天北京时间 09:23 计划检查一次，GitHub 可能延迟调度。检查阶段读取上游最新正式版对应的提交及当前补丁 SHA256。两者均与最近一次完整发布一致时跳过 Windows 任务。工作流或脚本本身的改动不会触发同版本重编。

Windows 作业只读仓库，按确切提交检出源码。先对干净工作树应用补丁，再运行 arke-core 的 covers 测试和 x64 Release 编译。使用上游 rust-toolchain.toml 和 Cargo.lock，不需要本机安装 Rust。发布作业单独取得写权限，不执行下载的程序。失败时从 Actions 查看对应步骤，不会覆盖此前发布。Windows 构建可能消耗 GitHub Actions 额度。

## 维护

- 版本检查与补丁应用的入口为 scripts/resolve-build.ps1 和 scripts/prepare-source.ps1。分别调用 check-upstream.ps1 和 apply-cover.ps1，保留入口的 SHA、工作树和补丁检查。
- 若补丁与上游冲突，请在独立源码副本里适配并重新导出 patches/custom-cover.patch。提交前核对补丁内容，不能跳过失败的文件。
- 本地测试使用 PowerShell 7 运行 `pwsh -NoProfile -File tests/integration.ps1`。可附加 `-PatchedCheckout` 指向已应用并暂存补丁的独立测试仓库，以检查重复应用保护。
- 需要暂停时，在 Actions 中选择此工作流并使用 Disable workflow。此前的私有发布可继续下载。

## 验收记录

- 上游 v0.15.1 和 v0.15.2 的封面补丁均已验证。v0.15.2 适配了上游新的菜单命令表，并改用其本地化 `t!` 宏；工作流已完成测试、Release 编译并发布 `v0.15.2-cover.1`。原始补丁包含两处测试调整和本地验证说明，未公开发布。首次构建使用 Git 直接应用，后续脚本在同一上游生成相同 Git 树。
- 运行 `pwsh -NoProfile -File tests/check-upstream.tests.ps1` 可检查版本解析和失败处理。测试使用本机模拟响应。
- 补丁基线回归需要原始本地 Git 导入历史（27d0d36 和 eab7c64），环境变量 ARKE_SOURCE_REPO 可指定路径。测试依赖 H 盘和 Pester 3，使用 `Invoke-Pester -Script .\tests\apply-cover.tests.ps1`。云端构建无需该导入历史。

## 版本与回退

从 `v0.15.1-cover.1` 开始，发布标签包含官方版号和自定义修订号。官方版本不变时，新的补丁依次发布为 `-cover.2`、`-cover.3`。切换到新官方版本后修订号从 1 开始。发布说明中的 Build-Key 用于识别重复构建。早期使用长哈希标签的旧版仍可下载。

每版下载到独立文件夹，例如 `H:\ArkeBuild\releases\v0.15.1-cover.1-x64`。完全退出 Arke 后启动所需版本，不要替换旧目录里的程序。不同版本可能共享同一用户的设置和封面记录。

首个编号修订版在解码后读取 RGB32 行跨度，修复部分横屏和竖屏视频截帧错位。升级后会重新生成自定义缩略图缓存，保留已选时间点。
