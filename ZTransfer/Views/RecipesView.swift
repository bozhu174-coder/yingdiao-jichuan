import SwiftUI
import PhotosUI
import UIKit
import AVFoundation
import CoreImage
import Photos
import UniformTypeIdentifiers

/// 云创(v5):123 款内置风格(云创/RED/ARRI/哈苏/飞思/富士/柯达/松下/经典)。
/// 照片与视频共用同一套参数化风格:选照片或视频 → 选风格 → 拖强度/颗粒
/// (颗粒默认 0%)→ 可选裁切 → 导出原始尺寸/分辨率到相册,原文件不动。
/// 预览可双指缩放、拖动平移、双击复位;色调曲线随强度实时更新。
/// 没有 LUT 文件导入/管理:风格全部内置,点一下套用。
struct RecipesView: View {
    @EnvironmentObject private var log: LogStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 手机判定:竖屏横向 compact;横屏纵向 compact(Plus/Max 横屏
    /// 横向 regular,只看横向会误走 iPad 分栏)。iPad 全屏双
    /// regular,手机分支不触发,平板布局不变。
    private var isPhone: Bool {
        sizeClass == .compact || verticalSizeClass == .compact
    }
    private var isPhoneLandscape: Bool { verticalSizeClass == .compact }
    // 字面量 = RecipeLibrary.all[0].id:避免仅构造本页结构体
    // (TabView 急切求值)就触发 123 款配方目录的静态构造
    @State private var selectedRecipeID: String = "nikon-cinebias-r1"
    @State private var selectedGroup: String = "云创"
    @State private var strength: Double = 85
    /// 颗粒滑杆 0...100,默认 0%(无颗粒,用户需要时再拉);独立于强度
    @State private var grain: Double = 0

    @State private var sourceImage: UIImage?     // 预览用降采样图
    @State private var sourceData: Data?         // 相册原图数据(导出全分辨率+EXIF)
    @State private var sourceURL: URL?           // 已导入文件(导出全分辨率+EXIF)
    @State private var sourceName: String = "示例图 · 彩虹湖畔"
    @State private var sourcePixelSize: CGSize?  // 原图素尺寸(方向校正后)
    @State private var sourceVersion: Int = 0    // 源图变更计数,驱动重新渲染
    @State private var renderedImage: UIImage?
    @State private var isRendering: Bool = false
    @State private var showCompare: Bool = false
    /// 放大预览:双击预览打开,照片大尺寸居中(约 86% 高);长按看原图
    @State private var showEnlarged: Bool = false
    @State private var enlargedShowOriginal: Bool = false
    @State private var enlargedZoom: CGFloat = 1
    @State private var enlargedBaseZoom: CGFloat = 1
    @State private var enlargedPan: CGSize = .zero
    @State private var enlargedBasePan: CGSize = .zero

    @State private var pickerItem: PhotosPickerItem?
    @State private var batchPickerItems: [PhotosPickerItem] = []
    @State private var pickedBatchURLs: [URL] = []
    @State private var selectedPickedBatch: Set<URL> = []
    @State private var importedURLs: [URL] = []
    @State private var importedThumbs: [URL: UIImage] = [:]
    @State private var selectedImported: Set<URL> = []
    /// 已从云创列表删除的本地副本路径(持久化):refreshImported 扫描
    /// Documents 时过滤掉,删掉的照片绝不复活(v5.6 根治)
    // 首次 onAppear 时才从 UserDefaults 载入(见 loadRemovedImportedPathsOnce):
    // @State 初始表达式在每次父视图重绘构造本结构体时都会求值,
    // 此前每次都把可能很长的路径数组整表读一遍。
    @State private var removedImportedPaths: Set<String> = []
    @State private var didLoadRemovedImportedPaths = false

    // 视频源:非 nil 时进入视频模式,sourceImage 为抽取的预览帧
    @State private var videoURL: URL?
    @State private var videoPickerItem: PhotosPickerItem?
    @State private var showVideoFileImporter: Bool = false
    @StateObject private var videoExporter = VideoRecipeExporter()
    @StateObject private var videoPlayer = RecipeVideoPlayer()
    @State private var videoSeekValue: Double = 0
    @State private var videoSeeking: Bool = false

    // 预览缩放/平移
    @State private var zoom: CGFloat = 1
    @State private var baseZoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero

    // 裁切(非破坏性,导出时才应用;归一化矩形,左上原点)
    @State private var cropEnabled: Bool = false
    @State private var cropAspect: CropAspect = .free
    @State private var cropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var cropDragStartRect: CGRect?
    @State private var cropDragCorner: Int?   // nil 未拖 / -1 移动 / 0...3 角点

    @State private var sampleThumbs: [String: UIImage] = [:]
    @State private var statusText: String = ""
    @State private var statusIsError: Bool = false
    @State private var isExporting: Bool = false
    // 批量导出进度/取消/逐张结果(build 69 重做:此前单张是主按钮、
    // 批量是次按钮,选了一批点主按钮只导出预览 1 张,且无进度无日志)
    @State private var batchDone: Int = 0
    @State private var batchTotal: Int = 0
    @State private var batchCancelRequested: Bool = false
    @State private var batchExportedURLs: Set<URL> = []
    @State private var batchFailedURLs: Set<URL> = []

    private var selectedRecipe: BuiltInRecipe {
        RecipeLibrary.all.first { $0.id == selectedRecipeID } ?? RecipeLibrary.all[0]
    }

    private var filteredRecipes: [BuiltInRecipe] {
        if selectedGroup == "全部" { return RecipeLibrary.all }
        return RecipeLibrary.recipes(in: selectedGroup)
    }

    private var isVideoMode: Bool { videoURL != nil }

    /// 当前是否为用户导入/选择的源(非示例图),决定是否显示移除按钮
    private var hasCustomSource: Bool {
        sourceData != nil || sourceURL != nil || videoURL != nil
    }

    /// 移除当前照片/视频源,回到示例图(v5.5:导入后可取消)
    private func removeSource() {
        videoPlayer.stop()
        pickerItem = nil
        videoPickerItem = nil
        useSampleImage()
        statusText = "已移除当前照片/视频,回到示例图。原文件不受影响。"
        statusIsError = false
    }

    /// 导出时真正应用的裁切矩形(未启用或近乎全图时为 nil)
    private var activeCropRect: CGRect? {
        guard cropEnabled, cropRect.width < 0.999 || cropRect.height < 0.999 else { return nil }
        return cropRect
    }

    private var sourceSizeText: String {
        guard let size = sourcePixelSize else { return "" }
        return " · 原图 \(Int(size.width))×\(Int(size.height))"
    }

    /// 渲染任务标识:风格/强度/颗粒/源图任一变化都会取消旧任务、触发新渲染(自带防抖)
    private struct RenderKey: Equatable {
        let recipeID: String
        let strength: Int
        let grain: Int
        let sourceVersion: Int
    }

    private struct VideoPreviewKey: Equatable {
        let url: String
        let recipeID: String
        let strength: Int
        let grain: Int
    }

    var body: some View {
        Group {
            if isPhone {
                phoneLayout
            } else {
                padLayout
            }
        }
        .background(Theme.background)
        .navigationTitle("云创")
        .onAppear {
            if !didLoadRemovedImportedPaths {
                didLoadRemovedImportedPaths = true
                removedImportedPaths = Set(UserDefaults.standard
                    .stringArray(forKey: "recipesRemovedImportedPaths") ?? [])
            }
            setupIfNeeded()
            refreshImported()
        }
        .task(id: RenderKey(
            recipeID: selectedRecipeID,
            strength: Int(strength),
            grain: Int(grain),
            sourceVersion: sourceVersion)) {
            await renderPreview()
        }
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task { await loadPickedPhoto(newItem) }
        }
        .onChange(of: batchPickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadBatchPickedPhotos(items) }
        }
        .task(id: VideoPreviewKey(
            url: videoURL?.path ?? "", recipeID: selectedRecipeID,
            strength: Int(strength), grain: Int(grain))) {
            guard let videoURL else {
                videoPlayer.stop()
                return
            }
            // 防抖:拖滑杆时不逐帧重建合成
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            await videoPlayer.load(url: videoURL, recipe: selectedRecipe,
                                   strength: strength / 100, grain: grain)
        }
        .onChange(of: videoPickerItem) { _, newItem in
            guard let newItem else { return }
            Task { await loadPickedVideo(newItem) }
        }
        .fileImporter(
            isPresented: $showVideoFileImporter,
            allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        ) { result in
            switch result {
            case .success(let url):
                Task { await loadVideoFile(url) }
            case .failure(let error):
                statusText = "选择视频失败:\(error.localizedDescription)"
                statusIsError = true
            }
        }
        .overlay {
            if showEnlarged {
                enlargedPreviewOverlay
            }
        }
        .onChange(of: selectedRecipeID) { _, _ in
            showCompare = false
            enlargedShowOriginal = false
        }
        .onChange(of: sourceVersion) { _, _ in
            showCompare = false
            enlargedShowOriginal = false
            showEnlarged = false
        }
    }

    // MARK: - 布局(iPad 分栏 / iPhone 固定预览+底部控制条)

    /// iPad:左列预览+控制固定不动,右列风格网格独立滚动。
    /// 1.27 比例优化:左列随屏宽放宽(440...500),预览高度上限
    /// 随屏高放大(旧版写死 380,竖图只剩约 253pt 宽,小图躺在
    /// 大卡片里);横图由列宽决定、竖图由高度决定,始终 aspect-fit。
    private var padLayout: some View {
        GeometryReader { geo in
            let leftWidth = min(500, max(440, geo.size.width * 0.42))
            let previewHeight = min(580, max(460, geo.size.height * 0.68))
            VStack(alignment: .leading, spacing: 12) {
                header
                HStack(alignment: .top, spacing: 14) {
                    ScrollView {
                        VStack(spacing: 12) {
                            previewCard(maxPreviewHeight: previewHeight,
                                        maxPreviewWidth: leftWidth - 24)
                            controlsCard
                        }
                        .padding(.bottom, 8)
                    }
                    .frame(width: leftWidth)
                    ScrollView {
                        VStack(spacing: 12) {
                            recipeGridCard
                            noteCard
                        }
                        .padding(.bottom, 8)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: .topLeading)
        }
    }

    /// iPhone 竖屏:顶部紧凑预览(约 30% 屏高、封顶 240),
    /// 中间风格网格独占剩余高度滚动,底部控制条 safeAreaInset
    /// 占位。旧版预览封顶 300+裁切行 48+信息行约 70,固定区
    /// 吃掉过半屏高,网格只剩一条;现预览/裁切/信息/底栏
    /// 全面收紧,固定区约省 70pt 全给网格。
    /// iPhone 横屏(高约 390):左右分栏——左预览+裁切,右
    /// 信息/选图/风格网格滚动,底部控制条改单行。旧版横屏
    /// 沿用竖屏堆叠,预览下限 170+裁切+信息+底栏已超屏高,
    /// 网格被压到几乎为零、点不到风格。
    @ViewBuilder
    private var phoneLayout: some View {
        if isPhoneLandscape {
            phoneLandscapeLayout
        } else {
            phonePortraitLayout
        }
    }

    private var phonePortraitLayout: some View {
        GeometryReader { geo in
            let previewMaxHeight = min(240, max(150, geo.size.height * 0.30))
                - (isVideoMode ? 56 : 0)
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    previewImage(maxHeight: previewMaxHeight,
                                 maxWidth: max(260, geo.size.width - 24),
                                 showsVideoControls: false)
                    if isVideoMode {
                        videoControls
                    }
                    cropControlsRow
                        .frame(height: 44)
                    recipeInfoRow(compact: true)
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity)
                .background(Theme.background)
                .zIndex(1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        sourceCard
                        recipeGridCard
                        noteCard
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .safeAreaInset(edge: .bottom) {
                bottomControlBar
            }
        }
    }

    private var phoneLandscapeLayout: some View {
        GeometryReader { geo in
            // 左列宽随屏宽,给右列网格留足点选宽度
            let leftWidth = min(380, max(300, geo.size.width * 0.44))
            // 预留底栏(单行约 72,状态/批量按钮出现时更高)+裁切行,
            // 保证左列不被底栏顶出屏幕
            let previewMaxHeight = max(100, geo.size.height - 178
                                       - (isVideoMode ? 56 : 0)
                                       - (batchTargetCount > 0 ? 52 : 0))
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 6) {
                        previewImage(maxHeight: previewMaxHeight,
                                     maxWidth: leftWidth - 4,
                                     showsVideoControls: false)
                        if isVideoMode {
                            videoControls
                        }
                        cropControlsRow
                            .frame(height: 44)
                    }
                    .frame(width: leftWidth)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            recipeInfoRow(compact: true)
                            sourceCard
                            recipeGridCard
                            noteCard
                        }
                        .padding(.trailing, 2)
                        .padding(.bottom, 12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .top)
                bottomControlBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("云创")
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(Theme.textPrimary)
            Text("\(RecipeLibrary.all.count) 款内置风格:云创、RED、ARRI、哈苏、飞思、富士、柯达、松下与经典,照片和视频都能套。点一下套用,拖强度与颗粒(默认 0%),导出原始尺寸到相册。原文件不动,不用管理任何文件。")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 预览

    /// 1.27:卡片内边距 18→12、间距 14→10,省下的空间全给预览图,
    /// 不再出现小图躺在大卡片里、周围大片空白。
    private func previewCard(maxPreviewHeight: CGFloat,
                             maxPreviewWidth: CGFloat) -> some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                previewImage(maxHeight: maxPreviewHeight,
                             maxWidth: maxPreviewWidth)
                cropControlsRow
                recipeInfoRow(compact: false)
                sourceRow
                if !pickedBatchURLs.isEmpty {
                    pickedBatchStrip
                }
                if !importedURLs.isEmpty {
                    importedStrip
                }
            }
        }
    }

    /// iPhone 滚动区里的选图卡(预览已固定在顶部)
    private var sourceCard: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                sourceRow
                if !pickedBatchURLs.isEmpty {
                    pickedBatchStrip
                }
                if !importedURLs.isEmpty {
                    importedStrip
                }
            }
        }
    }

    @ViewBuilder
    private func recipeInfoRow(compact: Bool) -> some View {
        if compact {
            // 手机:两行文字+小曲线,高度约 48(旧版三行+64×44
            // 曲线约 70,竖屏固定区里很占地方)。源图名并入
            // 第二行截断显示,完整信息仍在选图卡/导出状态里。
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selectedRecipe.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                    Text("\(selectedRecipe.subtitle) · \(selectedRecipe.group)/\(selectedRecipe.category) · \(isVideoMode ? "视频" : "照片"):\(sourceName)\(sourceSizeText)")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("双击放大 · 长按看原图")
                        .font(.caption2)
                        .foregroundColor(Theme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)
                VStack(alignment: .trailing, spacing: 2) {
                    ToneCurveView(recipe: selectedRecipe, strength: strength / 100)
                        .frame(width: 52, height: 34)
                    Text("强度 \(Int(strength))% · 颗粒 \(Int(grain))%")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(Theme.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedRecipe.name)
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                    Text(selectedRecipe.subtitle)
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                    Text("\(selectedRecipe.group) · \(selectedRecipe.category) · 当前\(isVideoMode ? "视频" : "照片"):\(sourceName)\(sourceSizeText) · 双击放大 · 长按看原图")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)
                VStack(alignment: .trailing, spacing: 4) {
                    ToneCurveView(recipe: selectedRecipe, strength: strength / 100)
                        .frame(width: 98, height: 70)
                    Text("强度 \(Int(strength))% · 颗粒 \(Int(grain))%")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 预览:双指缩放 + 拖动平移 + 双击复位;裁切开启时叠加可拖裁切框
    /// (裁切模式下禁用缩放平移,保证框与像素坐标对齐)。
    /// 1.2 修复:盒子尺寸显式按宽高比计算。旧版
    /// aspectRatio(.fit)+frame(maxWidth:.infinity,maxHeight:) 在
    /// 高度上限生效时宽度仍撑满,盒子变成全宽扁条,图片
    /// scaledToFill 被上下裁掉(iPhone 竖图最明显)。
    private func previewImage(maxHeight: CGFloat, maxWidth: CGFloat,
                              showsVideoControls: Bool = true) -> some View {
        let aspect = min(max(previewAspect, 0.25), 4.0)
        let boxHeight = min(maxHeight, maxWidth / aspect)
        let boxWidth = boxHeight * aspect
        return ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.accentSoft)
            previewContent(size: CGSize(width: boxWidth, height: boxHeight))
            if showCompare {
                VStack {
                    HStack {
                        Text(isVideoMode ? "原视频帧" : "原图")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(12)
                .allowsHitTesting(false)
            }
            if isRendering && !showCompare {
                VStack {
                    HStack {
                        Spacer()
                        ProgressView()
                            .padding(8)
                            .background(Color.white.opacity(0.85))
                            .clipShape(Circle())
                    }
                    Spacer()
                }
                .padding(12)
                .allowsHitTesting(false)
            }
            if isVideoMode && showsVideoControls {
                VStack {
                    Spacer()
                    videoControls
                }
                .padding(12)
            }
        }
        .frame(width: boxWidth, height: boxHeight)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.18), value: showCompare)
        .animation(.easeInOut(duration: 0.25), value: selectedRecipeID)
    }

    /// 视频预览控制条:播放/暂停 + 进度拖动 + 时间,套 LUT 实时播放
    private var videoControls: some View {
        HStack(spacing: 10) {
            Button {
                videoPlayer.togglePlay()
            } label: {
                Image(systemName: videoPlayer.isPlaying ? "pause.fill" : "play.fill")
                    .font(.body.weight(.bold)).foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .background(Color.black.opacity(0.55)).clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(videoPlayer.isPlaying ? "暂停" : "播放")
            Text(Self.timeText(videoSeeking ? videoSeekValue : videoPlayer.currentTime))
                .font(.caption.monospacedDigit()).foregroundColor(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { videoSeeking ? videoSeekValue : videoPlayer.currentTime },
                    set: { videoSeekValue = $0 }),
                in: 0...max(videoPlayer.duration, 0.1),
                onEditingChanged: { editing in
                    videoSeeking = editing
                    if !editing { videoPlayer.seek(to: videoSeekValue) }
                })
            .tint(.white)
            Text(Self.timeText(videoPlayer.duration))
                .font(.caption.monospacedDigit()).foregroundColor(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private var previewAspect: CGFloat {
        if let size = sourcePixelSize, size.height > 0 {
            return size.width / size.height
        }
        if let image = sourceImage, image.size.height > 0 {
            return image.size.width / image.size.height
        }
        return 4.0 / 3.0
    }

    @ViewBuilder
    private func previewContent(size: CGSize) -> some View {
        ZStack {
            if isVideoMode, !showCompare, videoPlayer.isReady {
                VideoPlayerLayerView(player: videoPlayer.player)
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
            } else if let display = showCompare ? sourceImage : (renderedImage ?? sourceImage) {
                Image(uiImage: display)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .allowsHitTesting(false)
                    .scaleEffect(zoom)
                    .offset(pan)
                    .transition(.opacity)
            } else {
                ProgressView()
                    .frame(width: size.width, height: size.height)
            }
            if cropEnabled {
                cropOverlay(size: size)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        // v5.3:手势全部走 UIKit 识别器(见 PreviewGestureLayer)。
        // 旧版 SwiftUI 长按+单击+双击+拖动+捏合叠在 ScrollView 里互相抢,
        // 长按原图只闪 0.1 秒。裁切模式不挂手势层,裁切框独占触摸。
        .overlay {
            if !cropEnabled {
                PreviewGestureLayer(
                    onDoubleTap: {
                        guard sourceImage != nil else { return }
                        showCompare = false
                        enlargedShowOriginal = false
                        enlargedZoom = 1
                        enlargedBaseZoom = 1
                        enlargedPan = .zero
                        enlargedBasePan = .zero
                        withAnimation(.easeInOut(duration: 0.2)) { showEnlarged = true }
                    },
                    onLongPress: { pressing in showCompare = pressing },
                    onPinch: { scale, ended in
                        if ended {
                            baseZoom = zoom
                            if zoom <= 1.01 { resetZoom() }
                        } else {
                            zoom = min(max(baseZoom * scale, 1), 5)
                        }
                    },
                    onPan: { translation, ended in
                        if ended {
                            basePan = pan
                        } else if zoom > 1.01 {
                            let maxX = size.width * (zoom - 1) / 2
                            let maxY = size.height * (zoom - 1) / 2
                            pan = CGSize(
                                width: min(max(basePan.width + translation.width, -maxX), maxX),
                                height: min(max(basePan.height + translation.height, -maxY), maxY))
                        }
                    },
                    panEnabled: zoom > 1.01)
            }
        }
    }

    private func resetZoom() {
        zoom = 1
        baseZoom = 1
        pan = .zero
        basePan = .zero
    }

    // MARK: - 裁切

    /// 按住对比原图/原视频帧
    private var compareChip: some View {
        Text("按住对比")
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(showCompare ? Theme.accent : Theme.chip)
            .foregroundColor(showCompare ? .white : Theme.textPrimary)
            .clipShape(Capsule())
            .overlay {
                PreviewGestureLayer(
                    onLongPress: { pressing in showCompare = pressing },
                    longPressDuration: 0.05)
            }
    }

    private var cropControlsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chipButton(title: cropEnabled ? "裁切中" : "裁切",
                           systemImage: "crop", selected: cropEnabled) {
                    cropEnabled.toggle()
                    if cropEnabled {
                        resetZoom()
                        if cropRect.width >= 0.999 && cropRect.height >= 0.999 {
                            cropRect = centeredCropRect(for: cropAspect)
                        }
                    }
                }
                // 手机:按住对比紧跟裁切按钮,开启裁切后比例芯片
                // 变多也不会把它挤到屏外找不到;iPad 保持原顺序
                if isPhone {
                    compareChip
                }
                if cropEnabled {
                    ForEach(CropAspect.allCases) { aspect in
                        chipButton(title: aspect.rawValue, selected: cropAspect == aspect) {
                            cropAspect = aspect
                            cropRect = centeredCropRect(for: aspect)
                        }
                    }
                    chipButton(title: "重置裁切", systemImage: "arrow.counterclockwise",
                               selected: false) {
                        resetCrop()
                    }
                }
                if zoom > 1.01 {
                    chipButton(title: "复位缩放", systemImage: "arrow.up.left.and.down.right.magnifyingglass",
                               selected: false) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            resetZoom()
                        }
                    }
                }
                if !isPhone {
                    compareChip
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func chipButton(title: String, systemImage: String? = nil,
                            selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage).font(.caption.weight(.semibold))
                }
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(selected ? Theme.accent : Theme.chip)
            .foregroundColor(selected ? .white : Theme.textPrimary)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func resetCrop() {
        cropEnabled = false
        cropAspect = .free
        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// 居中裁切框:按比例取最大内接矩形(自由 = 80% 居中)
    private func centeredCropRect(for aspect: CropAspect) -> CGRect {
        guard let ratio = aspect.ratio else {
            return CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        }
        // 归一化宽高比 = ratio / 图片宽高比
        let normalizedRatio = ratio / previewAspect
        var width: CGFloat = 1
        var height = width / normalizedRatio
        if height > 1 {
            height = 1
            width = height * normalizedRatio
        }
        return CGRect(x: (1 - width) / 2, y: (1 - height) / 2,
                      width: width, height: height)
    }

    private func cropOverlay(size: CGSize) -> some View {
        let rect = CGRect(
            x: cropRect.minX * size.width, y: cropRect.minY * size.height,
            width: cropRect.width * size.width, height: cropRect.height * size.height)
        return ZStack {
            // 框外压暗
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            // 三分线
            Path { path in
                for i in 1...2 {
                    let x = rect.minX + rect.width * CGFloat(i) / 3
                    let y = rect.minY + rect.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.55), lineWidth: 1)
            Rectangle()
                .stroke(Color.white, lineWidth: 2)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            ForEach(0..<4, id: \.self) { corner in
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Theme.accent, lineWidth: 2)
                        .allowsHitTesting(false))
                    .allowsHitTesting(false)
                    .frame(width: 22, height: 22)
                    .position(cornerPoint(corner, in: rect))
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(cropDragGesture(size: size))
    }

    private func cornerPoint(_ corner: Int, in rect: CGRect) -> CGPoint {
        switch corner {
        case 0: return CGPoint(x: rect.minX, y: rect.minY)
        case 1: return CGPoint(x: rect.maxX, y: rect.minY)
        case 2: return CGPoint(x: rect.minX, y: rect.maxY)
        default: return CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    /// 拖框内移动、拖角点缩放(比例预设时保持比例),全部在归一化坐标里算
    private func cropDragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if cropDragStartRect == nil {
                    cropDragStartRect = cropRect
                    let start = CGPoint(x: value.startLocation.x / size.width,
                                        y: value.startLocation.y / size.height)
                    let rect = CGRect(
                        x: cropRect.minX * size.width, y: cropRect.minY * size.height,
                        width: cropRect.width * size.width,
                        height: cropRect.height * size.height)
                    var mode = cropRect.contains(start) ? -1 : -2
                    for corner in 0..<4 {
                        let point = cornerPoint(corner, in: rect)
                        if hypot(value.startLocation.x - point.x,
                                 value.startLocation.y - point.y) < 30 {
                            mode = corner
                            break
                        }
                    }
                    cropDragCorner = mode
                }
                guard let startRect = cropDragStartRect,
                      let mode = cropDragCorner, mode >= -1 else { return }
                if mode == -1 {
                    let dx = value.translation.width / size.width
                    let dy = value.translation.height / size.height
                    cropRect = CGRect(
                        x: min(max(startRect.minX + dx, 0), 1 - startRect.width),
                        y: min(max(startRect.minY + dy, 0), 1 - startRect.height),
                        width: startRect.width, height: startRect.height)
                } else {
                    // 对角固定,当前点为新角
                    let opposite = CGPoint(
                        x: (mode == 0 || mode == 2) ? startRect.maxX : startRect.minX,
                        y: mode < 2 ? startRect.maxY : startRect.minY)
                    let point = CGPoint(
                        x: min(max(value.location.x / size.width, 0), 1),
                        y: min(max(value.location.y / size.height, 0), 1))
                    cropRect = resizedCropRect(opposite: opposite, to: point)
                }
            }
            .onEnded { _ in
                cropDragStartRect = nil
                cropDragCorner = nil
            }
    }

    private func resizedCropRect(opposite: CGPoint, to point: CGPoint) -> CGRect {
        var width = abs(point.x - opposite.x)
        var height = abs(point.y - opposite.y)
        if let ratio = cropAspect.ratio {
            let normalizedRatio = ratio / previewAspect
            height = width / normalizedRatio
            // 超出图片边界时按高反推宽
            let maxHeight = point.y >= opposite.y ? 1 - opposite.y : opposite.y
            if height > maxHeight {
                height = maxHeight
                width = height * normalizedRatio
            }
        }
        width = max(width, 0.08)
        height = max(height, 0.08)
        let originX = point.x >= opposite.x ? opposite.x : opposite.x - width
        let originY = point.y >= opposite.y ? opposite.y : opposite.y - height
        return CGRect(
            x: min(max(originX, 0), 1 - width),
            y: min(max(originY, 0), 1 - height),
            width: min(width, 1), height: min(height, 1))
    }

    /// 1.27:四个入口收成单行小胶囊(旧版两行全宽大按钮,占高
    /// 约 110pt 把预览挤小)。iPad 内宽足够时一排排满,iPhone
    /// 排不下时横向轻滑;功能与入口顺序不变。
    private var sourceRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                PhotosPicker(selection: $batchPickerItems, maxSelectionCount: 50,
                             matching: .images) {
                    sourceButtonLabel(batchTargetCount > 0
                                      ? "批量已选 \(batchTargetCount) 张 · 继续加图"
                                      : "批量选图套 LUT",
                                      systemImage: "square.stack.3d.up",
                                      highlighted: true)
                }
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    sourceButtonLabel("选单张照片", systemImage: "photo.on.rectangle",
                                      highlighted: false)
                }
                Button {
                    useSampleImage()
                } label: {
                    sourceButtonLabel("用示例图", systemImage: "mountain.2",
                                      highlighted: false)
                }
                .buttonStyle(.plain)
                PhotosPicker(selection: $videoPickerItem, matching: .videos) {
                    sourceButtonLabel("从相册选视频", systemImage: "film",
                                      highlighted: isVideoMode)
                }
                Button {
                    showVideoFileImporter = true
                } label: {
                    sourceButtonLabel("从文件选视频", systemImage: "folder",
                                      highlighted: false)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
        }
    }

    private func sourceButtonLabel(_ title: String, systemImage: String,
                                   highlighted: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(isPhone ? .subheadline.weight(.medium)
                              : .footnote.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, isPhone ? 13 : 11)
        .frame(minHeight: isPhone ? 48 : 44)
        .background(highlighted ? Theme.accent.opacity(0.12) : Theme.chip)
        .foregroundColor(highlighted ? Theme.accent : Theme.textPrimary)
        .clipShape(Capsule())
        .contentShape(Capsule())
    }

    /// 已导入照片条:点图载入预览,右上角圆圈勾选批量套用。
    /// 1.27:缩略图 iPad 76→124、iPhone 76→96,与放大后的预览
    /// 比例协调;标题行与操作提示分两行,不再互相挤压截断。
    private var importedThumbSize: CGFloat {
        isPhone ? (isPhoneLandscape ? 72 : 76) : 116
    }

    private var importedStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 手机:标题/已勾选/删除一行塞不下会互相截断,改两行
            if isPhone {
                HStack(spacing: 8) {
                    Text("已导入的照片")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if batchTargetCount > 0 {
                        Text("已勾选 \(selectedImported.count) 张")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if batchTargetCount > 0 {
                    Button(role: .destructive) {
                        deleteImported(Array(selectedImported))
                    } label: {
                        Label("删除已勾选 \(selectedImported.count) 张", systemImage: "trash")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(Color.red.opacity(0.08))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
            HStack(spacing: 8) {
                Text("已导入的照片")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer()
                if batchTargetCount > 0 {
                    Text("已勾选 \(selectedImported.count) 张")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Button(role: .destructive) {
                        deleteImported(Array(selectedImported))
                    } label: {
                        Label("删除已勾选 \(selectedImported.count) 张", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                }
            }
            }
            HStack(spacing: 8) {
                Button(selectedImported.count == importedURLs.count ? "全不选" : "全选已导入 \(importedURLs.count) 张") {
                    selectedImported = selectedImported.count == importedURLs.count
                        ? [] : Set(importedURLs)
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(Theme.chip)
                .clipShape(Capsule())
                .contentShape(Capsule())
                .buttonStyle(.plain)
                if batchTargetCount > 0 {
                    Button("清空批量选择") {
                        selectedImported = []
                        selectedPickedBatch = []
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(Theme.chip)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            if selectedImported.isEmpty {
                Text("点图预览 · 点圆圈勾选批量 · 点右下角 × 删除")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(importedURLs, id: \.self) { url in
                        importedThumbCell(url)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    /// 批量目标:已导入(列表序)+相册多选(选择序),按路径去重。
    /// 导出按钮张数与实际导出共用这一份快照来源,绝不出现
    /// 按钮写 N 张、实际只导 1 张。
    private var batchTargets: [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in importedURLs.filter({ selectedImported.contains($0) })
            + pickedBatchURLs.filter({ selectedPickedBatch.contains($0) }) {
            if seen.insert(url.path).inserted { result.append(url) }
        }
        return result
    }

    private var batchTargetCount: Int { batchTargets.count }

    /// 相册多选批量条:默认全选,点圆圈取消单张,点图预览第一张效果
    private var pickedBatchStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("相册多选 · 已选 \(selectedPickedBatch.count)/\(pickedBatchURLs.count) 张")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(isPhone ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button(selectedPickedBatch.count == pickedBatchURLs.count ? "全不选" : "全选") {
                    selectedPickedBatch = selectedPickedBatch.count == pickedBatchURLs.count
                        ? [] : Set(pickedBatchURLs)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, isPhone ? 10 : 0)
                .frame(minHeight: isPhone ? 44 : 0)
                .contentShape(Rectangle())
                Button(role: .destructive) {
                    for url in pickedBatchURLs { try? FileManager.default.removeItem(at: url) }
                    pickedBatchURLs = []; selectedPickedBatch = []
                } label: {
                    Label("清空", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, isPhone ? 10 : 0)
                        .frame(minHeight: isPhone ? 44 : 0)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(pickedBatchURLs, id: \.self) { url in
                        Button {
                            if selectedPickedBatch.contains(url) {
                                selectedPickedBatch.remove(url)
                            } else { selectedPickedBatch.insert(url) }
                            loadImportedPhoto(url)
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                if let thumb = importedThumbs[url] {
                                    AspectFillImage(image: Image(uiImage: thumb))
                                } else { Theme.accentSoft }
                                VStack {
                                    HStack {
                                        if let order = batchTargets.firstIndex(of: url) {
                                            Text("\(order + 1)")
                                                .font(.caption.weight(.bold))
                                                .foregroundColor(.white)
                                                .frame(minWidth: 22, minHeight: 22)
                                                .background(Circle().fill(Theme.accent))
                                        }
                                        Spacer()
                                        Image(systemName: batchFailedURLs.contains(url)
                                              ? "exclamationmark.circle.fill"
                                              : (selectedPickedBatch.contains(url)
                                                 ? "checkmark.circle.fill" : "circle"))
                                            .font(.title3)
                                            .foregroundColor(batchFailedURLs.contains(url)
                                                             ? Theme.danger
                                                             : (selectedPickedBatch.contains(url)
                                                                ? Theme.accent : .white))
                                            .background(Circle().fill(Color.black.opacity(0.25)))
                                    }
                                    Spacer()
                                    if batchExportedURLs.contains(url) {
                                        Text("已导出")
                                            .font(.caption2.weight(.bold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Capsule().fill(Theme.success))
                                    }
                                }
                                .padding(4)
                            }
                            .frame(width: importedThumbSize, height: importedThumbSize)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            Text("点图选中/取消并预览该张效果 · 选好风格点底部大按钮,全部逐张原始尺寸导出")
                .font(.caption).foregroundColor(Theme.textSecondary)
        }
    }

    @MainActor
    private func loadBatchPickedPhotos(_ items: [PhotosPickerItem]) async {
        defer { batchPickerItems = [] }
        statusText = "正在读取所选 \(items.count) 张照片…"
        statusIsError = false
        var urls: [URL] = []
        var readFailures = 0
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recipes-batch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self)
            else { readFailures += 1; continue }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            // UUID 文件名:多次加图/同秒选图绝不互相覆盖
            let url = dir.appendingPathComponent(
                "batch-\(UUID().uuidString).\(ext)")
            if (try? data.write(to: url)) != nil { urls.append(url) }
            else { readFailures += 1 }
        }
        guard !urls.isEmpty else {
            statusText = "所选照片读取失败,换几张试试。"
            statusIsError = true
            return
        }
        // 追加而不是替换:继续加图不丢已选
        pickedBatchURLs.append(contentsOf: urls)
        selectedPickedBatch.formUnion(urls)
        batchExportedURLs.subtract(urls)
        batchFailedURLs.subtract(urls)
        let thumbs = await Task.detached(priority: .utility) {
            var result: [URL: UIImage] = [:]
            for url in urls {
                if let thumb = ImageDownscaler.image(fromFile: url, maxPixel: 320) {
                    result[url] = thumb
                }
            }
            return result
        }.value
        for (url, thumb) in thumbs { importedThumbs[url] = thumb }
        loadImportedPhoto(urls[0])
        statusText = "批量已选 \(batchTargetCount) 张\(readFailures > 0 ? "(\(readFailures) 张读取失败已跳过)" : "")。选好风格,点底部大按钮一次导出全部 \(batchTargetCount) 张。"
        statusIsError = false
        log.append("[云创批量] 选图新增 \(urls.count) 张,读取失败 \(readFailures),当前批量共 \(batchTargetCount) 张")
    }

    /// 删除云创已导入照片:立即移出列表 + 持久化记录 + 删除 App 内
    /// 本地副本文件,重新进入云创也不会复活。系统相册里的照片不受影响。
    private func deleteImported(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let pathSet = Set(urls.map { $0.path })
        importedURLs.removeAll { pathSet.contains($0.path) }
        selectedImported.subtract(urls)
        for url in urls {
            importedThumbs[url] = nil
            removedImportedPaths.insert(url.path)
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(Array(removedImportedPaths),
                                  forKey: "recipesRemovedImportedPaths")
        if let current = sourceURL, pathSet.contains(current.path) {
            removeSource()
        }
        statusText = "已删除 \(urls.count) 张(仅删除 App 内副本,系统相册不受影响)。"
        statusIsError = false
    }

    private func importedThumbCell(_ url: URL) -> some View {
        let isChecked = selectedImported.contains(url)
        let isCurrent = sourceURL == url
        return ZStack {
            Button {
                loadImportedPhoto(url)
            } label: {
                Group {
                    if let thumb = importedThumbs[url] {
                        AspectFillImage(image: Image(uiImage: thumb))
                    } else {
                        ZStack {
                            Theme.accentSoft
                            ProgressView()
                        }
                    }
                }
                .frame(width: importedThumbSize, height: importedThumbSize)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isCurrent ? Theme.accent : Theme.hairline,
                                lineWidth: isCurrent ? 2.5 : 1)
                        .allowsHitTesting(false)
                )
            }
            .buttonStyle(.plain)

            // 勾选:右上角,44pt 命中区
            VStack {
                HStack {
                    Spacer()
                    Button {
                        if isChecked {
                            selectedImported.remove(url)
                        } else {
                            selectedImported.insert(url)
                        }
                    } label: {
                        Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundColor(isChecked ? Theme.accent : Color.white)
                            .background(Circle().fill(Color.black.opacity(isChecked ? 0 : 0.25)))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isChecked ? "取消勾选" : "勾选批量套用")
                }
                Spacer()
            }
            .frame(width: importedThumbSize, height: importedThumbSize)

            // 删除:右下角 ×,44pt 命中区,点即删且不复活
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        deleteImported([url])
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundColor(.white)
                            .background(Circle().fill(Color.black.opacity(0.55)))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除这张已导入照片")
                }
            }
            .frame(width: importedThumbSize, height: importedThumbSize)
        }
        .frame(width: importedThumbSize, height: importedThumbSize)
    }

    // MARK: - 风格网格

    private var recipeGridCard: some View {
        // compact:内边距 18→12、固定 3 列等宽格子(旧版 adaptive
        // 在窄屏把格子压变形/列数漂移);regular 保持原 adaptive
        Card(padding: isPhone ? 12 : 18) {
            VStack(alignment: .leading, spacing: isPhone ? 10 : 14) {
                Text("风格库 · \(filteredRecipes.count) 款")
                    .font(.headline)
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                groupChips
                if !isPhone {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 104), spacing: 12)],
                        spacing: 14
                    ) {
                        ForEach(filteredRecipes) { recipe in
                            recipeCell(recipe)
                        }
                    }
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedGroup)
                } else {
                    // 手机竖屏 3 列;横屏右列更宽改 4 列,避免
                    // 格子被拉成又宽又扁、缩略图只剩一条
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(minimum: 0), spacing: 10),
                            count: isPhoneLandscape ? 4 : 3),
                        spacing: 12
                    ) {
                        ForEach(filteredRecipes) { recipe in
                            recipeCell(recipe)
                        }
                    }
                    .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedGroup)
                }
            }
        }
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["全部"] + RecipeLibrary.groups, id: \.self) { group in
                    let isSelected = selectedGroup == group
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            selectedGroup = group
                        }
                    } label: {
                        Text(group)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(isSelected ? Theme.accent : Theme.chip)
                            .foregroundColor(isSelected ? .white : Theme.textPrimary)
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 48)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recipeCell(_ recipe: BuiltInRecipe) -> some View {
        let isSelected = selectedRecipeID == recipe.id
        let compact = isPhone
        return Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                selectedRecipeID = recipe.id
            }
        } label: {
            VStack(spacing: compact ? 5 : 7) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let thumb = sampleThumbs[recipe.id] {
                            AspectFillImage(image: Image(uiImage: thumb))
                        } else {
                            ZStack {
                                LinearGradient(
                                    colors: recipe.previewColors,
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
                                ProgressView()
                                    .tint(.white)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: compact ? (isPhoneLandscape ? 56 : 64) : 78)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(isSelected ? Theme.accent : Theme.hairline,
                                    lineWidth: isSelected ? 3 : 1)
                            .allowsHitTesting(false)
                    )
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundColor(Theme.accent)
                            .background(Circle().fill(Color.white))
                            .padding(5)
                            .transition(.scale.combined(with: .opacity))
                            .allowsHitTesting(false)
                    }
                }
                VStack(spacing: 1) {
                    Text(recipe.name)
                        .font(.caption.weight(isSelected ? .bold : .medium))
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    Text("\(recipe.group) · \(recipe.category)")
                        .font(.caption2)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                // compact 定高文字区:每行格子等高,不互相挤压/错位
                .frame(height: compact ? 44 : nil, alignment: .top)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            // compact 不放大选中格,避免盖住相邻格子影响点选
            .scaleEffect(compact ? 1 : (isSelected ? 1.03 : 1))
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isSelected)
        .task(id: recipe.id) {
            await loadSampleThumb(recipe)
        }
    }

    /// 缩略图按需懒加载:cell 出现时才渲染(引擎内有缓存),不全量预渲染近百张
    @MainActor
    private func loadSampleThumb(_ recipe: BuiltInRecipe) async {
        guard sampleThumbs[recipe.id] == nil else { return }
        let thumb = await Task.detached(priority: .utility) {
            RecipeEngine.sampleThumbnail(recipe: recipe)
        }.value
        if let thumb {
            sampleThumbs[recipe.id] = thumb
        }
    }

    // MARK: - 强度 / 颗粒 / 导出(常驻控制区)

    private func sliderRow(title: String, value: Binding<Double>,
                           hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(hint)
                    .font(.caption)
                    .foregroundColor(Theme.textTertiary)
                Spacer()
                Text("\(Int(value.wrappedValue))%")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.accent)
            }
            Slider(value: value, in: 0...100, step: 1)
                .tint(Theme.accent)
        }
    }

    /// iPad 左列控制卡
    private var controlsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                sliderRow(title: "强度", value: $strength, hint: "只管色彩")
                sliderRow(title: "颗粒", value: $grain, hint: "独立于强度,默认 0%")
                exportButtons
                statusRow
            }
        }
    }

    /// iPhone 底部控制条:滑杆+导出始终可见,滚网格时不用回顶部。
    /// 竖屏收紧间距/滑杆高;横屏改单行(滑杆左、导出右),
    /// 高度约 64,旧版竖屏式两段在横屏吃掉近四成屏高。
    @ViewBuilder
    private var bottomControlBar: some View {
        if isPhoneLandscape {
            HStack(alignment: .center, spacing: 14) {
                VStack(spacing: 4) {
                    HStack(spacing: 14) {
                        phoneSlider(title: "强度", value: $strength)
                        phoneSlider(title: "颗粒", value: $grain)
                    }
                    statusRow
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity)
                exportButtons
                    .frame(width: 250)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.card)
            .overlay(alignment: .top) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: Theme.accent.opacity(0.10), radius: 12, x: 0, y: -4)
        } else {
            VStack(spacing: 6) {
                HStack(spacing: 14) {
                    phoneSlider(title: "强度", value: $strength)
                    phoneSlider(title: "颗粒", value: $grain)
                }
                exportButtons
                statusRow
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Theme.card)
            .overlay(alignment: .top) {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: Theme.accent.opacity(0.10), radius: 12, x: 0, y: -4)
        }
    }

    private func phoneSlider(title: String,
                             value: Binding<Double>) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                Text("\(Int(value.wrappedValue))%")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.accent)
            }
            Slider(value: value, in: 0...100, step: 1)
                .tint(Theme.accent)
                .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity)
    }

    private var exportButtons: some View {
        VStack(spacing: 10) {
            if isVideoMode {
                PrimaryButton(
                    title: isExporting
                        ? "正在导出视频 \(Int(videoExporter.progress * 100))%"
                        : "导出视频到相册(原始分辨率\(activeCropRect != nil ? " · 已裁切" : ""))",
                    systemImage: "film",
                    enabled: !isExporting && sourceImage != nil
                ) {
                    Task { await exportVideo() }
                }
                if isExporting {
                    ProgressView(value: videoExporter.progress)
                        .tint(Theme.accent)
                    SecondaryButton(title: "取消导出", enabled: true) {
                        videoExporter.cancel()
                    }
                }
            } else if batchTargetCount > 0 {
                // 批量优先:选了 N 张,主按钮就是导出 N 张;
                // 单张降为次按钮并写清「只导出 1 张」,防误触。
                PrimaryButton(
                    title: isExporting
                        ? "正在批量导出 \(batchDone)/\(batchTotal) 张…"
                        : "批量套 LUT 并导出全部 \(batchTargetCount) 张",
                    systemImage: "square.stack.3d.up.fill",
                    enabled: !isExporting
                ) {
                    Task { await exportBatch() }
                }
                if isExporting && batchTotal > 0 {
                    ProgressView(value: Double(batchDone),
                                 total: Double(max(batchTotal, 1)))
                        .tint(Theme.accent)
                    SecondaryButton(title: "取消批量导出(已导出的保留)",
                                    enabled: !batchCancelRequested) {
                        batchCancelRequested = true
                    }
                } else {
                    SecondaryButton(
                        title: "只导出当前预览 1 张",
                        enabled: !isExporting && sourceImage != nil
                    ) {
                        Task { await exportSingle() }
                    }
                }
            } else {
                PrimaryButton(
                    title: isExporting ? "正在导出…" : "导出到相册(原始尺寸\(activeCropRect != nil ? " · 已裁切" : ""))",
                    systemImage: "square.and.arrow.up",
                    enabled: !isExporting && sourceImage != nil
                ) {
                    Task { await exportSingle() }
                }
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if isExporting {
            HStack(spacing: 8) {
                ProgressView()
                Text(isVideoMode && !videoExporter.phase.isEmpty
                     ? "\(videoExporter.phase) \(Int(videoExporter.progress * 100))%"
                     : (statusText.isEmpty ? "正在导出…" : statusText))
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
        } else if !statusText.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: statusIsError
                      ? "exclamationmark.circle.fill"
                      : "checkmark.circle.fill")
                    .foregroundColor(statusIsError ? Theme.danger : Theme.success)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundColor(statusIsError ? Theme.danger : Theme.success)
                    .lineSpacing(3)
            }
        }
    }

    private var noteCard: some View {
        Card {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "wand.and.stars")
                    .foregroundColor(Theme.accent)
                VStack(alignment: .leading, spacing: 6) {
                    Text("风格全部内置,不用下载或导入任何文件。照片导出为原始像素尺寸、JPEG 高质量并保留 EXIF;视频逐帧套用同一风格,保留原始分辨率与声音,生成新文件存入相册,原文件不会被修改。裁切在导出时才应用,可随时重置。")
                        .font(isPhone ? .caption : .subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .lineSpacing(4)
                    Text("风格复刻:参数化近似各品牌色彩方向,非尼康/RED/ARRI/哈苏/飞思/富士/柯达/松下官方 LUT/NP3/曲线文件。RAW(NEF/ARW)导出尺寸取决于 iOS 解码结果,导出后会显示实际尺寸;视频为重新编码,分辨率不变。")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                        .lineSpacing(3)
                }
            }
        }
    }

    // MARK: - 初始化与源图切换

    private func setupIfNeeded() {
        if sourceImage == nil {
            useSampleImage()
        }
    }

    /// 换源图/视频时统一清理:退出视频模式、复位缩放与裁切
    private func resetSourceState(clearVideo: Bool = true) {
        if clearVideo { videoURL = nil }
        resetZoom()
        resetCrop()
        showCompare = false
    }

    private func useSampleImage() {
        resetSourceState()
        let sample = SampleImageFactory.sampleImage()
        sourceImage = sample
        sourceData = nil
        sourceURL = nil
        sourceName = "示例图 · 彩虹湖畔"
        if let cg = sample.cgImage {
            sourcePixelSize = CGSize(width: cg.width, height: cg.height)
        } else {
            sourcePixelSize = nil
        }
        sourceVersion += 1
        statusText = ""
    }

    private func refreshImported() {
        // 目录扫描移出主线程:此前 onAppear 同步枚举
        // Documents/ZTransfer 并逐文件取修改时间排序,
        // 原图积累到数千张时进云创页直接冻结数秒。
        // 只展示最近 200 张,避免已导入很多时全量生成缩略图。
        let removed = removedImportedPaths
        let knownThumbs = Set(importedThumbs.keys)
        Task {
            let urls = await Task.detached(priority: .utility) {
                Array(SaveLocation.importedPhotoURLs()
                    .filter { !removed.contains($0.path) }
                    .prefix(200))
            }.value
            importedURLs = urls
            selectedImported = selectedImported.intersection(Set(urls))
            let missing = urls.filter { !knownThumbs.contains($0) }
            guard !missing.isEmpty else { return }
            let thumbs = await Task.detached(priority: .utility) {
                var result: [URL: UIImage] = [:]
                for url in missing {
                    // 1.27:缩略图放大到 124pt,源图同步提到 320px 保持清晰
                    if let thumb = ImageDownscaler.image(fromFile: url, maxPixel: 320) {
                        result[url] = thumb
                    }
                }
                return result
            }.value
            for (url, thumb) in thumbs {
                importedThumbs[url] = thumb
            }
        }
    }

    private func loadImportedPhoto(_ url: URL) {
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                (image: ImageDownscaler.image(fromFile: url, maxPixel: 1600),
                 pixelSize: ImageDownscaler.pixelSize(fromFile: url))
            }.value
            if let image = loaded.image {
                resetSourceState()
                sourceImage = image
                sourceData = nil
                sourceURL = url
                sourceName = url.lastPathComponent
                sourcePixelSize = loaded.pixelSize
                sourceVersion += 1
                statusText = ""
            } else {
                statusText = "这张照片读不出来,换一张试试。"
                statusIsError = true
            }
        }
    }

    @MainActor
    private func loadPickedPhoto(_ item: PhotosPickerItem) async {
        defer { pickerItem = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                statusText = "没能读取这张照片,换一张试试。"
                statusIsError = true
                return
            }
            let loaded = await Task.detached(priority: .userInitiated) {
                (image: ImageDownscaler.image(fromData: data, maxPixel: 1600),
                 pixelSize: ImageDownscaler.pixelSize(fromData: data))
            }.value
            if let image = loaded.image {
                resetSourceState()
                sourceImage = image
                // 保留原始数据:导出走全分辨率解码并复制 EXIF,不用预览降采样图
                sourceData = data
                sourceURL = nil
                sourceName = "相册照片"
                sourcePixelSize = loaded.pixelSize
                sourceVersion += 1
                statusText = ""
            } else {
                statusText = "这张照片的格式读不出来,换一张试试。"
                statusIsError = true
            }
        } catch {
            statusText = "读取照片失败:\(error.localizedDescription)"
            statusIsError = true
        }
    }

    // MARK: - 预览渲染(防抖 + 后台)

    @MainActor
    private func renderPreview() async {
        guard let source = sourceImage else { return }
        let recipe = selectedRecipe
        let strengthValue = strength / 100
        let grainValue = grain
        isRendering = true
        // 防抖:拖滑杆时等 120ms 再渲染,期间 key 变化会取消本任务
        try? await Task.sleep(nanoseconds: 120_000_000)
        if Task.isCancelled { return }
        let result = await Task.detached(priority: .userInitiated) {
            RecipeEngine.render(image: source, recipe: recipe,
                                strength: strengthValue, grainSlider: grainValue)
        }.value
        if Task.isCancelled { return }
        if let result {
            renderedImage = result
        }
        isRendering = false
    }

    // MARK: - 导出(原始像素尺寸 / JPEG 0.97 / 保留 EXIF)

    @MainActor
    private func exportSingle() async {
        guard let source = sourceImage, !isExporting else { return }
        let recipe = selectedRecipe
        let strengthValue = strength / 100
        let grainValue = grain
        let originalData = sourceData
        let originalURL = sourceURL
        let crop = activeCropRect
        isExporting = true
        statusIsError = false
        statusText = "正在按原始尺寸渲染…"
        defer { isExporting = false }

        let encoded = await Task.detached(priority: .userInitiated) {
            () -> JPEGExportEncoder.Result? in
            // 全分辨率解码原图(绝不降采样);示例图无原始数据时用其本身像素
            var base = source
            if let originalData {
                // 有原图数据却解不出全分辨率:宁可报错,绝不静默用降采样预览导出
                guard let full = ImageDownscaler.fullResolutionImage(fromData: originalData)
                else { return nil }
                base = full
            } else if let originalURL {
                guard let full = ImageDownscaler.fullResolutionImage(fromFile: originalURL)
                else { return nil }
                base = full
            }
            guard let rendered = RecipeEngine.render(
                image: base, recipe: recipe,
                strength: strengthValue, grainSlider: grainValue) else { return nil }
            // 裁切在导出时才应用(非破坏性);EXIF 尺寸由编码器按裁后图写入
            let final = RecipeEngine.cropped(rendered, normalizedRect: crop)
            return JPEGExportEncoder.encode(
                image: final, originalData: originalData, originalURL: originalURL)
        }.value

        guard let encoded else {
            statusText = "渲染失败,没有导出。换一张照片再试。"
            statusIsError = true
            return
        }
        let filename = "ZTransfer_\(recipe.id)_\(Self.timestamp()).jpg"
        do {
            try await PhotoLibraryImporter.saveJPEG(data: encoded.data, filename: filename)
            statusText = "已导出到相册:\(encoded.sizeText)(风格「\(recipe.name)」强度 \(Int(strength))% 颗粒 \(Int(grain))%)"
            statusIsError = false
        } catch {
            statusText = "导出失败:\(error.localizedDescription)"
            statusIsError = true
        }
    }

    @MainActor
    private func exportBatch() async {
        // 快照:点下按钮这一刻的目标清单,导出中改选择不影响本批
        let targets = batchTargets
        guard !isExporting, !targets.isEmpty else { return }
        let recipe = selectedRecipe
        let strengthValue = strength / 100
        let grainValue = grain
        isExporting = true
        batchCancelRequested = false
        batchDone = 0
        batchTotal = targets.count
        batchFailedURLs = []
        statusIsError = false
        statusText = "开始批量导出共 \(targets.count) 张…"
        log.append("[云创批量] 开始:共 \(targets.count) 张,风格 \(recipe.name),强度 \(Int(strength))%")
        defer {
            isExporting = false
            batchTotal = 0
            batchDone = 0
        }

        var succeeded: [URL] = []
        var failed: [URL] = []
        let stamp = Self.timestamp()
        for (index, url) in targets.enumerated() {
            if batchCancelRequested {
                log.append("[云创批量] 用户取消:已完成 \(succeeded.count) 张,剩余 \(targets.count - index) 张未导出")
                break
            }
            statusText = "正在批量导出 \(index + 1)/\(targets.count):\(url.lastPathComponent)"
            let encoded = await Task.detached(priority: .userInitiated) {
                () -> JPEGExportEncoder.Result? in
                autoreleasepool {
                    guard let base = ImageDownscaler.fullResolutionImage(fromFile: url),
                          let rendered = RecipeEngine.render(
                            image: base, recipe: recipe,
                            strength: strengthValue, grainSlider: grainValue)
                    else { return nil }
                    return JPEGExportEncoder.encode(
                        image: rendered, originalData: nil, originalURL: url)
                }
            }.value
            guard let encoded else {
                failed.append(url)
                batchFailedURLs.insert(url)
                batchDone = index + 1
                log.append("[云创批量] 第 \(index + 1)/\(targets.count) 张渲染失败:\(url.lastPathComponent)")
                continue
            }
            do {
                try await PhotoLibraryImporter.saveJPEG(
                    data: encoded.data,
                    filename: "ZTransfer_\(recipe.id)_\(stamp)_\(index + 1)of\(targets.count).jpg")
                succeeded.append(url)
                batchExportedURLs.insert(url)
                log.append("[云创批量] 第 \(index + 1)/\(targets.count) 张已存入相册:\(url.lastPathComponent) \(encoded.sizeText)")
            } catch {
                failed.append(url)
                batchFailedURLs.insert(url)
                log.append("[云创批量] 第 \(index + 1)/\(targets.count) 张存相册失败:\(error.localizedDescription)")
            }
            batchDone = index + 1
        }
        // 成功的移出待选,失败/取消未导的保留选中,可直接再点重试
        selectedImported.subtract(succeeded)
        selectedPickedBatch.subtract(succeeded)
        let remaining = targets.count - succeeded.count - failed.count
        if batchCancelRequested {
            statusText = "已取消批量导出:\(succeeded.count) 张已存入相册,\(remaining + failed.count) 张保留选中,可再点导出继续。"
            statusIsError = false
        } else if failed.isEmpty {
            statusText = "批量导出完成:\(succeeded.count)/\(targets.count) 张全部已存入相册(风格「\(recipe.name)」强度 \(Int(strength))% 颗粒 \(Int(grain))%)。去相册最近项目查看。"
            statusIsError = false
        } else {
            statusText = "批量导出完成:\(succeeded.count) 张成功,\(failed.count) 张失败已保留选中,点大按钮只重试失败的。"
            statusIsError = succeeded.isEmpty
        }
        log.append("[云创批量] 结束:成功 \(succeeded.count)/\(targets.count),失败 \(failed.count),取消剩余 \(remaining)")
    }

    // MARK: - 视频载入与导出

    @MainActor
    private func loadPickedVideo(_ item: PhotosPickerItem) async {
        defer { videoPickerItem = nil }
        do {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                statusText = "没能读取这段视频,换一段试试。"
                statusIsError = true
                return
            }
            await loadVideo(url: movie.url, name: "相册视频")
        } catch {
            statusText = "读取视频失败:\(error.localizedDescription)"
            statusIsError = true
        }
    }

    @MainActor
    private func loadVideoFile(_ url: URL) async {
        // 文件选择器给的是安全作用域 URL:先复制到临时目录再用
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("picked-file-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            statusText = "读取视频文件失败:\(error.localizedDescription)"
            statusIsError = true
            return
        }
        await loadVideo(url: dest, name: url.lastPathComponent)
    }

    @MainActor
    private func loadVideo(url: URL, name: String) async {
        do {
            let info = try await VideoRecipeExporter.inspect(url: url)
            resetSourceState(clearVideo: false)
            videoURL = url
            sourceImage = info.previewFrame
            sourceData = nil
            sourceURL = nil
            sourceName = name
            sourcePixelSize = info.orientedSize
            sourceVersion += 1
            statusText = "已载入视频:\(Int(info.orientedSize.width))×\(Int(info.orientedSize.height)) · \(String(format: "%.1f", info.durationSeconds)) 秒。选风格后导出整段视频。"
            statusIsError = false
        } catch {
            statusText = "这段视频读不出来:\(error.localizedDescription)"
            statusIsError = true
        }
    }

    @MainActor
    private func exportVideo() async {
        guard let url = videoURL, !isExporting else { return }
        let recipe = selectedRecipe
        isExporting = true
        statusIsError = false
        statusText = "正在导出视频…"
        defer { isExporting = false }
        do {
            let output = try await videoExporter.export(
                sourceURL: url, recipe: recipe,
                strength: strength / 100, grainSlider: grain,
                cropRect: activeCropRect)
            defer { try? FileManager.default.removeItem(at: output) }
            statusText = "正在存入相册…"
            try await VideoRecipeExporter.saveToPhotos(fileURL: output)
            statusText = "视频已导出到相册(风格「\(recipe.name)」强度 \(Int(strength))% 颗粒 \(Int(grain))%\(activeCropRect != nil ? ",已裁切" : ""),原始分辨率,保留声音)。"
            statusIsError = false
        } catch is CancellationError {
            statusText = "已取消视频导出,没有生成文件。"
            statusIsError = false
        } catch {
            statusText = "视频导出失败:\(error.localizedDescription)"
            statusIsError = true
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: Date())
    }
}

// MARK: - 裁切比例

private enum CropAspect: String, CaseIterable, Identifiable {
    case free = "自由"
    case square = "1:1"
    case fourFive = "4:5"
    case threeTwo = "3:2"
    case sixteenNine = "16:9"

    var id: String { rawValue }

    /// 宽/高;自由为 nil
    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .square: return 1
        case .fourFive: return 4.0 / 5.0
        case .threeTwo: return 3.0 / 2.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

// MARK: - 色调曲线图

/// 当前预设的 RGB + 亮度曲线(采样参数化变换,随强度插值),蓝白配色。
struct ToneCurveView: View {
    let recipe: BuiltInRecipe
    let strength: Double

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(
                Path(roundedRect: rect, cornerRadius: 10),
                with: .color(Theme.accentSoft.opacity(0.55)))
            // 网格
            var grid = Path()
            for i in 1...3 {
                let x = size.width * CGFloat(i) / 4
                let y = size.height * CGFloat(i) / 4
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(Color.white.opacity(0.8)), lineWidth: 1)
            // 恒等对角线
            var diagonal = Path()
            diagonal.move(to: CGPoint(x: 0, y: size.height))
            diagonal.addLine(to: CGPoint(x: size.width, y: 0))
            context.stroke(
                diagonal, with: .color(Theme.textTertiary.opacity(0.6)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            let curves = RecipeEngine.toneCurves(recipe: recipe, strength: strength)
            draw(curves.red, in: size, context: context,
                 color: Color(red: 0.85, green: 0.25, blue: 0.30).opacity(0.75), width: 1.2)
            draw(curves.green, in: size, context: context,
                 color: Color(red: 0.15, green: 0.65, blue: 0.35).opacity(0.75), width: 1.2)
            draw(curves.blue, in: size, context: context,
                 color: Color(red: 0.15, green: 0.40, blue: 0.95).opacity(0.80), width: 1.2)
            draw(curves.luma, in: size, context: context,
                 color: Theme.accent, width: 2)
            context.stroke(
                Path(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 10),
                with: .color(Theme.hairline), lineWidth: 1)
        }
        .overlay(alignment: .topLeading) {
            Text("曲线")
                .font(.caption2.weight(.semibold))
                .foregroundColor(Theme.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .allowsHitTesting(false)
        }
        .accessibilityLabel("色调曲线")
    }

    private func draw(_ values: [Double], in size: CGSize,
                      context: GraphicsContext, color: Color, width: CGFloat) {
        guard values.count > 1 else { return }
        var path = Path()
        for (index, value) in values.enumerated() {
            let x = size.width * CGFloat(index) / CGFloat(values.count - 1)
            let y = size.height * (1 - CGFloat(min(max(value, 0), 1)))
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        context.stroke(path, with: .color(color),
                       style: StrokeStyle(lineWidth: width, lineCap: .round,
                                          lineJoin: .round))
    }
}

// MARK: - 相册视频拾取

/// PhotosPicker 视频的 Transferable 包装:复制到临时目录后交给导出管线
private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty
                ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked-video-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

// MARK: - 视频风格导出

/// 视频管线:AVAssetExportSession(最高质量,原始分辨率,保留音轨)
/// + AVMutableVideoComposition 逐帧 CIFilter(与照片共用 RecipeEngine.applyStyle,
/// 即同一张参数化色彩立方体 + 色温/暗角/强度混合/颗粒)。
/// 裁切走两段:先按裁切框导出一遍(层变换),再套风格——避免在
/// applyingCIFiltersWithHandler 里改 renderSize 导致画面被锚点裁掉。
/// 颗粒采样窗按帧时间平移,颗粒在视频里会动而不是冻在画面上。
@MainActor
final class VideoRecipeExporter: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var phase: String = ""

    private var session: AVAssetExportSession?
    private var cancelled = false

    struct VideoInfo {
        let previewFrame: UIImage
        let orientedSize: CGSize
        let durationSeconds: Double
    }

    enum ExportError: LocalizedError {
        case noVideoTrack
        case emptyDuration
        case exportFailed(String)
        case photoLibraryDenied

        var errorDescription: String? {
            switch self {
            case .noVideoTrack:
                return "文件里没有可用的视频轨,换一段视频试试。"
            case .emptyDuration:
                return "视频时长为零或读不出来,换一段视频试试。"
            case .exportFailed(let message):
                return message
            case .photoLibraryDenied:
                return "未获得相册添加权限,请在「设置」中允许本 App 添加照片后重试。"
            }
        }
    }

    func cancel() {
        cancelled = true
        session?.cancelExport()
    }

    /// 载入时检查:视频轨/时长/方向校正后尺寸 + 一帧预览图
    static func inspect(url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw ExportError.noVideoTrack }
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0.05 else { throw ExportError.emptyDuration }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let oriented = orientedSize(naturalSize: naturalSize, transform: transform)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let frameTime = CMTime(
            seconds: min(1.0, duration.seconds / 2), preferredTimescale: 600)
        let cgImage = try await generator.image(at: frameTime).image
        return VideoInfo(
            previewFrame: UIImage(cgImage: cgImage),
            orientedSize: oriented,
            durationSeconds: duration.seconds)
    }

    /// 导出整段视频,返回临时文件 URL(调用方负责删除)。
    func export(sourceURL: URL, recipe: BuiltInRecipe, strength: Double,
                grainSlider: Double, cropRect: CGRect?) async throws -> URL {
        cancelled = false
        await setProgress(0, phase: "准备导出…")

        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw ExportError.noVideoTrack }
        let duration = try await asset.load(.duration)
        guard duration.seconds > 0.05 else { throw ExportError.emptyDuration }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let frameRate = try await track.load(.nominalFrameRate)
        let oriented = Self.orientedSize(naturalSize: naturalSize, transform: transform)
        let frameDuration = CMTime(
            value: 1, timescale: Int32(max(1, Int(frameRate.rounded()))))

        var filterInputURL = sourceURL
        var renderSize = Self.evenSize(oriented)
        var tempFiles: [URL] = []
        defer { tempFiles.forEach { try? FileManager.default.removeItem(at: $0) } }

        // 第一段(仅裁切时):层变换裁切,音轨随导出保留
        if let cropRect {
            let cropPixels = CGRect(
                x: cropRect.minX * oriented.width, y: cropRect.minY * oriented.height,
                width: cropRect.width * oriented.width,
                height: cropRect.height * oriented.height)
            renderSize = Self.evenSize(cropPixels.size)
            let composition = AVMutableVideoComposition()
            composition.renderSize = renderSize
            composition.frameDuration = frameDuration
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            // 先按 preferredTransform 转正,再平移裁切框左上角到原点
            layer.setTransform(
                transform.concatenating(
                    CGAffineTransform(translationX: -cropPixels.minX,
                                      y: -cropPixels.minY)),
                at: .zero)
            instruction.layerInstructions = [layer]
            composition.instructions = [instruction]

            await setProgress(0, phase: "正在裁切视频…")
            let croppedURL = try await runExport(
                asset: asset, videoComposition: composition,
                progressRange: 0...0.45)
            tempFiles.append(croppedURL)
            filterInputURL = croppedURL
            if cancelled { throw CancellationError() }
        }

        // 第二段:逐帧套风格
        await setProgress(cropRect == nil ? 0 : 0.45, phase: "正在套用风格…")
        let filterAsset = AVURLAsset(url: filterInputURL)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let composition = AVMutableVideoComposition(
            asset: filterAsset, applyingCIFiltersWithHandler: { request in
                let seconds = request.compositionTime.seconds
                // 颗粒采样窗逐帧平移(确定性伪随机,避免颗粒冻结)
                let grainOffset = CGPoint(
                    x: (seconds * 173).truncatingRemainder(dividingBy: 997),
                    y: (seconds * 131).truncatingRemainder(dividingBy: 991))
                let styled = RecipeEngine.applyStyle(
                    to: request.sourceImage, recipe: recipe,
                    strength: strength, grainSlider: grainSlider,
                    grainOffset: grainOffset)
                request.finish(with: styled, context: ciContext)
            })
        composition.renderSize = renderSize
        composition.frameDuration = frameDuration

        let output = try await runExport(
            asset: filterAsset, videoComposition: composition,
            progressRange: (cropRect == nil ? 0 : 0.45)...1)
        await setProgress(1, phase: "导出完成")
        return output
    }

    /// 单段导出:最高质量预设(原始分辨率),轮询进度,支持取消。
    private func runExport(asset: AVAsset,
                           videoComposition: AVMutableVideoComposition,
                           progressRange: ClosedRange<Double>) async throws -> URL {
        // 优先 HEVC 最高质量(同分辨率、文件更小),不支持时回退通用最高质量
        let presets = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let preset = presets.contains(AVAssetExportPresetHEVCHighestQuality)
            ? AVAssetExportPresetHEVCHighestQuality
            : AVAssetExportPresetHighestQuality
        guard let exportSession = AVAssetExportSession(
            asset: asset, presetName: preset)
        else {
            throw ExportError.exportFailed("这段视频的格式不支持导出,换一段试试。")
        }
        let useMP4 = exportSession.compatibleFileTypes.contains(.mp4)
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yun-chuang-\(UUID().uuidString).\(useMP4 ? "mp4" : "mov")")
        exportSession.outputURL = outputURL
        exportSession.outputFileType = useMP4 ? .mp4 : .mov
        exportSession.shouldOptimizeForNetworkUse = false
        exportSession.videoComposition = videoComposition
        if let metadata = try? await asset.load(.metadata) {
            exportSession.metadata = metadata
        }
        session = exportSession
        defer { session = nil }

        // 进度轮询(导出在后台跑,这里只读 progress)
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                let fraction = Double(exportSession.progress)
                let mapped = progressRange.lowerBound
                    + (progressRange.upperBound - progressRange.lowerBound)
                    * min(max(fraction, 0), 1)
                await self?.setProgress(mapped, phase: self?.phase ?? "")
                if exportSession.status != .exporting
                    && exportSession.status != .waiting { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await withCheckedContinuation { continuation in
            exportSession.exportAsynchronously {
                continuation.resume()
            }
        }
        poller.cancel()

        switch exportSession.status {
        case .completed:
            return outputURL
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            throw CancellationError()
        default:
            try? FileManager.default.removeItem(at: outputURL)
            if cancelled { throw CancellationError() }
            throw ExportError.exportFailed(
                exportSession.error?.localizedDescription
                    ?? "导出中断,请重试;若反复失败,换一段视频试试。")
        }
    }

    @MainActor
    private func setProgress(_ value: Double, phase: String) {
        progress = min(max(value, 0), 1)
        if !phase.isEmpty { self.phase = phase }
    }

    /// 方向校正后的像素尺寸(preferredTransform 作用于自然尺寸)
    private static func orientedSize(naturalSize: CGSize,
                                     transform: CGAffineTransform) -> CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        return CGSize(width: abs(rect.width), height: abs(rect.height))
    }

    /// 编码器要求偶数边长:向下取偶,最少 16
    private static func evenSize(_ size: CGSize) -> CGSize {
        CGSize(
            width: max(16, floor(size.width / 2) * 2),
            height: max(16, floor(size.height / 2) * 2))
    }

    /// 存入相册(只申请「添加」权限)
    static func saveToPhotos(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw ExportError.photoLibraryDenied
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = fileURL.lastPathComponent
            options.shouldMoveFile = false
            request.addResource(with: .video, fileURL: fileURL, options: options)
        }
    }
}


// MARK: - 视频实时预览播放器(v5.5)

/// 云创视频预览:AVPlayer + AVMutableVideoComposition 逐帧套风格,
/// 与导出同一引擎(RecipeEngine),预览所见即导出所得(分辨率封顶
/// 1280 宽保流畅)。换风格/拖强度时重建合成,保留播放位置与状态。
@MainActor
final class RecipeVideoPlayer: ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isReady: Bool = false

    let player = AVPlayer()
    private var timeObserver: Any?
    private var currentURL: URL?
    private var loadGeneration = 0

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main) { [weak self] time in
            guard let self else { return }
            self.currentTime = time.seconds.isFinite ? time.seconds : 0
            if let item = self.player.currentItem,
               item.duration.seconds.isFinite, item.duration.seconds > 0 {
                self.duration = item.duration.seconds
            }
            self.isPlaying = self.player.rate > 0
        }
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isPlaying = false
                self?.player.seek(to: .zero)
                self?.currentTime = 0
            }
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    /// 载入/重建:recipe/strength/grain 变化时调用,保留进度。
    func load(url: URL, recipe: BuiltInRecipe, strength: Double, grain: Double) async {
        loadGeneration += 1
        let generation = loadGeneration
        let wasPlaying = player.rate > 0
        let resumeTime = player.currentTime()
        currentURL = url
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let naturalSize = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let assetDuration = try? await asset.load(.duration),
              generation == loadGeneration
        else { return }
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        var renderSize = CGSize(width: abs(rect.width), height: abs(rect.height))
        // 预览封顶 1280 宽,逐帧 CI 滤镜才跟得上实时播放
        if renderSize.width > 1280 {
            let scale = 1280 / renderSize.width
            renderSize = CGSize(width: 1280, height: renderSize.height * scale)
        }
        renderSize = CGSize(width: max(16, floor(renderSize.width / 2) * 2),
                            height: max(16, floor(renderSize.height / 2) * 2))
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let composition = AVMutableVideoComposition(
            asset: asset, applyingCIFiltersWithHandler: { request in
                let seconds = request.compositionTime.seconds
                let grainOffset = CGPoint(
                    x: (seconds * 173).truncatingRemainder(dividingBy: 997),
                    y: (seconds * 131).truncatingRemainder(dividingBy: 991))
                let styled = RecipeEngine.applyStyle(
                    to: request.sourceImage, recipe: recipe,
                    strength: strength, grainSlider: grain,
                    grainOffset: grainOffset)
                request.finish(with: styled, context: ciContext)
            })
        composition.renderSize = renderSize
        composition.frameDuration = CMTime(value: 1, timescale: 30)

        let item = AVPlayerItem(asset: asset)
        item.videoComposition = composition
        guard generation == loadGeneration else { return }
        player.replaceCurrentItem(with: item)
        duration = assetDuration.seconds.isFinite ? assetDuration.seconds : 0
        isReady = true
        if resumeTime.seconds > 0.1, resumeTime.seconds < duration - 0.2 {
            await player.seek(to: resumeTime)
        }
        if wasPlaying { player.play() }
        isPlaying = player.rate > 0
    }

    func togglePlay() {
        if player.rate > 0 {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0, currentTime >= duration - 0.15 {
                player.seek(to: .zero)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = min(max(seconds, 0), max(duration, 0))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        loadGeneration += 1
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isReady = false
        currentTime = 0
        duration = 0
        currentURL = nil
    }
}

/// AVPlayerLayer 包装:视频帧铺满给定区域(aspectFill)。
struct VideoPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: PlayerUIView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }
    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}


// MARK: - 放大预览(v5.9:双击打开,照片大尺寸居中,长按看原图)

extension RecipesView {
    /// 放大层:背景压暗,照片/视频按自身宽高比 aspect-fit 填满约 94% 宽 × 86% 高
    /// (竖图以高为准、横图以宽为准),标题与提示为浮层不挤占画面;
    /// 长按显示原图(按住多久显示多久),双指可再缩放,点背景或关闭按钮退出。
    /// v5.9 修复:旧版 maxHeight 只有区域一半,竖图又窄又小;且 VStack 标题/提示
    /// 继续挤压。现显式计算 fitted 尺寸并精确 frame,横竖图都够大。
    var enlargedPreviewOverlay: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.78)
                    .ignoresSafeArea()
                    .onTapGesture { closeEnlarged() }
                if isVideoMode {
                    enlargedVideo(geo: geo)
                } else if let display = enlargedShowOriginal
                    ? sourceImage : (renderedImage ?? sourceImage) {
                    enlargedPhoto(display: display, geo: geo)
                } else {
                    ProgressView().tint(.white)
                }
                VStack {
                    HStack {
                        Text(enlargedShowOriginal
                             ? (isVideoMode ? "原视频帧" : "原图")
                             : selectedRecipe.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .allowsHitTesting(false)
                        Spacer()
                        Button { closeEnlarged() } label: {
                            Image(systemName: "xmark")
                                .font(.headline.weight(.bold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭放大预览")
                    }
                    Spacer()
                    if isVideoMode {
                        videoControls
                            .frame(maxWidth: min(geo.size.width * 0.94, 720))
                            .padding(.bottom, 10)
                    }
                    Text(isVideoMode ? "长按看原视频帧 · 拖动上方进度条 · 双击或点背景关闭" : "长按看原图 · 双指缩放 · 双击复位 · 点背景关闭")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, isPhone ? 12 : 20)
                .padding(.vertical, isPhoneLandscape ? 8 : 14)
            }
        }
        .transition(.opacity)
        .zIndex(10)
    }

    /// 按宽高比 aspect-fit 计算放大尺寸:盒子为区域 94% 宽 × 86% 高。
    private func enlargedFittedSize(aspect: CGFloat, geo: GeometryProxy,
                                    heightFraction: CGFloat = 0.86) -> CGSize {
        let safeAspect = (aspect.isFinite && aspect > 0.05) ? aspect : 1
        let boxW = max(geo.size.width * 0.94, 1)
        let boxH = max(geo.size.height * heightFraction, 1)
        let w = min(boxW, boxH * safeAspect)
        return CGSize(width: w, height: w / safeAspect)
    }

    @ViewBuilder
    private func enlargedPhoto(display: UIImage, geo: GeometryProxy) -> some View {
        // 尺寸基准用套 LUT 结果图(裁切后比例),长按切原图时画面框不跳动
        let base = renderedImage ?? sourceImage ?? display
        let aspect = base.size.height > 0 ? base.size.width / base.size.height : 1
        let fitted = enlargedFittedSize(aspect: aspect, geo: geo)
        Image(uiImage: display)
            .resizable()
            .scaledToFit()
            .allowsHitTesting(false)
            .frame(width: fitted.width, height: fitted.height)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.5), radius: 24, x: 0, y: 10)
            .scaleEffect(enlargedZoom)
            .offset(enlargedPan)
            .overlay {
                PreviewGestureLayer(
                    onDoubleTap: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            enlargedZoom = 1
                            enlargedBaseZoom = 1
                            enlargedPan = .zero
                            enlargedBasePan = .zero
                        }
                    },
                    onLongPress: { pressing in
                        enlargedShowOriginal = pressing
                    },
                    onPinch: { scale, ended in
                        if ended {
                            enlargedBaseZoom = enlargedZoom
                            if enlargedZoom <= 1.01 {
                                enlargedZoom = 1
                                enlargedBaseZoom = 1
                                enlargedPan = .zero
                                enlargedBasePan = .zero
                            }
                        } else {
                            enlargedZoom = min(max(enlargedBaseZoom * scale, 1), 5)
                        }
                    },
                    onPan: { translation, ended in
                        if ended {
                            enlargedBasePan = enlargedPan
                        } else if enlargedZoom > 1.01 {
                            let maxX = fitted.width * (enlargedZoom - 1) / 2
                            let maxY = fitted.height * (enlargedZoom - 1) / 2
                            enlargedPan = CGSize(
                                width: min(max(enlargedBasePan.width + translation.width, -maxX), maxX),
                                height: min(max(enlargedBasePan.height + translation.height, -maxY), maxY))
                        }
                    },
                    panEnabled: enlargedZoom > 1.01)
                    .frame(width: fitted.width, height: fitted.height)
            }
    }

    @ViewBuilder
    private func enlargedVideo(geo: GeometryProxy) -> some View {
        // 视频给底部控制条留位:盒子高 78%,仍远大于旧版 62%
        let fitted = enlargedFittedSize(aspect: previewAspect, geo: geo,
                                        heightFraction: 0.78)
        ZStack {
            VideoPlayerLayerView(player: videoPlayer.player)
                .allowsHitTesting(false)
            if enlargedShowOriginal, let original = sourceImage {
                Image(uiImage: original)
                    .resizable().scaledToFit()
                    .allowsHitTesting(false)
            }
        }
        .frame(width: fitted.width, height: fitted.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 24, x: 0, y: 10)
        .overlay {
            PreviewGestureLayer(
                onDoubleTap: { closeEnlarged() },
                onLongPress: { pressing in
                    enlargedShowOriginal = pressing
                })
                .frame(width: fitted.width, height: fitted.height)
        }
    }

    func closeEnlarged() {
        enlargedShowOriginal = false
        withAnimation(.easeInOut(duration: 0.2)) { showEnlarged = false }
    }
}


// MARK: - UIKit 手势层(v5.3)

/// 透明 UIKit 手势层:双击 / 长按 / 捏合 / 拖动全部用 UIKit 识别器。
/// 原因:SwiftUI 手势叠在 ScrollView 里互相抢占,长按原图只闪一下就被
/// 滚动/单击取消;UIKit 识别器状态机明确,长按按住多久回调多久。
/// 长按与其它手势互斥;捏合与拖动可同时(缩放后平移)。
struct PreviewGestureLayer: UIViewRepresentable {
    var onDoubleTap: (() -> Void)? = nil
    var onLongPress: ((Bool) -> Void)? = nil
    var onPinch: ((CGFloat, Bool) -> Void)? = nil
    var onPan: ((CGSize, Bool) -> Void)? = nil
    var longPressDuration: TimeInterval = 0.25
    /// 拖动只在已缩放时启用,未缩放时不抢页面滚动
    var panEnabled: Bool = true

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        let c = context.coordinator

        if onDoubleTap != nil {
            let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.handleDoubleTap))
            tap.numberOfTapsRequired = 2
            tap.cancelsTouchesInView = true
            view.addGestureRecognizer(tap)
            c.doubleTap = tap
        }
        if onLongPress != nil {
            let press = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.handleLongPress(_:)))
            press.minimumPressDuration = longPressDuration
            press.allowableMovement = 40
            press.cancelsTouchesInView = true
            press.delegate = c
            view.addGestureRecognizer(press)
            c.longPress = press
        }
        if onPinch != nil {
            let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.handlePinch(_:)))
            pinch.delegate = c
            view.addGestureRecognizer(pinch)
            c.pinch = pinch
        }
        if onPan != nil {
            let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.handlePan(_:)))
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1
            pan.delegate = c
            view.addGestureRecognizer(pan)
            c.pan = pan
        }
        // 双击优先于拖动判定,避免双击被拖动吞掉
        if let tap = c.doubleTap, let pan = c.pan {
            pan.require(toFail: tap)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.pan?.isEnabled = panEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PreviewGestureLayer
        weak var doubleTap: UITapGestureRecognizer?
        weak var longPress: UILongPressGestureRecognizer?
        weak var pinch: UIPinchGestureRecognizer?
        weak var pan: UIPanGestureRecognizer?
        private var panStart: CGPoint = .zero

        init(parent: PreviewGestureLayer) { self.parent = parent }

        @objc func handleDoubleTap() { parent.onDoubleTap?() }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                parent.onLongPress?(true)
            case .ended, .cancelled, .failed:
                parent.onLongPress?(false)
            default:
                break
            }
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed:
                parent.onPinch?(recognizer.scale, false)
            case .ended, .cancelled, .failed:
                parent.onPinch?(recognizer.scale, true)
            default:
                break
            }
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                panStart = recognizer.translation(in: recognizer.view)
                parent.onPan?(.zero, false)
            case .changed:
                let t = recognizer.translation(in: recognizer.view)
                parent.onPan?(CGSize(width: t.x - panStart.x, height: t.y - panStart.y), false)
            case .ended, .cancelled, .failed:
                let t = recognizer.translation(in: recognizer.view)
                parent.onPan?(CGSize(width: t.x - panStart.x, height: t.y - panStart.y), true)
            default:
                break
            }
        }

        /// 捏合+拖动可同时;长按与其它手势互斥(长按期间不触发拖动/捏合/双击)
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === longPress || other === longPress { return false }
            return true
        }
    }
}
