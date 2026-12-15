# 影调即传 Android 1.4（Nikon / Sony）

尼康 / 索尼相机传图 App 的 Android 正式版 1.4，与 iOS 版 `nikon-transfer-app` 功能对齐。
蓝白配色，图标为批准的 s&n 素描图标（由 `icon-approved.webp` 生成 adaptive icon + 各密度 mipmap）。
关于页：由 bo&Evelyn 制作，QQ （已移除）。

> **状态：已真实编译打包并通过 aapt/apksigner 验证，未经真机/相机实测。**
> 协议逻辑与预设参数移植自已实测的 iOS 版；Sony 无线、USB 有线、删除、边拍边传均为
> 按 PTP 规范实现。连不上相机时把 App 内日志页全文发给 Evelyn 定位。

## 成品

- APK：`~/workspace/影调即传-Android-1.4.apk`（release 签名，versionName 1.4 / versionCode 4，
  minSdk 26 Android 8.0，target/compileSdk 35）
- 签名：`release.keystore`（项目根目录，alias `ztransfer`，密码通过环境变量提供（不在仓库中），
  CN=bo&Evelyn；可用环境变量 `ZT_KEYSTORE` / `ZT_KEYSTORE_PASSWORD` / `ZT_KEY_ALIAS` /
  `ZT_KEY_PASSWORD` 覆盖）。**后续版本必须用同一 keystore 才能覆盖升级，请妥善保管。**

## 功能

六个标签页：连接 / 照片 / 云创 / 边拍边传 / 日志 / 关于。手机 + 平板自适应：
网格列数按屏宽计算、横竖屏自动重排、大屏云创双栏（左预览+控制、右风格网格）、
连接/关于页大屏限宽居中。

### 连接
- 无线 PTP/IP：相机开 Wi-Fi 热点，手机加入热点后连接（尼康默认 `192.168.1.1`，
  索尼默认 `192.168.122.1`，端口 15740，IP 可改并记住；切换品牌 IP 自动同步，
  旧版残留的对方品牌默认 IP 会被纠正）。20 秒心跳探活，断线诚实提示；
  无线意外断线自动重连最多 2 次（间隔 6 秒，点断开取消，传输中断不自动重连）。
- **鸿蒙/Android 热点绑定（1.2）**：相机热点无互联网，系统默认走移动数据是
  「连上热点却连不上相机」的主因。连接时用 ConnectivityManager
  requestNetwork（TRANSPORT_WIFI 且移除 INTERNET/VALIDATED 要求）绑定
  Wi-Fi 网络（bindProcessToNetwork + 每 socket bindSocket），失败自动退回
  未绑定并写日志。候选地址依次试：输入 IP（若是对方品牌默认则优先网关/
  品牌默认）→ 网关 → DHCP → 品牌默认 → SSDP 发现 → 对方默认，逐个写日志。
- **无线自动发现与确诊（1.4，与 iOS 同步并按 A7M5 实测扩展）**：连接先做发现再正式连接。
  品牌默认地址（索尼 `192.168.122.1` / 尼康 `192.168.1.1`）**每次都探 15740/22/8080 三端口**；
  候选含输入 IP、网关、DHCP、本机子网 `.1/.2/.254`（含 /16 边沿：A7M5 热点给手机
  `192.168.0.4/16`、`192.168.0.1` 全端口超时时，`192.168.0.1/.2/.254` 与同属 /16 的
  `192.168.122.1` 都会全端口探测）、ARP 邻居表（`/proc/net/arp` + `ip neigh`，探测后复读）、
  SSDP/mDNS（socket 绑定 Wi-Fi 网络+本机地址，M-SEARCH 发组播与子网广播，ST 含索尼
  ScalarWebAPI）。日志记录全部 Android 网络与系统接口（地址/前缀/路由/DNS/DHCP）及逐端口
  结果（通/拒绝/超时，22 端口读 SSH banner）。确诊分型：22 通+15740 不通=索尼访问认证
  （A7M5 等固定开启、无法关闭，15740 只在 SSH 隧道内）；8080 通+15740 不通=智能手机连接
  模式。连接页索尼区有「访问身份验证信息」用户名/密码栏（相机 MENU→网络→网络选项→
  访问身份验证信息查看，只存本机、不写日志）；**本版只做检测+引导+保存，尚不能建立 SSH
  隧道**（离线构建无 SSH 库），固定认证机型无线请先用 USB 有线。
- USB 有线 PTP：数据线 + OTG，系统弹窗授 USB 权限；连接模式设 PTP/相机控制。
  无线与有线不要同时连。1.2 全面防崩：权限 PendingIntent 改显式包名
  （隐式可变 PendingIntent 在 Android 14+/鸿蒙会抛 SecurityException 崩溃）、
  广播接收器导出+权限校验、拔线广播、openDevice/claimInterface/bulkTransfer
  异常全部转错误提示、传输中关闭延后到传输结束（防原生崩溃）。
- 崩溃日志：未捕获异常写入内部存储，下次启动在日志页顶部显示并弹窗提示，
  清空日志同时清除。
- 索尼 SDIO（1.1 新增，修 a7 IV 无线 GetStorageIDs 返回 0x2013
  StoreNotAvailable）：无线依次 SDIO_OpenSession 0x9210（session=1，
  FunctionMode=2，失败退 1，再退标准 OpenSession）→ SDIO_Connect 0x9201
  阶段 1、2 → SDIO_GetExtDeviceInfo 0x9202（0x012C，失败重跑阶段 1、2 改
  0x00C8）→ SDIO_Connect 阶段 3 → SDIO_SetContentsTransferMode 0x9212
  (2, 1, 0) → GetStorageIDs（0x2013 时 1 秒间隔重试，最多 6 次）。有线 USB
  索尼走同一序列但跳过 SDIO_OpenSession（先标准 OpenSession）。每步都写日志；
  相机以响应码拒绝某步时记日志继续，传输层超时/断线仍立即失败。尼康路径不变。
- 索尼全系适配（1.2）：a1/a1 II、a9/a9 II/a9 III、a7~a7 V、a7R~a7R V、
  a7S~a7S III、a7C/a7C II/a7CR、a6000~a6700、ZV-E10/E10 II/E1、FX2/FX3/FX30
  型号识别（ILCE/ILME/ZV 代码 + 未来机型通用解析）；按世代调整 SDIO 顺序
  （老机型 FunctionMode 1 优先 + GetExtDeviceInfo 0x00C8 优先，新机型
  FunctionMode 2 + 0x012C 优先，另一版本自动重试）。Android 无机身图素材，
  型号映射用于连接页相机名显示。
- A7M4 fw3.02 无线 GetStorageIDs 返回空（1.2）：空列表与 0x2013 同样轮询
  约 30 秒（退避 1/1/2/2/3/3/5 秒），期间轮换 SetContentsTransferMode
  参数 (1,1,0)→Connect 阶段3+(2,0,0)→(1,0,0)，每步写日志；SDIO 全部被拒
  的老机型轮询缩短为约 8 秒。
- 索尼缩略图兜底（1.2，有线+无线全系）：GetThumb 失败/空时用
  GetPartialObject 读文件头，解析 EXIF/TIFF 内嵌 JPEG 预览
  （0x0201/0x0202 或 strip 预览，含 ARW SubIFD），提取后缓存；全程写日志。

### 照片
- 日期分组只有三组：**最近**（最新拍摄日）/ **其次**（最近三个拍摄日）/ **全部**，
  按拍摄自然日分组（与今天无关）；扫描中逐张列出，越过目标组后连续 30 个旧文件早停。
- 手势：单击勾选、双击放大预览、长按菜单。
- 导入所选到系统相册 `Pictures/影调即传`（MediaStore），进度 + 速度显示；
  已导入的再次导入时会弹窗选择「跳过已导入 / 全部重新导入」。
- 长按菜单：导入到**像素蛋糕**（`com.xiangtian.pixcake`）/ **Lightroom**
  （`com.adobe.lrmobile`）——下载原图到缓存后用 `ACTION_SEND(_MULTIPLE)` +
  `setPackage` 直达，未安装时自动降级系统分享；也可分享到其他应用、导入相册、
  **删除相机中的照片**（DeleteObject 0x100B，二次确认，逐个执行并报告成败）。

### 云创
- 99 款内置风格（尼康云创 54 / 富士 14 / 柯达 10 / 松下 9 / 经典 12），点选套用，
  强度与颗粒独立滑杆，**颗粒默认 0**；示例图或从相册选图，原图分辨率导出 JPEG
  （质量 97，保留 EXIF）到 `Pictures/影调即传`。参数化复刻，非官方 NP3/LUT 文件。

### 边拍边传
- 先连相机（USB 最稳）再开开关：开启时卡内已有文件定为基线不传，之后每 8 秒轮询，
  新拍照片自动导入相册并出现在已导入列表（持久保存，重启不丢）；长按已导入照片
  可直达像素蛋糕 / Lightroom。开启期间屏幕常亮；手动断开会自动关闭，意外断线保持待命，
  重连后继续（断线期间拍的也会补传）。

### 日志
- 连接/握手/列文件/导入/删除/边拍边传全记录，可复制/分享。出问题发日志全文。

## 构建

环境：JDK 17 + Android SDK（platform 35、build-tools 35.0.0）+ Gradle 8.7
（工程已带 `gradlew`）。Android Studio 打开本目录直接 Run / Build APK 即可；
命令行：`./gradlew assembleRelease`，产物 `app/build/outputs/apk/release/`。

本机离线工具链在 `~/workspace/android-toolchain/`（JDK/Gradle/SDK/本地 Maven 仓库），
`build.sh assembleRelease` 一键构建。注意该环境下 Gradle 必须进程内运行
（`--no-daemon` 且不传 `-Dorg.gradle.jvmargs`，否则 daemon socket 被拦截），
且 `/tmp` 只有 512M，Gradle home 与 tmpdir 都放在 workspace 内。

版本：minSdk 26、target/compileSdk 35、单模块、Kotlin + Views/RecyclerView
（不用 Compose），依赖仅 RecyclerView + AndroidX Core。无协程：PTP 阻塞 I/O
跑后台线程，命令通道公平锁串行化。

## 已知限制

- 未经真机/相机实测（构建环境无设备）：Sony 无线/有线、USB PTP、删除、边拍边传
  轮询节奏均按规范实现，菜单入口/IP/遍历行为因机型而异，日志是定位依据。
- 边拍边传轮询为整卡重扫（ObjectInfo 逐个读），卡里文件很多时每轮较慢；
  导入失败的新照片不会自动重试（仍在照片页可手动导入）。
- RAW（NEF/ARW）预览显示相机内嵌缩略图；导入/发送的是 RAW 原文件。
  Android 8–9（API 26–28）导入走旧存储路径，已导入列表不记录（无 MediaStore URI），
  边拍边传列表在旧系统上为空，但照片本身正常进相册。
- 日期分组早停假设相机句柄顺序≈拍摄顺序（尼康实测如此）；顺序不同的机型
  「最近/其次」可能少列，「全部」不受影响。
- 去重台账键为文件名+大小：同名同大小的不同照片会被误判已导入（概率极低），
  导入时弹窗可选择全部重新导入绕过。

## 工程结构

```
app/src/main/java/com/evelyn/ztransfer/
  MainActivity.kt        六页 UI（连接/照片/云创/边拍边传/日志/关于），自适应布局，
                         长按菜单（像素蛋糕/Lightroom 直达、删除确认）、QQ 关于页
  UiAdapters.kt          照片网格（单击/双击/长按手势）/ 风格网格 / 已导入网格，蓝白主题
  CameraManager.kt       连接管理：递归列文件+日期分组早停、缩略图队列、批量导入、
                         删除相机文件、下载到缓存供发送、边拍边传轮询、心跳断线、去重
  Models.kt              品牌/日期分组/文件模型、导入台账、已导入列表、MediaStore 保存
  LogStore.kt            诊断日志
  ptp/Ptp.kt             PTP 共享层：操作码（含 DeleteObject）、数据集解析、传输接口
  ptp/PtpIpClient.kt     无线 PTP/IP（双通道握手、流式下载、串行命令门）
  ptp/UsbPtpClient.kt    USB bulk PTP（容器分相、权限由 UI 层处理）
  ptp/WifiNetwork.kt     热点绑定、全接口日志、ARP、接口绑定 SSDP/mDNS
  ptp/CameraDiscovery.kt 无线发现/确诊（候选、15740/22/8080 探测、SSH 引导）
  recipes/Recipes.kt     99 款预设数据（移植自 iOS BuiltInRecipes.swift）
  recipes/RecipeEngine.kt 32³ LUT 引擎（公式移植自 iOS）
app/src/main/assets/sample_photo.jpg   示例图（彩虹湖畔，与 iOS 版相同）
app/src/main/res/        主题/颜色/s&n 图标/USB 设备过滤（尼康 0x04B0、索尼 0x054C）/FileProvider 路径
release.keystore         正式签名密钥（alias ztransfer，见上）
```

## 1.6 分享版（versionCode 6）
- 移除关于页 QQ 联系方式；无预填索尼用户名/密码/指纹，首次启动凭据为空。相机品牌默认 IP 为通用默认值保留。bo&Evelyn 署名保留。
