# ArkCam 功能与体验契约索引 v2

> 最新编辑时间：2026-12-31 22:39 (UTC-08:00)

| Spec | 说明 | 核心入口 |
| --- | --- | --- |
| [thermal-and-60hz-preview-perf.md](./thermal-and-60hz-preview-perf.md) | 60Hz 整除取景、发热门控、硬件实况缩放与多素材浏览顺滑度 | `Cam/DualCamera.swift`, `Cam/CaptureEnergy.swift`, `Cam/LivePhotoBuffer.swift`, `Cam/ThumbnailCache.swift`, `Cam/MemoryFilmstrip.swift` |
| [arkcam-cloud-storage.md](./arkcam-cloud-storage.md) | 绑定即我账号、共享云存储空间、原片备份上云、安全释放本地与云端回看 | `Cam/JotmoAuthService.swift`, `Cam/JotmoCloudSyncService.swift`, `Cam/JotmoAccountSettingsView.swift` |
