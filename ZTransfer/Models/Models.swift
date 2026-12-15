import Foundation
import Photos
import UIKit
import ImageIO

/// 版本号统一从 Bundle 读(v5.4:杜绝日志/侧栏/关于页写死旧版本号)
enum AppVersion {
    static var marketing: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }
}


/// 边拍边传偏好:严格按品牌隔离。索尼页打开的边拍/连 RAW
/// 绝不带到尼康,反之亦然;有线/无线只在同一品牌内共用。
/// 两品牌启动都默认关,只有用户本次为该品牌手动打开才激活。
enum TetherPreferences {
    static func initialEnabled(for brand: CameraBrand) -> Bool { false }

    static func enabled(for brand: CameraBrand) -> Bool {
        UserDefaults.standard.bool(forKey: "tetherEnabled.\(brand.rawValue)")
    }
    static func setEnabled(_ enabled: Bool, for brand: CameraBrand) {
        UserDefaults.standard.set(enabled,
                                  forKey: "tetherEnabled.\(brand.rawValue)")
    }
    static func includeRAW(for brand: CameraBrand) -> Bool {
        let key = "tetherIncludeRAW.\(brand.rawValue)"
        if UserDefaults.standard.object(forKey: key) == nil {
            // 旧版共用键只作首次迁移读,不再写回共用键。
            return UserDefaults.standard.bool(forKey: "tetherIncludeRAW")
        }
        return UserDefaults.standard.bool(forKey: key)
    }
    static func setIncludeRAW(_ includeRAW: Bool, for brand: CameraBrand) {
        UserDefaults.standard.set(includeRAW,
                                  forKey: "tetherIncludeRAW.\(brand.rawValue)")
    }
}

/// 相机品牌(v4):首页切换并持久化;云创风格库两品牌共用。
enum CameraBrand: String, CaseIterable, Identifiable {
    case nikon
    case sony
    var id: String { rawValue }
    var displayName: String { self == .nikon ? "Nikon 尼康" : "Sony 索尼" }
    var shortName: String { self == .nikon ? "Nikon" : "Sony" }
    /// 无线默认 IP:尼康热点网关多为 192.168.1.1;
    /// 索尼 Wi-Fi Direct / 智能手机直连时相机固定为 192.168.122.1
    /// (经路由器接入 PC Remote 时 IP 由路由器分配,需在相机上查看后手填)。
    var defaultHost: String { self == .nikon ? "192.168.1.1" : "192.168.122.1" }
    var hostStorageKey: String { self == .nikon ? "cameraHostNikon" : "cameraHostSony" }
    var defaultModelText: String { self == .nikon ? "Nikon Z 系列" : "Sony α 系列" }

    static var persisted: CameraBrand {
        CameraBrand(rawValue: UserDefaults.standard.string(forKey: "cameraBrand") ?? "") ?? .nikon
    }

    /// 实际机身品牌:只认设备证据,不认用户所选品牌页。
    /// 证据顺序:厂家名 > 型号代码 > 型号串里的品牌词。
    /// 型号代码优先于品牌词,是为了纠正「Sony Z_6_2」这类
    /// 旧版把所选品牌拼到另一品牌型号前的错误标签;
    /// 识别不出返回 nil,调用方才可退回所选品牌。
    static func inferred(manufacturer: String = "",
                         model: String) -> CameraBrand? {
        let maker = manufacturer.uppercased()
        if maker.contains("NIKON") { return .nikon }
        if maker.contains("SONY") { return .sony }
        let compact = model.lowercased()
            .filter { $0.isLetter || $0.isNumber }
        // 索尼型号代码(先于尼康 Z 判断:ZV-E 不是尼康 Z)
        let sonyCodes = ["ilce", "ilme", "ilx", "zve", "zv1", "dscrx"]
        if sonyCodes.contains(where: { compact.contains($0) }) {
            return .sony
        }
        // 尼康 Z 全系(含 Z_6_2 / Z 6_2 下划线形态)
        let nikonZ = ["z9", "z8", "z7", "z6", "z5", "zf", "z30",
                      "z50", "zfc", "zr"]
        if nikonZ.contains(where: { compact.contains($0) }) {
            return .nikon
        }
        if compact.contains("nikon") { return .nikon }
        if compact.contains("sony") || compact.contains("alpha") {
            return .sony
        }
        // 索尼显示名:a1/a9/a7/a7r/a7s/a7c/a6100…a6700(词首)
        let sonyDisplay = ["a1", "a9", "a7", "a61", "a62", "a63",
                           "a64", "a65", "a66", "a67"]
        if sonyDisplay.contains(where: { compact.hasPrefix($0) }) {
            return .sony
        }
        return nil
    }
}

/// 照片日期分组(v5):只有三个按钮——「最近 / 其次 / 全部」。
/// 按拍摄日期的自然日分组(与今天无关):最近 = 最新拍摄日那一组,
/// 其次 = 最近三个拍摄日,全部 = 不限。旧版按「今天/最近1天/1个月内」
/// 过滤,卡里最新照片是几个月前时直接显示为空,故改为相对分组。
/// case 名 lastDay 保留是为了兼容已持久化的旧 rawValue 与其它页面引用,
/// 语义已是「最近一组」;新代码请用 .recent / .recentThree。
enum DateRangeFilter: String, CaseIterable, Identifiable {
    case lastDay
    case recentThree
    case all
    var id: String { rawValue }
    /// 最近一组(最新拍摄日)
    static var recent: DateRangeFilter { .lastDay }
    var label: String {
        switch self {
        case .lastDay: return "最近"
        case .recentThree: return "其次"
        case .all: return "全部"
        }
    }
    var subtitle: String {
        switch self {
        case .lastDay: return "最新一天"
        case .recentThree: return "最近三天"
        case .all: return "全部照片"
        }
    }
    /// 保留的拍摄日组数(nil = 全部)
    var groupLimit: Int? {
        switch self {
        case .lastDay: return 1
        case .recentThree: return 3
        case .all: return nil
        }
    }
    /// 兼容旧调用:分组过滤没有固定截止时刻,一律返回 nil。
    /// 真正的过滤走 CameraDateGrouping.filtered(_:range:)。
    func cutoff(now: Date = Date()) -> Date? { nil }
    /// 兼容旧调用:单文件无法判断所属组次,一律保留,由分组过滤统一裁剪。
    func includes(_ date: Date?, now: Date = Date()) -> Bool { true }
    static var persisted: DateRangeFilter {
        // 旧 rawValue(today/lastMonth/last3Months)落到默认「最近」
        DateRangeFilter(rawValue: UserDefaults.standard.string(forKey: "dateRangeFilter") ?? "") ?? .lastDay
    }
}

/// 按拍摄自然日分组:网格组头、最近/其次裁剪共用。
enum CameraDateGrouping {
    struct Group: Identifiable {
        /// 自然日 00:00;无日期组为 nil
        let day: Date?
        var items: [CameraFileItem]
        var id: String { day.map { String(Int($0.timeIntervalSince1970)) } ?? "unknown" }
        var title: String {
            guard let day else { return "日期未知" }
            let calendar = Calendar.current
            if calendar.isDateInToday(day) { return "今天 · \(Self.dayFormatter.string(from: day))" }
            if calendar.isDateInYesterday(day) { return "昨天 · \(Self.dayFormatter.string(from: day))" }
            return Self.dayFormatter.string(from: day)
        }
        private static let dayFormatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy年M月d日 EEEE"
            return f
        }()
    }

    static func dayKey(for date: Date?) -> Date? {
        date.map { Calendar.current.startOfDay(for: $0) }
    }

    /// 输入应为最新在前;组按最新日在前,无日期组殿后,组内保持输入顺序。
    static func groups(from items: [CameraFileItem]) -> [Group] {
        var order: [Date] = []
        var byDay: [Date: [CameraFileItem]] = [:]
        var unknown: [CameraFileItem] = []
        for item in items {
            if let day = dayKey(for: item.date) {
                if byDay[day] == nil { order.append(day) }
                byDay[day, default: []].append(item)
            } else {
                unknown.append(item)
            }
        }
        var result = order.sorted(by: >).map { Group(day: $0, items: byDay[$0] ?? []) }
        if !unknown.isEmpty { result.append(Group(day: nil, items: unknown)) }
        return result
    }

    /// 按「最近/其次/全部」裁剪。无日期文件只在「全部」出现;
    /// 若一个有日期的文件都没有,则原样返回,避免整页空白。
    static func filtered(_ items: [CameraFileItem], range: DateRangeFilter) -> [CameraFileItem] {
        guard let limit = range.groupLimit else { return items }
        let datedDays = Set(items.compactMap { dayKey(for: $0.date) })
        guard !datedDays.isEmpty else { return items }
        let keptDays = Set(datedDays.sorted(by: >).prefix(limit))
        return items.filter { item in
            guard let day = dayKey(for: item.date) else { return false }
            return keptDays.contains(day)
        }
    }
}

/// 相机上的一个文件(有线/无线共用展示模型)
struct CameraFileItem: Identifiable, Equatable {
    let id: String          // 唯一键:无线用 handle,有线用文件名+大小
    let name: String
    let sizeBytes: Int64    // 未知时为 -1
    let date: Date?
    let handle: UInt32?     // 无线 PTP object handle;有线为 nil

    var sizeText: String {
        guard sizeBytes >= 0 else { return "大小未知" }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var dateText: String {
        guard let date else { return "" }
        return Self.dateFormatter.string(from: date)
    }

    /// 小写扩展名,如 "nef" / "jpg" / "mov";无扩展名时为空串
    var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    /// 角标文案:大写扩展名,最多 4 个字符,如 NEF / JPG / MOV / JPEG
    var badge: String {
        let ext = fileExtension
        guard !ext.isEmpty else { return "文件" }
        return String(ext.uppercased().prefix(4))
    }

    var isVideo: Bool {
        ["mov", "mp4", "m4v", "avi", "mkv"].contains(fileExtension)
    }

    var isRAW: Bool {
        ["nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf", "rw2"].contains(fileExtension)
    }

    /// 跨连接方式稳定的去重键(导入台账用):文件名+大小
    var dedupeKey: String {
        "\(name)|\(sizeBytes)"
    }

    /// 身份键(v5.8):文件名+大小+拍摄时间。边拍边传/删除判定用它,
    /// 不用 PTP 句柄——删图后相机可能重排/复用句柄,旧照片会以新
    /// 句柄出现,按句柄判定会把旧照片误判成新拍自动导入。
    var identityKey: String {
        let stamp = date.map { Int($0.timeIntervalSince1970) } ?? 0
        return "\(name)|\(sizeBytes)|\(stamp)"
    }
}

/// 一次下载的结果
struct TransferResult: Equatable {
    let fileName: String
    let bytes: Int64
    let seconds: Double
    let savedPath: String

    var megabytesPerSecond: Double {
        guard seconds > 0 else { return 0 }
        return Double(bytes) / 1_000_000.0 / seconds
    }

    var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "\(fileName) · \(size) · \(String(format: "%.1f", seconds)) 秒 · \(String(format: "%.1f", megabytesPerSecond)) MB/s"
    }
}

enum LinkState: Equatable {
    case idle
    case searching
    case connecting
    case connected
    case transferring
    case failed(String)

    var text: String {
        switch self {
        case .idle: return "未连接"
        case .searching: return "搜索中…"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .transferring: return "传输中…"
        case .failed(let msg): return "失败:\(msg)"
        }
    }
}

/// 连接流程的细粒度阶段(UI 步骤指示用,有线/无线共用)
enum ConnectionStage: Equatable {
    case idle
    case searching
    case waitingHotspot
    case connectingTCP
    case handshake
    case openingSession
    case listing(done: Int, total: Int)
    case ready
    case transferring
    case failed(String)

    var text: String {
        switch self {
        case .idle: return "未连接"
        case .searching: return "搜索中…"
        case .waitingHotspot: return "等待连接相机热点…"
        case .connectingTCP: return "正在连接相机…"
        case .handshake: return "正在握手…"
        case .openingSession: return "正在打开会话…"
        case .listing(let done, let total):
            if total > 0 { return "正在读取 \(done)/\(total)…" }
            return done > 0 ? "已读取 \(done) 张…" : "正在读取文件列表…"
        case .ready: return "已就绪"
        case .transferring: return "传输中…"
        case .failed(let msg): return "失败:\(msg)"
        }
    }

    var isBusy: Bool {
        switch self {
        case .idle, .ready, .failed:
            return false
        case .searching, .waitingHotspot, .connectingTCP, .handshake,
             .openingSession, .listing, .transferring:
            return true
        }
    }
}

/// 一批导入的结果汇总
struct ImportSummary: Equatable {
    var imported = 0
    var skipped = 0
    var failed = 0

    var text: String {
        skipped > 0
            ? "导入完成:成功 \(imported) 个,未重复导入 \(skipped) 个,失败 \(failed) 个"
            : "导入完成:成功 \(imported) 个,失败 \(failed) 个"
    }
}

/// 下载保存目录:App 的 Documents/ZTransfer(可在「文件」App 里看到)
enum SaveLocation {
    static func directory() throws -> URL {
        let docs = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let dir = docs.appendingPathComponent("ZTransfer", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 若同名文件已存在,自动加后缀,绝不覆盖已有照片
    static func uniqueURL(for fileName: String) throws -> URL {
        uniqueURL(in: try directory(), for: fileName)
    }

    static func uniqueURL(for item: CameraFileItem) throws -> URL {
        try uniqueURL(for: item.name)
    }

    /// 预览/中转用的临时文件:temporaryDirectory/ZTransferPreview,同样不覆盖同名文件
    static func tempURL(for fileName: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZTransferPreview", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return uniqueURL(in: dir, for: fileName)
    }

    static func tempURL(for item: CameraFileItem) throws -> URL {
        try tempURL(for: item.name)
    }

    /// 预览原图缓存:同一文件(文件名+大小)固定路径,预览下载一次后
    /// 导入直接复用,不再重复下载。文件大小与相机报告一致才算有效。
    static func cachedPreviewURL(for item: CameraFileItem) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZTransferPreviewCache", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = (item.name as NSString).deletingPathExtension
        let ext = (item.name as NSString).pathExtension
        let safeBase = base.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_"
        }
        let name = ext.isEmpty
            ? "\(String(safeBase))_\(item.sizeBytes)"
            : "\(String(safeBase))_\(item.sizeBytes).\(ext)"
        return dir.appendingPathComponent(name)
    }

    /// 缓存文件是否完整(存在且大小与相机报告一致;大小未知时只看存在且非空)
    static func isCompleteCache(_ url: URL, for item: CameraFileItem) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0
        else { return false }
        return item.sizeBytes <= 0 || size == item.sizeBytes
    }

    /// Documents/ZTransfer 里已保留的原图(图片文件),按修改时间新→旧
    static func importedPhotoURLs() -> [URL] {
        guard let dir = try? directory(),
              let urls = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles])
        else { return [] }

        let imageExtensions: Set<String> = [
            "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff",
            "nef", "nrw", "dng", "webp", "gif", "arw", "srf", "sr2", "hif"
        ]
        // 修改时间每文件只取一次:此前排序比较器里反复
        // resourceValues(O(n log n) 次 stat),文件多时极慢。
        return urls
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .map { url in
                (url: url,
                 date: (try? url.resourceValues(
                     forKeys: [.contentModificationDateKey]))?
                     .contentModificationDate ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
            .map(\.url)
    }

    private static func uniqueURL(in dir: URL, for fileName: String) -> URL {
        var candidate = dir.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var index = 1
        while true {
            let name = ext.isEmpty ? "\(base)_\(index)" : "\(base)_\(index).\(ext)"
            candidate = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }
}

/// 已导入台账:记住导入过的文件(dedupeKey)。只在确认存入相册后标记;
/// 再次导入必须由用户在弹窗确认,绝不静默跳过。
enum ImportLedger {
    private static let defaultsKey = "ztransfer.importedKeys.v2"
    /// 内存缓存:网格每格渲染都查台账,不能每格都读一遍 UserDefaults 数组
    private static var cachedKeys: Set<String>?
    private static let lock = NSLock()

    static func isImported(_ item: CameraFileItem) -> Bool {
        // 1.33:文件名+大小与文件名+大小+拍摄时间双键判定,
        // 任一命中即已导入(不同路径读到的大小/时间字段
        // 有差异时也不漏判,边拍绝不重传手动导入过的)
        let keys = storedKeys()
        return keys.contains(item.dedupeKey)
            || keys.contains(item.identityKey)
    }

    static func markImported(_ item: CameraFileItem) {
        lock.lock()
        var keys = cachedKeys ?? Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        keys.insert(item.dedupeKey)
        keys.insert(item.identityKey)
        cachedKeys = keys
        lock.unlock()
        UserDefaults.standard.set(Array(keys), forKey: defaultsKey)
    }

    private static func storedKeys() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKeys { return cachedKeys }
        let keys = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
        cachedKeys = keys
        return keys
    }
}

/// 保存到系统相册(只申请「添加」权限,不读相册)
enum PhotoLibraryImporter {

    /// 把本地文件存入相册;视频按视频资源存,照片按照片资源存,保留原文件名与拍摄时间
    static func save(fileURL: URL, item: CameraFileItem) async throws {
        try await ensureAuthorized()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = item.name
            options.shouldMoveFile = false
            request.addResource(
                with: item.isVideo ? .video : .photo,
                fileURL: fileURL,
                options: options)
            if let date = item.date {
                request.creationDate = date
            }
        }
    }

    /// 把 JPEG 数据存入相册(配方导出用)
    static func saveJPEG(data: Data, filename: String) async throws {
        try await ensureAuthorized()
        let lower = filename.lowercased()
        let finalName = (lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg"))
            ? filename
            : filename + ".jpg"
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = finalName
            options.shouldMoveFile = false
            request.addResource(with: .photo, data: data, options: options)
        }
    }

    /// 正式版 1.0 直达修图:把原图存入系统相册专属相册「影调即传」,
    /// 供像素蛋糕/Lightroom 打开后从该相册导入(iOS 不允许把文件
    /// 直接塞进其他 App 沙盒,也无公开带文件 URL scheme)。
    /// 需要 readWrite 权限才能查找/创建相册;用户只给 limited 时
    /// 退回只存相册(不进专属相册)并如实返回 albumName=nil。
    /// 返回 (成功张数, 相册名或 nil)。原文件仍保留在 Documents。
    static func saveToDedicatedAlbum(fileURLs: [URL]) async throws -> (saved: Int, albumName: String?) {
        let albumTitle = "影调即传"
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "ZTransfer.PhotoLibrary", code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "未获得相册权限,无法把原图存入「影调即传」相册。请在「设置 → 隐私与安全性 → 照片」中允许本 App 访问照片后重试。原图已保留在本 App 的 Documents/ZTransfer 文件夹。"])
        }
        var album: PHAssetCollection? = nil
        if status == .authorized {
            album = fetchAlbum(titled: albumTitle)
            if album == nil {
                var placeholder: PHObjectPlaceholder?
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCollectionChangeRequest
                        .creationRequestForAssetCollection(withTitle: albumTitle)
                    placeholder = request.placeholderForCreatedAssetCollection
                }
                if let placeholder {
                    album = PHAssetCollection.fetchAssetCollections(
                        withLocalIdentifiers: [placeholder.localIdentifier],
                        options: nil).firstObject
                }
            }
        }
        var saved = 0
        for url in fileURLs {
            let ext = url.pathExtension.lowercased()
            let isVideo = ["mov", "mp4", "m4v"].contains(ext)
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = url.lastPathComponent
                    options.shouldMoveFile = false
                    request.addResource(with: isVideo ? .video : .photo,
                                        fileURL: url, options: options)
                    if let album,
                       let placeholder = request.placeholderForCreatedAsset,
                       let albumRequest = PHAssetCollectionChangeRequest(for: album) {
                        albumRequest.addAssets([placeholder] as NSArray)
                    }
                }
                saved += 1
            } catch {
                // 单张失败不拖垮整批;调用方按 saved 数如实提示
                continue
            }
        }
        return (saved, album == nil ? nil : albumTitle)
    }

    private static func fetchAlbum(titled title: String) -> PHAssetCollection? {
        let result = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .albumRegular, options: nil)
        var found: PHAssetCollection?
        result.enumerateObjects { collection, _, stop in
            if collection.localizedTitle == title {
                found = collection
                stop.pointee = true
            }
        }
        return found
    }

    private static func ensureAuthorized() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "ZTransfer.PhotoLibrary",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "未获得相册添加权限,请在「设置」中允许本 App 添加照片后重试。"])
        }
    }
}

/// 用 ImageIO 生成降采样图片(不整图解码进内存;NEF 走内嵌预览/RAW 解码均由 ImageIO 处理)
enum ImageDownscaler {

    static func image(fromFile url: URL, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    static func image(fromData data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    /// 全分辨率解码(导出用,绝不降采样):取原始像素并按 EXIF 方向转正。
    /// JPEG/HEIF/PNG 为原始尺寸;RAW(NEF/ARW)取决于 iOS 解码器,
    /// 可能返回内嵌预览尺寸——调用方应展示实际导出尺寸,不冒充传感器分辨率。
    static func fullResolutionImage(fromData data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return fullResolutionImage(from: source)
    }

    static func fullResolutionImage(fromFile url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return fullResolutionImage(from: source)
    }

    private static func fullResolutionImage(from source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateImageAtIndex(
            source, 0, options as CFDictionary)
        else { return nil }
        let orientation = exifOrientation(from: source)
        return UIImage(cgImage: cgImage, scale: 1,
                       orientation: uiOrientation(forExif: orientation))
    }

    /// 原始文件的像素尺寸(已按方向校正宽高)与 EXIF 方向;读不到返回 nil
    static func pixelSize(fromData data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return pixelSize(from: source)
    }

    static func pixelSize(fromFile url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return pixelSize(from: source)
    }

    private static func pixelSize(from source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0
        else { return nil }
        // EXIF 方向 5...8 表示宽高互换
        if (5...8).contains(exifOrientation(from: source)) {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }

    static func exifOrientation(from source: CGImageSource) -> Int {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let value = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
              (1...8).contains(value)
        else { return 1 }
        return value
    }

    /// EXIF 方向(1...8)→ UIImage.Orientation(两套编号顺序不同,不能直接 rawValue 转换)
    static func uiOrientation(forExif exif: Int) -> UIImage.Orientation {
        switch exif {
        case 2: return .upMirrored
        case 3: return .down
        case 4: return .downMirrored
        case 5: return .leftMirrored
        case 6: return .right
        case 7: return .rightMirrored
        case 8: return .left
        default: return .up
        }
    }

    /// EXIF 方向(1...8)→ CIImage.oriented(forExifOrientation:) 直接吃 EXIF 编号
    static func exifOrientation(forUI orientation: UIImage.Orientation) -> Int32 {
        switch orientation {
        case .up: return 1
        case .upMirrored: return 2
        case .down: return 3
        case .downMirrored: return 4
        case .leftMirrored: return 5
        case .right: return 6
        case .rightMirrored: return 7
        case .left: return 8
        @unknown default: return 1
        }
    }

    private static func thumbnail(from source: CGImageSource, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}


/// 云创导出编码(v4):原始像素尺寸、JPEG 质量 0.97、保留 EXIF。
/// 像素已转正(方向烘焙进像素),故方向标签写 1,避免相册再转一次;
/// 其余 EXIF/TIFF/GPS 字段原样保留,像素宽高更新为实际导出尺寸。
enum JPEGExportEncoder {
    struct Result {
        let data: Data
        let width: Int
        let height: Int
        var sizeText: String {
            "\(width)×\(height) · " +
                ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        }
    }

    /// image 必须是已转正(orientation == .up)的全分辨率图;
    /// originalData/originalURL 提供要保留的 EXIF(可为 nil,如示例图)。
    static func encode(image: UIImage, originalData: Data?, originalURL: URL?) -> Result? {
        guard let cgImage = image.cgImage else { return nil }
        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.97
        ]
        if let original = originalProperties(data: originalData, url: originalURL) {
            for (key, value) in original where key != kCGImageDestinationLossyCompressionQuality {
                properties[key] = value
            }
        }
        // 像素已转正:方向标签归 1;宽高写实际值
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImagePropertyPixelWidth] = cgImage.width
        properties[kCGImagePropertyPixelHeight] = cgImage.height
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = cgImage.width
            exif[kCGImagePropertyExifPixelYDimension] = cgImage.height
            properties[kCGImagePropertyExifDictionary] = exif
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return Result(data: output as Data, width: cgImage.width, height: cgImage.height)
    }

    private static func originalProperties(data: Data?, url: URL?) -> [CFString: Any]? {
        let source: CGImageSource?
        if let data {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else if let url {
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        } else {
            source = nil
        }
        guard let source,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        return props
    }
}

// MARK: - 内嵌 JPEG 提取(索尼缩略图兜底,build 20)
//
// 背景:A7M4 实测列表/大图预览正常,但 GetThumb 全部失败
// (索尼 PC远程/内容传输模式下 GetThumb 可能不支持或返回非 JPEG)。
// 兜底:分片读文件头部(256KB→1MB),从中提取内嵌 JPEG:
// - JPG:EXIF APP1 的 IFD1 缩略图(JPEGInterchangeFormat),或
//   MPF/其它内嵌 JPEG 流;
// - ARW(TIFF 结构):各 IFD/SubIFD 指向的内嵌预览 JPEG;
// - 通用扫描:找完整的 FFD8…FFD9 流并实际解码校验,取最大者。
// 都找不到时,JPG 头部截断数据作为最后手段返回(由调用方降采样
// 校验,解不出则判失败)。尼康不走此路径(GetThumb 原样)。
enum EmbeddedJPEGExtractor {

    struct Result {
        let data: Data
        /// 路径说明(日志用):EXIF缩略图 / 内嵌预览JPEG / JPEG头部截断
        let path: String
        /// JPEG 流在原始数据中的 SOI 偏移(GetThumb 带索尼头时 > 0)
        var soiOffset: Int = 0
    }

    static func extract(from data: Data, fileName: String) -> Result? {
        guard data.count > 1024 else { return nil }
        let ext = (fileName as NSString).pathExtension.lowercased()
        // 1) EXIF/TIFF 结构化定位(最准)
        if let thumb = structuredThumbnail(from: data), isDecodable(thumb) {
            return Result(data: thumb, path: "EXIF/TIFF内嵌缩略图(\(thumb.count)字节)")
        }
        // 2) 通用扫描完整内嵌 JPEG 流(跳过文件头主图 SOI),取最大可解码者
        var best: Data?
        for candidate in embeddedJPEGStreams(in: data) where candidate.count > 4096 {
            if best == nil || candidate.count > (best?.count ?? 0) {
                if isDecodable(candidate) { best = candidate }
            }
        }
        if let best {
            return Result(data: best,
                          path: "内嵌预览JPEG(\(best.count)字节)")
        }
        // 2b) 内嵌预览流超出头部块(ARW 大预览常见):截到块尾,
        // ImageIO 多能解出大部分,缩略图够用;解码校验不过则放弃
        let bytes = [UInt8](data)
        var soi = 2
        var truncatedBest: Data?
        while soi + 2 < bytes.count {
            if bytes[soi] == 0xFF, bytes[soi + 1] == 0xD8, bytes[soi + 2] == 0xFF,
               bytes.count - soi > 65_536 {
                let slice = Data(bytes[soi..<bytes.count])
                if truncatedBest == nil || slice.count > (truncatedBest?.count ?? 0) {
                    truncatedBest = slice
                }
            }
            soi += 1
        }
        if let truncatedBest, isDecodable(truncatedBest) {
            return Result(data: truncatedBest,
                          path: "内嵌预览JPEG(头部截断,\(truncatedBest.count)字节)")
        }
        // 3) JPG 本体已完整在头部块内(小文件):直接用
        if ["jpg", "jpeg"].contains(ext), isJPEGStart(data),
           let eoi = lastEOI(in: data), eoi + 2 >= data.count - 64 {
            return Result(data: data, path: "JPEG本体完整(\(data.count)字节)")
        }
        return nil
    }

    /// 最后手段:JPG 头部截断数据(ImageIO 可能解出上半部分)。
    /// 单独成函数,调用方只在读满 1MB 仍无内嵌图时使用并校验解码。
    static func truncatedJPEGHead(from data: Data, fileName: String) -> Result? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard ["jpg", "jpeg"].contains(ext), isJPEGStart(data), data.count > 8192
        else { return nil }
        return Result(data: data, path: "JPEG头部截断降采样(\(data.count)字节)")
    }

    static func isJPEGStart(_ data: Data) -> Bool {
        data.count >= 3
            && data[data.startIndex] == 0xFF
            && data[data.startIndex + 1] == 0xD8
            && data[data.startIndex + 2] == 0xFF
    }

    /// 前 count 字节的十六进制(诊断日志用,如索尼 GetThumb 的头)
    static func hexPrefix(_ data: Data, count: Int = 16) -> String {
        data.prefix(count).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// 第一个 JPEG SOI(FF D8 FF)的偏移;找不到返回 nil
    static func firstJPEGSOIOffset(in data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= 3 else { return nil }
        for i in 0...(bytes.count - 3) {
            if bytes[i] == 0xFF, bytes[i + 1] == 0xD8, bytes[i + 2] == 0xFF {
                return i
            }
        }
        return nil
    }

    /// 从任意载荷里提取一条完整 JPEG 流(build 30)。
    /// 背景:A7M5 实测 GetThumb 返回 116568 字节(JPG)/ 65075 字节
    /// (ARW),旧版只认「数据以 FFD8FF 开头」判非 JPEG 全失败——
    /// 索尼载荷疑似带厂商头/前缀,JPEG 流在偏移 > 0 处。
    /// 做法:逐个扫描 SOI 候选(上限 16 个,防熵数据里假 SOI 刷屏),
    /// 每个候选依次试「首个 EOI 收尾 / 末个 EOI 收尾 / 到数据尾
    /// (截断)」三种切法——首个 EOI 可能是主图 EXIF 里内嵌缩略图
    /// 的 EOI(切出来解不出),末个 EOI 才是主图收尾;每种切法都用
    /// UIImage + ImageIO 降采样双重校验解码,第一条解得出的返回。
    static func extractJPEGStream(from data: Data) -> Result? {
        let bytes = [UInt8](data)
        guard bytes.count > 512 else { return nil }
        var soiOffsets: [Int] = []
        var i = 0
        while i + 2 < bytes.count, soiOffsets.count < 16 {
            if bytes[i] == 0xFF, bytes[i + 1] == 0xD8, bytes[i + 2] == 0xFF {
                soiOffsets.append(i)
            }
            i += 1
        }
        for soi in soiOffsets {
            var eoiEnds: [Int] = []
            var j = soi + 2
            var firstEOIEnd: Int?
            var lastEOIEnd: Int?
            while j + 1 < bytes.count {
                if bytes[j] == 0xFF, bytes[j + 1] == 0xD9 {
                    if firstEOIEnd == nil { firstEOIEnd = j + 2 }
                    lastEOIEnd = j + 2
                }
                j += 1
            }
            if let firstEOIEnd { eoiEnds.append(firstEOIEnd) }
            if let lastEOIEnd, lastEOIEnd != firstEOIEnd {
                eoiEnds.append(lastEOIEnd)
            }
            eoiEnds.append(bytes.count)
            var triedEnds: Set<Int> = []
            for end in eoiEnds where end - soi >= 512 && triedEnds.insert(end).inserted {
                let slice = Data(bytes[soi..<end])
                if UIImage(data: slice) != nil, isDecodable(slice) {
                    return Result(
                        data: slice,
                        path: "JPEG流提取(SOI偏移\(soi),\(slice.count)字节)",
                        soiOffset: soi)
                }
            }
        }
        return nil
    }

    private static func isDecodable(_ data: Data) -> Bool {
        ImageDownscaler.image(fromData: data, maxPixel: 96) != nil
    }

    private static func lastEOI(in data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }
        var i = bytes.count - 2
        while i >= 0 {
            if bytes[i] == 0xFF, bytes[i + 1] == 0xD9 { return i }
            i -= 1
        }
        return nil
    }

    /// 扫描完整 JPEG 流:SOI(FFD8FF)在偏移>0 处,EOI(FFD9)收尾。
    /// 内嵌缩略图/预览通常是独立完整流;主图扫描数据里偶然出现的
    /// FFD8FF 极少且解码校验会过滤。
    private static func embeddedJPEGStreams(in data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var results: [Data] = []
        var i = 2
        while i + 2 < bytes.count {
            if bytes[i] == 0xFF, bytes[i + 1] == 0xD8, bytes[i + 2] == 0xFF {
                // 找此流的 EOI
                var j = i + 2
                var end: Int?
                while j + 1 < bytes.count {
                    if bytes[j] == 0xFF, bytes[j + 1] == 0xD9 { end = j + 2; break }
                    j += 1
                }
                if let end {
                    results.append(Data(bytes[i..<end]))
                    i = end
                    continue
                } else {
                    break // 后面没有完整流了
                }
            }
            i += 1
        }
        return results
    }

    /// 结构化定位:JPG 走 EXIF APP1→TIFF;ARW 本身即 TIFF。
    /// 遍历 IFD 链与 SubIFD,收集 JPEGInterchangeFormat(0x0201)
    /// +Length(0x0202)指向的 JPEG,取最大者。
    private static func structuredThumbnail(from data: Data) -> Data? {
        let bytes = [UInt8](data)
        var tiffStart: Int?
        if isJPEGStart(data) {
            // 找 APP1 Exif 段:FF E1 [len] "Exif\0\0" TIFF...
            var i = 2
            while i + 4 < bytes.count {
                guard bytes[i] == 0xFF else { break }
                let marker = bytes[i + 1]
                if marker == 0xDA { break } // SOS:扫描数据开始
                let length = Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
                guard length >= 2, i + 2 + length <= bytes.count else { break }
                if marker == 0xE1, i + 10 < bytes.count,
                   Array(bytes[(i + 4)..<(i + 10)]) == [0x45, 0x78, 0x69, 0x66, 0x00, 0x00] {
                    tiffStart = i + 10
                    break
                }
                i += 2 + length
            }
        } else if bytes.count > 8,
                  (Array(bytes[0..<4]) == [0x49, 0x49, 0x2A, 0x00]
                   || Array(bytes[0..<4]) == [0x4D, 0x4D, 0x00, 0x2A]) {
            tiffStart = 0
        }
        guard let base = tiffStart, base + 8 <= bytes.count else { return nil }
        let littleEndian = bytes[base] == 0x49
        func u16(_ offset: Int) -> Int? {
            guard offset + 2 <= bytes.count else { return nil }
            return littleEndian
                ? Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
                : Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
        }
        func u32(_ offset: Int) -> Int? {
            guard offset + 4 <= bytes.count else { return nil }
            return littleEndian
                ? Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
                    | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
                : Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                    | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
        }
        guard let firstIFD = u32(base + 4) else { return nil }
        var candidates: [Data] = []
        var visited: Set<Int> = []
        var queue: [Int] = [firstIFD]
        while !queue.isEmpty {
            let ifdOffset = queue.removeFirst()
            guard ifdOffset > 0, visited.insert(ifdOffset).inserted,
                  let count = u16(base + ifdOffset), count <= 512
            else { continue }
            var jpegOffset: Int?
            var jpegLength: Int?
            for entry in 0..<count {
                let e = base + ifdOffset + 2 + entry * 12
                guard e + 12 <= bytes.count, let tag = u16(e),
                      let type = u16(e + 2), let valueCount = u32(e + 4)
                else { continue }
                // 值字段:小值内联,大值是偏移;这里只需 LONG/SHORT 单值
                let value: Int? = {
                    if type == 4, valueCount == 1 { return u32(e + 8) }       // LONG
                    if type == 3, valueCount == 1 { return u16(e + 8) }       // SHORT
                    if type == 4, valueCount > 1 { return u32(e + 8) }        // 偏移数组首址
                    return nil
                }()
                switch tag {
                case 0x0201: jpegOffset = value          // JPEGInterchangeFormat
                case 0x0202: jpegLength = value          // JPEGInterchangeFormatLength
                case 0x014A:                              // SubIFDs
                    if let v = value {
                        if valueCount == 1 {
                            queue.append(v)
                        } else if valueCount <= 8 {
                            for k in 0..<valueCount {
                                if let sub = u32(base + v + k * 4) { queue.append(sub) }
                            }
                        }
                    }
                default: break
                }
            }
            if let offset = jpegOffset, let length = jpegLength,
               offset > 0, length > 4096,
               base + offset + length <= bytes.count {
                let slice = Data(bytes[(base + offset)..<(base + offset + length)])
                if isJPEGStart(slice) { candidates.append(slice) }
            }
            // IFD 链下一页
            let nextPos = base + ifdOffset + 2 + count * 12
            if let next = u32(nextPos), next > 0 { queue.append(next) }
        }
        return candidates.max(by: { $0.count < $1.count })
    }
}
