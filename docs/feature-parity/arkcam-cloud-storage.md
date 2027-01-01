# ArkCam 绑定即我账号与共享云存储（iOS 客户端）跨端功能契约 v1

> 最新编辑时间：2026-12-31 21:28 (UTC-08:00)

## 1. 功能定位与边界
- 用户在 `ArkCam` 设置页绑定/登录即我账号后，共用即我账号云存储空间（普通 5GB / VIP 50GB / SVIP 100GB）。
- 支持：即我 App 扫码 / 相册识码一键授权、邮箱验证码登录、Sign in with Apple（按 provisioning 能力自动探测）、双路原片后台备份上云、一键释放本地空间（保留 ~40KB 双视角缩略图）、回忆库云合并、视频签名 URL 流式预览、按需回拉双路原片、彻底删除退配额。
- **跨端契约**：`/Users/tison/arkme/work/arkcam-jotmo-cloud-contract.md`（后端实现仓：`jotmo-files` + `jotmo-record`）。

## 2. 核心 DO NOTs（不可违背红线）
1. **未完整上云绝不删本地原片**：须逐槽核对 `rear`/`front`/`rear_live`/`front_live`/`rear_raw`/`front_raw` 全部 `phase == .upserted` 且 `fileAssetUID` 非空、`cloudTotalBytes > 0`，且若 `albumSaveMode != nil` 须 `AlbumSaveStore.receipt.phase == .saved`。
2. **释放 ≠ 损坏**：`LibraryDisk.load()` 必须识别 `cloud-sync.json` 中的 `offloaded`/`reclaiming` 标记并保留 `MemoryItem` 原片字段与 Live 时长元数据；启动时对账 `reclaiming` 崩溃残留态。
3. **相机取景期零打扰**：`cameraVisible == true || capturing == true || thermal >= .serious || pressure >= .serious` 期间立即取消在途云上传/下载，不派发新任务。
4. **双信封与严格 JSON**：`jotmo-backend` 校验 `code == 200`；`jotmo-record` 校验 `code == 0` 且严格解析（请求体禁传多余字段）；预签名对象存储 `PUT` 禁带 `Authorization: Bearer`。
5. **扩展隔离**：云模块文件均列于 `scripts/generate_project.rb` 的 `excluded`，共享文件入口全部用 `#if !CAM_CAPTURE_EXTENSION` 隔离。
6. **账号与代次隔离**：Keychain 仅存 `com.tison.dualcam.jotmo-session`（禁 iCloud 同步）；单飞刷新 join 路径必复核 `generation` 与 `userId`；退出/切环境立即清空 `remoteSlotURLs`；注销冷静期（`rest_days_cancel > 0`）禁自动备份与释放空间。

## 3. 关键源码锚点
- `Cam/JotmoCloudModels.swift`：环境域名（Release 默认 `PROD`，`ARKCAM_JOTMO_ENV=test` 或 DEBUG 开关切 `TEST`）、DTO、`ReclaimEligibility`、`CloudSyncSafety`。
- `Cam/JotmoAPIClient.swift`：双信封解码、预签名分片直传（禁 Bearer）。
- `Cam/JotmoAuthService.swift`：单飞刷新 `JotmoSessionCoordinator`、扫码/邮箱/Apple 登录、共享配额汇总（`legacy + record`）。
- `Cam/JotmoCloudSyncService.swift`：流式 SHA-256、≤8MB DirectPut / >8MB Multipart、`complete-upload` `processing` 轮询、`reclaiming` 启动对账、缩略图先验后删、云回忆合并与删除退配额。
- `Cam/JotmoAccountSettingsView.swift`：设置页账号/配额进度条/备份与释放控制台。
- `Cam/Memory.swift` / `Cam/MediaLibrary.swift`：`offloaded` 保留元数据 + `filePresence` 内存缓存避免 SwiftUI 主线程磁盘 `stat`。
- `Cam/CaptureScreen.swift` / `Cam/LibraryScreen.swift` / `Cam/MemoryDetailScreen.swift`：设置入口、护栏同步、云角标、流式视频预览、回拉原片与双删除选项。

## 4. 已知踩坑与核验项
- `prepare-upload` 必传 `storage_scheme: "c_blob_v1"` 与 `owner_namespace: "arkcam"`；`quota/usage` 必传 `{}`。
- `ThumbnailCache.decode` 对 `.jpg/.jpeg/.heic/.heif/.png` 统一走 `CGImageSource` 解码，避免视频释放后加载 `rear-thumb.jpg` 失败。
- 验收项：四 Target 编译全绿；`JotmoCloudTests` + `LocalizationTests` + `AlbumSaveStatusTests` 全绿；`TEST` 环境真机实测登录绑定、空间进度条、备份上传、释放本地空间、云端回看与 0 卡顿。
