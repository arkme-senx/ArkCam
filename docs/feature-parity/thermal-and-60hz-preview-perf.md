# 双摄 60Hz 整除取景、发热门控与多素材顺滑度契约 v2

> 最新编辑时间：2026-12-31 22:15 (UTC-08:00)

## 1. DO NOTs（严禁事项）
1. **严禁使用无法整除 60Hz 的预览帧率（如 `24 fps`、`22 fps`）作为常态或热降级取景档位**：标准版 iPhone 15 / 16 等固定 60Hz 屏幕无 ProMotion VRR，非整除帧率会产生持续 `2:3` 拍频抖动（33.3ms 与 50ms 交替），肉眼感知为取景微卡顿。所有负载档位 `frameRate` 必须同时整除 `60` 与 `120`（`30 / 20 / 15 / 12`）。
2. **严禁在纯静态拍照取景（`!videoMode && !liveBufferingEnabled && !recording`）时开启 `.recording` 视频前瞻防抖或常驻激活 `AVAudioSession(.playAndRecord)`**：双路 `1920×1440` `.standard` 视频防抖会常驻多帧前瞻缓存与 GPU 形变并增加 ~120ms 跟手延迟；常驻麦克风会唤醒多麦波束成形 DSP 与 43Hz 采集回调。
3. **严禁在双摄取景器前台激活期间（`cameraVisible == true`）抢跑重型合成导出（视频 / 实况照片 / ≥24MP 合成）**：重型 `AVAssetExportSession` 与双路 `AVCaptureMultiCamSession` 叠加会瞬间打满 ISP + GPU + 编码器引发严重发热掉帧。
4. **严禁在 `cam.capture` 串行采集队列对 1920×1440 相机 IOSurface 强跑 CPU 软缩放，或修改/降级双路原片承诺规格**。
5. **严禁在 `MemoryFilmstrip` 快速惯性滑动途经每个单元格时同步触发 `AVPlayer` 重建与 `4096px` 双路原片解码**。

## 2. 交互与调度边界
- **取景帧率与热恢复滞回**：
  - `CameraLoadPolicy.plan`：`normal=30fps`、`fair=20fps`、`serious=15fps`、`critical/shutdown=12fps`；
  - 降温恢复采用单步 18s 驻留逐级回升（`critical → serious → fair → normal`），防止温度边界抖动造成帧率反复重配顿挫。
- **视频防抖与音频按需门控**：
  - 实况照片开启（`liveBufferingEnabled == true`）、录像模式（`captureVideoMode == true`）或录像/QuickTake 进行中保持视频防抖与音频采集，确保实况动态片段与录像成片防抖、音画质量零回退；
  - QuickTake 结束后保留 `8s` 麦克风释放宽限期，兼顾连续快录与待机降耗。
- **相册自动保存机会式排空**：
  - `CaptureWorkScheduler` 默认取景静默窗口为 `3.0s`；取景可见且温度/负载均为常态时仅允许轻量 12MP 静态照片静默落相册；
  - 视频、实况照片与高像素合成在进入「我们的回忆」、进入「设置」或主 App 切入后台（先通过 `beginBackgroundTask` 获取有效后台预算且剩余时间 `≥ 10s`，连续多项共享同一任务直至排空）后自动全速排空；取景页仅在实际写盘/导出时转动进度菊花，推迟等待期间仅显示静态待存角标，回忆列表状态如实展示「离开取景或进入回忆后继续保存」。
- **多素材回忆库与回看**：
  - `ThumbnailCache` 使用零堆分配 `Darwin.fstatat` 纳秒级签名校验 + `Caches/CamThumbnailsV1` 磁盘缩略图持久化（启动 + 会话内每累计新增 8MB 写入自动后台淘汰至 36MB）+ 后台即时位图解压（`kCGImageSourceShouldCacheImmediately`）；
  - `MemoryCard` 主图与 30% 小窗分别按 `640px` / `240px` 分桶加载；
  - `MemoryFilmstrip` 滑动中实时更新高亮边框，停稳（85ms 去抖或减速结束）及点击时才提交详情切换；`MemoryDetailScreen`（含单路/残缺视频回退帧）先秒显 `640px` 预览图、停稳 90ms 后再升级 `4096px` 原图。

## 3. 核心源码锚点
- [Cam/DualCamera.swift](../../Cam/DualCamera.swift)：`CameraLoadPolicy`、`CameraStabilizationPolicy.requiresVideoStabilization`、热滞回恢复、按需麦克风生命周期。
- [Cam/CaptureEnergy.swift](../../Cam/CaptureEnergy.swift) & [Cam/CaptureWorkScheduler.swift](../../Cam/CaptureWorkScheduler.swift)：取景期重型导出准入门控与 3.0s 静默窗口。
- [Cam/LivePhotoBuffer.swift](../../Cam/LivePhotoBuffer.swift)：`VTPixelTransferSession` 硬件媒体引擎零 CPU 拷贝缩放（带 `vImage` 兜底）。
- [Cam/ThumbnailCache.swift](../../Cam/ThumbnailCache.swift)、[Cam/LibraryScreen.swift](../../Cam/LibraryScreen.swift)、[Cam/MemoryFilmstrip.swift](../../Cam/MemoryFilmstrip.swift)、[Cam/MemoryDetailScreen.swift](../../Cam/MemoryDetailScreen.swift)：磁盘缩略图缓存、双视角分档降采样与胶片条滑动去抖。
- [Cam/CaptureScreen.swift](../../Cam/CaptureScreen.swift) & [Cam/CameraLevel.swift](../../Cam/CameraLevel.swift)：录像计时器独立子树、小窗拖拽 15Hz 合并同步、20Hz 水平仪与按需超时。

## 4. 典型踩坑记录
- 锁屏扩展 `CamCapture` 开启了 `APPLICATION_EXTENSION_API_ONLY = YES`，任何涉及 `UIApplication.shared`（如 `backgroundTimeRemaining`）的代码必须包裹在 `#if !CAM_CAPTURE_EXTENSION` 内。
- `CamUITests` 明确验证录像期间水平仪仍可见，因此水平仪优化仅降采样率至 20Hz 并消除隐藏态轮询，不可在录像时直接隐藏。

## 5. 验收检查项
- [ ] `Cam`、`CamCapture`、`CamControls`、`CamTests` 全目标编译与单测 100% 通过。
- [ ] 所有热压力档位预览帧率均严格整除 `60` 与 `120`。
- [ ] 物理真机实测双摄取景、连拍、录像、回忆网格滚动与胶片条快滑顺滑，且 `hang_ledger.db` 0 未闭环卡顿。
