import Foundation
import Combine
import UIKit
import SwiftUI

/// 已导入记录(边拍边传 + 手动导入共用):照片页左侧「已导入」列表数据源。
/// 记录持久化到 Documents/ZTransfer/imported-records.json;
/// localPath 指向保留在 App 内的原图副本(导入时 keepOriginals),
/// 供长按菜单直接分享到像素蛋糕 / Lightroom,无需重新从相机下载。
struct ImportedRecord: Identifiable, Codable, Equatable {
    var id: String            // dedupeKey(文件名|大小)
    var name: String
    var sizeBytes: Int64
    var captureDate: Date?
    var importedAt: Date
    var localPath: String     // 空串 = 无本地副本(只存了相册)
    var source: String        // 有线 / 无线

    var localURL: URL? {
        guard !localPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: localPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    var isVideo: Bool {
        ["mov", "mp4", "m4v"].contains((name as NSString).pathExtension.lowercased())
    }
    var isRAW: Bool {
        ["nef", "nrw", "cr2", "cr3", "arw", "dng", "raf", "orf", "rw2"]
            .contains((name as NSString).pathExtension.lowercased())
    }
    var badge: String {
        String((name as NSString).pathExtension.uppercased().prefix(4))
    }
    var importedTimeText: String {
        // 静态 formatter:此前每格每次渲染都新建 DateFormatter
        // (已知昂贵),已导入网格滚动/重绘时主线程反复分配。
        Self.timeFormatter.string(from: importedAt)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()
}

final class TetherStore: ObservableObject {
    static let shared = TetherStore()
    private static let saveQueue = DispatchQueue(
        label: "ztransfer.tetherstore.save", qos: .utility)

    @Published private(set) var records: [ImportedRecord] = []
    private var thumbCache: [String: UIImage] = [:]
    private var thumbInFlight: Set<String> = []
    /// 磁盘记录是否已载入。载入完成前 save() 只记 pendingSave,
    /// 绝不把「还没读完的空/部分列表」写回覆盖磁盘上的完整记录。
    private var didLoad = false
    private var pendingSave = false

    private var storeURL: URL? {
        let docs = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        return docs?.appendingPathComponent("ZTransfer/imported-records.json")
    }

    /// init 必须廉价:此前在这里同步 Data(contentsOf:) + JSON 解码,
    /// 且 TetherStore.shared 在 App @StateObject 初始化时就触发——
    /// 文件大/磁盘慢时直接堵在首帧之前(白屏)。改为后台读取,
    /// 主线程合并发布;载入期间的新增记录优先,不被旧数据覆盖。
    private init() {
        let url = storeURL
        Task.detached(priority: .utility) { [weak self] in
            var decoded: [ImportedRecord] = []
            if let url,
               let data = try? Data(contentsOf: url),
               let value = try? JSONDecoder().decode(
                   [ImportedRecord].self, from: data) {
                decoded = value
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                let currentIDs = Set(self.records.map(\.id))
                let merged = self.records
                    + decoded.filter { !currentIDs.contains($0.id) }
                self.records = Array(
                    merged.sorted { $0.importedAt > $1.importedAt }
                        .prefix(500))
                self.didLoad = true
                if self.pendingSave {
                    self.pendingSave = false
                    self.save()
                }
            }
        }
    }

    private func save() {
        guard didLoad else {
            pendingSave = true
            return
        }
        guard let url = storeURL else { return }
        // 编码+写盘移出主线程:导入高频登记时不再逐张堵 UI;
        // 快照在主线程取,后台串行写(同路径 atomic 覆盖)。
        let snapshot = records
        // 串行队列保证后发的快照后写完,不被旧快照覆盖
        Self.saveQueue.async {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 导入成功后登记(任意线程可调用,内部切主线程)。
    /// 同一文件重复导入只更新时间与本地路径,不产生重复行。
    func add(item: CameraFileItem, localPath: String, source: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let record = ImportedRecord(
                id: item.dedupeKey, name: item.name, sizeBytes: item.sizeBytes,
                captureDate: item.date, importedAt: Date(),
                localPath: localPath, source: source)
            self.records.removeAll { $0.id == record.id }
            self.records.insert(record, at: 0)
            if self.records.count > 500 {
                self.records = Array(self.records.prefix(500))
            }
            self.thumbCache.removeValue(forKey: record.id)
            self.save()
        }
    }

    func remove(_ record: ImportedRecord) {
        records.removeAll { $0.id == record.id }
        thumbCache.removeValue(forKey: record.id)
        save()
    }

    func clearAll() {
        records = []
        thumbCache = [:]
        save()
    }

    /// 已导入列表缩略图:从本地原图副本降采样(RAW 用内嵌预览)。
    /// 只返回缓存,未命中时后台解码、完成后发布刷新——此前在
    /// SwiftUI body 里同步解码原图文件(RAW 可达数十 MB),
    /// 首屏几格串行解码直接冻结界面,重开进边拍页尤其明显。
    /// 解码失败也记入缓存占位(空图),避免每帧重试同一坏文件。
    func thumbnail(for record: ImportedRecord) -> UIImage? {
        if let cached = thumbCache[record.id] {
            return cached.size.width > 1 ? cached : nil
        }
        guard !record.isVideo, !thumbInFlight.contains(record.id)
        else { return nil }
        thumbInFlight.insert(record.id)
        let id = record.id
        let path = record.localPath
        Task.detached(priority: .utility) { [weak self] in
            var image: UIImage?
            if !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: url.path) {
                    image = ImageDownscaler.image(fromFile: url,
                                                  maxPixel: 320)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.thumbInFlight.remove(id)
                if self.thumbCache.count > 120 {
                    self.thumbCache.removeAll()
                }
                self.thumbCache[id] = image ?? UIImage()
                self.objectWillChange.send()
            }
        }
        return nil
    }
}

/// 外部修图 App(正式版 1.0 深查结论,2026-12-12):
/// - 像素蛋糕 iPad 版 App Store id6447539504(id6743614900 是
///   iPhone 版「像素蛋糕-无损精修工具」);Lightroom iOS
///   id878783582,包名 com.adobe.lrmobilephone(iPhone)/
///   com.adobe.lrmobile(iPad)。两家均无公开文档的、能带文件
///   直达导入的 URL scheme / App Intent:Adobe 官方文档的
///   第三方导入路线就是分享扩展;像素蛋糕公开路线是 App 内
///   从照片/文件导入。iOS 也不允许预选分享目标或把文件塞进
///   其他 App 沙盒;分享面板是否出现某 App 取决于其分享扩展
///   的激活规则(用户实测两家都不出现,故弃用分享面板路线)。
/// - 最接近「直达」的合规实现:先把原图存入系统相册专属相册
///   「影调即传」(Documents 副本同时保留),再用候选 scheme
///   探测并直接打开目标 App——点「导入像素蛋糕/Lightroom」
///   即跳过去,不弹任何分享/打开方式菜单。scheme 为未公开
///   候选,canOpenURL 探到哪个用哪个(须在 Info.plist 的
///   LSApplicationQueriesSchemes 声明);一个都探不到(未安装
///   或该版本未注册 scheme)时如实提示,照片已在专属相册/
///   Documents 里,手动打开目标 App 从相册导入即可。
enum ExternalEditor: String, CaseIterable {
    case pixCake = "像素蛋糕"
    case lightroom = "Lightroom"
    case share = "分享"
    var icon: String {
        switch self {
        case .pixCake: return "wand.and.stars"
        case .lightroom: return "slider.horizontal.3"
        case .share: return "square.and.arrow.up"
        }
    }
    var menuTitle: String {
        switch self {
        case .pixCake: return "导入像素蛋糕"
        case .lightroom: return "导入 Lightroom"
        case .share: return "分享…"
        }
    }
    /// 未公开候选 scheme,按可能性排序;与 Info.plist
    /// LSApplicationQueriesSchemes 保持一致,改一处改两处。
    var candidateSchemes: [String] {
        switch self {
        case .pixCake: return ["pixcake", "pix-cake"]
        case .lightroom: return ["lightroom", "lrmobile", "adobe-lr"]
        case .share: return []
        }
    }
    /// 打开目标 App 后用户要点的导入入口(提示文案用)
    var importHint: String {
        switch self {
        case .pixCake:
            return "在像素蛋糕里新建/导入时从相册选择「影调即传」相册里的照片;RAW 也可在「文件」导入里选本 App 的 Documents/ZTransfer 原文件。"
        case .lightroom:
            return "在 Lightroom 里点添加照片,从设备照片/相册选择「影调即传」相册里的照片导入。"
        case .share:
            return ""
        }
    }
}

/// 直达修图:存专属相册 + scheme 打开目标 App,全程无分享面板。
enum DirectEditorLauncher {
    /// 返回 nil 表示已成功打开目标 App(界面已切走);
    /// 返回字符串表示要给用户看的提示(未安装/存相册失败等)。
    @MainActor
    static func prepareAndOpen(editor: ExternalEditor, fileURLs: [URL]) async -> String? {
        guard editor != .share, !fileURLs.isEmpty else { return nil }
        var albumNote = ""
        do {
            let result = try await PhotoLibraryImporter
                .saveToDedicatedAlbum(fileURLs: fileURLs)
            if result.saved == 0 {
                albumNote = "原图存入相册失败,但已保留在本 App 的 Documents/ZTransfer 文件夹。"
            } else if let album = result.albumName {
                albumNote = "已把 \(result.saved) 张原图存入相册「\(album)」。"
            } else {
                albumNote = "已把 \(result.saved) 张原图存入系统相册(未获完整照片权限,未能放入专属相册)。"
            }
        } catch {
            albumNote = error.localizedDescription
        }
        // 探测候选 scheme:探到即打开,不弹任何菜单
        for scheme in editor.candidateSchemes {
            guard let url = URL(string: scheme + "://"),
                  UIApplication.shared.canOpenURL(url) else { continue }
            let opened = await UIApplication.shared.open(url)
            if opened { return nil }
        }
        return "没有检测到可直达打开的\(editor.rawValue)(可能未安装,或当前版本未开放跳转)。\(albumNote)\(editor.importHint)"
    }
}

/// 系统分享面板包装。仅用于用户明确点的「分享…」菜单项;
/// 「导入像素蛋糕/Lightroom」走 DirectEditorLauncher,永不进这里。
/// iPad 必须给 popover 锚点,否则崩溃——全屏中心锚点兜底。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items,
                                                  applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            popover.sourceView = keyWindow
            popover.sourceRect = CGRect(
                x: UIScreen.main.bounds.midX, y: UIScreen.main.bounds.midY,
                width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
