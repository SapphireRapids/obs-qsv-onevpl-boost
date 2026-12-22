# Changelog

## [OBS 33.0.3 / oneVPL 2.17.0] - 2026-12-22

### 中文

#### 适配

- 构建目标升级到 **OBS Studio 33.0.3**（commit `f2aa9ce69caa7239ef26660b5889de4f53d9880e`）与 **oneVPL v2.17.0**。
- 插件安装布局切换到 OBS 33 的新第三方插件结构：`plugins/obs-qsvonevpl/` 与 `plugins/obs-qsvonevpl/data/locale/`。
- 非 portable 安装位置为 `C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\`；portable 模式为 `<OBS 目录>\plugins\obs-qsvonevpl\`。
- `libvpl.dll` 随插件一起打包并安装，不再依赖 OBS 安装目录内的旧版运行时。
- FFmpeg 头文件使用 `release/8.1` 分支（8.1.4），与 OBS 33 预编译依赖一致。

#### 构建脚本

- `scripts/Setup-Local-Build.ps1`：默认版本改为 OBS 33.0.3 / oneVPL v2.17.0；增加 OBS commit 校验、克隆重试与下载兜底、依赖哈希校验。
- `scripts/Build-Local.ps1`：增加 MSVC 工具集自动选择（`v143,version=14.44` 或回退 `v145,version=14.52`）与 `-Toolset` 参数；增加陈旧 CMake 缓存清理；使用 `--parallel` 编译。
- 新增 `scripts/Install-And-SmokeTest.ps1`：安装到 ProgramData 新目录、打包 `release\obs-qsvonevpl-obs33.0.3-onevpl2.17.0.zip`、启动 OBS 冒烟并写入 `release\smoke-result.json`。

#### 已知限制

- OBS 启动日志中 HEVC、AV1 的 VPL warm-up 为 OK，但 H264、VP9 报 `Init failed`；四个编码器均已注册，尚未进行实际录制/推流验证。
- GitHub Actions 工作流已同步到 OBS 33.0.3 / oneVPL v2.17.0，但尚未在 GitHub runner 上验证通过。
- 未打 tag、未创建 GitHub Release。

### English

#### Adaptation

- Build target updated to **OBS Studio 33.0.3** (commit `f2aa9ce69caa7239ef26660b5889de4f53d9880e`) and **oneVPL v2.17.0**.
- Plugin installation layout switched to the OBS 33 third-party plugin structure: `plugins/obs-qsvonevpl/` and `plugins/obs-qsvonevpl/data/locale/`.
- Non-portable install path: `C:\ProgramData\obs-studio\plugins\obs-qsvonevpl\`; portable: `<OBS folder>\plugins\obs-qsvonevpl\`.
- `libvpl.dll` is packaged and installed alongside the plugin instead of relying on an old runtime in the OBS directory.
- FFmpeg headers use the `release/8.1` branch (8.1.4), matching OBS 33's prebuilt dependencies.

#### Build scripts

- `scripts/Setup-Local-Build.ps1`: defaults changed to OBS 33.0.3 / oneVPL v2.17.0; added OBS commit verification, clone retries and download fallbacks, and dependency hash checks.
- `scripts/Build-Local.ps1`: added MSVC toolset auto-selection (`v143,version=14.44`, falling back to `v145,version=14.52`) and a `-Toolset` override; stale CMake cache cleanup; `--parallel` builds.
- Added `scripts/Install-And-SmokeTest.ps1`: installs into the new ProgramData layout, builds `release\obs-qsvonevpl-obs33.0.3-onevpl2.17.0.zip`, runs an OBS startup smoke test and writes `release\smoke-result.json`.

#### Known limitations

- In the OBS startup log, HEVC and AV1 VPL warm-up report OK, while H264 and VP9 report `Init failed`; all four encoders are registered, but actual recording/streaming has not been tested yet.
- GitHub Actions workflows are updated to OBS 33.0.3 / oneVPL v2.17.0 but have not yet been verified on a GitHub runner.
- No tag or GitHub Release has been created.
