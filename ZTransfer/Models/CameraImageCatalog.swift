import Foundation

/// 相机实拍图目录:把 PTP DeviceInfo 型号(如 "Z 6_2"、"ILCE-7M4")、
/// 有线设备名(如 "NIKON Z 6_2"、"Sony ILCE-7M4")或已格式化的显示名
/// (如 "Nikon Z6 II"、"Sony a7 IV")映射到 Assets.xcassets 里的机身实拍图。
///
/// 归一化规则:大写,α→A,去掉空格/下划线/连字符/点,再剥掉 NIKON/SONY 前缀,
/// 因此 "Z 6_2" / "Z6II" / "NIKON Z 6_2" 都能命中同一机型。
/// 未收录的同族机型(如 a7R III、ZV-E10)借用最近的兄弟机型照片,显示名仍用本机型;
/// 完全未知的型号回退到品牌通用图(尼康 Z6 II / 索尼 a7 IV),显示名保留原始型号。
struct CameraImageInfo: Equatable {
    /// Assets.xcassets 中的 imageset 名,如 "cam_nikon_z6ii"
    let assetName: String
    /// 展示用型号名,如 "Nikon Z6 II"
    let displayName: String
    let brand: CameraBrand
    /// true 表示借用了兄弟机型或品牌通用图(非本机型实拍)
    let isFallbackImage: Bool
}

enum CameraImageCatalog {

    /// 品牌通用图:未连接 / 型号未知时展示
    static func generic(for brand: CameraBrand) -> CameraImageInfo {
        switch brand {
        case .nikon:
            return CameraImageInfo(assetName: "cam_nikon_z6ii",
                                   displayName: "Nikon Z 系列",
                                   brand: .nikon, isFallbackImage: true)
        case .sony:
            return CameraImageInfo(assetName: "cam_sony_a7iv",
                                   displayName: "Sony α 系列",
                                   brand: .sony, isFallbackImage: true)
        }
    }

    /// 按原始型号字符串查图。brand 用于未知型号时选通用图,
    /// 也用于消歧(同名代码优先匹配当前品牌)。
    static func info(for rawModel: String?, brand: CameraBrand) -> CameraImageInfo {
        let raw = (rawModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = normalize(raw)
        guard !key.isEmpty else { return generic(for: brand) }

        // 品牌通用文案("Nikon Z 系列" / "Sony α 系列")直接走通用图
        if key == "Z" || key == "ALPHA" || key == "A" {
            return generic(for: brand)
        }

        if let entry = table[key] {
            // 品牌隔离:型号属于另一品牌时绝不把对方机身图/
            // 显示名带到当前品牌页,只给当前品牌通用图。
            guard entry.brand == brand else { return generic(for: brand) }
            return entry
        }
        // 未知型号若证据指向另一品牌,同样不带对方型号名过来
        if let actual = CameraBrand.inferred(model: raw), actual != brand {
            return generic(for: brand)
        }
        // 未知型号:通用图 + 原始型号名,不冒充具体机型
        var fallback = generic(for: brand)
        if !raw.isEmpty {
            fallback = CameraImageInfo(assetName: fallback.assetName,
                                       displayName: raw,
                                       brand: brand, isFallbackImage: true)
        }
        return fallback
    }

    /// 归一化:大写、α→A、去掉空格/下划线/连字符/点/斜杠,剥品牌前缀与「系列」后缀
    static func normalize(_ raw: String) -> String {
        var text = raw.uppercased()
            .replacingOccurrences(of: "Α", with: "A")   // 大写 Alpha
            .replacingOccurrences(of: "α", with: "A")
        text = text.replacingOccurrences(of: "系列", with: "")
        let stripped = text.unicodeScalars.filter {
            !CharacterSet(charactersIn: " \t\n_-./·").contains($0)
        }
        var key = String(String.UnicodeScalarView(stripped))
        for prefix in ["NIKON", "SONY"] where key.hasPrefix(prefix) {
            key = String(key.dropFirst(prefix.count))
            break
        }
        return key
    }

    // MARK: - 机型表(键为归一化后的型号代码)

    private static func nikon(_ asset: String, _ name: String,
                              fallback: Bool = false) -> CameraImageInfo {
        CameraImageInfo(assetName: asset, displayName: name,
                        brand: .nikon, isFallbackImage: fallback)
    }

    private static func sony(_ asset: String, _ name: String,
                             fallback: Bool = false) -> CameraImageInfo {
        CameraImageInfo(assetName: asset, displayName: name,
                        brand: .sony, isFallbackImage: fallback)
    }

    private static let table: [String: CameraImageInfo] = {
        var t: [String: CameraImageInfo] = [:]
        func add(_ keys: [String], _ info: CameraImageInfo) {
            for key in keys { t[key] = info }
        }

        // Nikon Z 系列(PTP 型号形如 "Z 9"、"Z 6_2"、"Z fc"、"Z R")
        add(["Z9"], nikon("cam_nikon_z9", "Nikon Z9"))
        add(["Z8"], nikon("cam_nikon_z8", "Nikon Z8"))
        add(["Z7II", "Z72", "Z7MK2", "Z7MARKII"], nikon("cam_nikon_z7ii", "Nikon Z7 II"))
        add(["Z7"], nikon("cam_nikon_z7", "Nikon Z7"))
        add(["Z6III", "Z63", "Z6MK3", "Z6MARKIII"], nikon("cam_nikon_z6iii", "Nikon Z6 III"))
        add(["Z6II", "Z62", "Z6MK2", "Z6MARKII"], nikon("cam_nikon_z6ii", "Nikon Z6 II"))
        add(["Z6"], nikon("cam_nikon_z6", "Nikon Z6"))
        add(["Z5II", "Z52", "Z5MK2", "Z5MARKII"], nikon("cam_nikon_z5ii", "Nikon Z5 II"))
        add(["Z5"], nikon("cam_nikon_z5", "Nikon Z5"))
        add(["ZF"], nikon("cam_nikon_zf", "Nikon Zf"))
        add(["Z50II", "Z502", "Z50MK2", "Z50MARKII"], nikon("cam_nikon_z50ii", "Nikon Z50 II"))
        add(["Z50"], nikon("cam_nikon_z50", "Nikon Z50"))
        add(["Z30"], nikon("cam_nikon_z30", "Nikon Z30"))
        add(["ZFC"], nikon("cam_nikon_zfc", "Nikon Zfc"))
        add(["ZR"], nikon("cam_nikon_zr", "Nikon ZR"))

        // Sony α / ZV / FX 系列(PTP 型号形如 "ILCE-7M4"、"ILCE-1"、"ZV-E10M2"、"ILME-FX3")
        add(["ILCE1M2", "A1II", "A1MK2", "ALPHA1II"], sony("cam_sony_a1ii", "Sony a1 II"))
        add(["ILCE1", "A1", "ALPHA1"], sony("cam_sony_a1", "Sony a1"))
        add(["ILCE9M3", "A9III", "A9MK3", "ALPHA9III"], sony("cam_sony_a9iii", "Sony a9 III"))
        add(["ILCE7RM5", "A7RV", "ALPHA7RV"], sony("cam_sony_a7rv", "Sony a7R V"))
        add(["ILCE7RM4", "ILCE7RM4A", "A7RIV", "A7RIVA", "ALPHA7RIV"],
            sony("cam_sony_a7riv", "Sony a7R IV"))
        add(["ILCE7SM3", "A7SIII", "ALPHA7SIII"], sony("cam_sony_a7siii", "Sony a7S III"))
        add(["ILCE7M4", "A7IV", "ALPHA7IV"], sony("cam_sony_a7iv", "Sony a7 IV"))
        add(["ILCE7M3", "A7III", "ALPHA7III"], sony("cam_sony_a7iii", "Sony a7 III"))
        add(["ILCE7CM2", "A7CII", "ALPHA7CII"], sony("cam_sony_a7cii", "Sony a7C II"))
        add(["ILCE7CR", "A7CR", "ALPHA7CR"], sony("cam_sony_a7cr", "Sony a7CR"))
        add(["ZVE1"], sony("cam_sony_zve1", "Sony ZV-E1"))
        add(["ZVE10M2", "ZVE10II", "ZVE10MK2"], sony("cam_sony_zve10ii", "Sony ZV-E10 II"))
        add(["ILCE6700", "A6700", "ALPHA6700"], sony("cam_sony_a6700", "Sony a6700"))
        add(["ILCE6400", "A6400", "ALPHA6400"], sony("cam_sony_a6400", "Sony a6400"))
        add(["ILMEFX3", "FX3"], sony("cam_sony_fx3", "Sony FX3"))
        add(["ILMEFX30", "FX30"], sony("cam_sony_fx30", "Sony FX30"))

        // 未单独收录照片的同族机型:借最近兄弟机型的图,显示名用本机型
        add(["ILCE7RM2", "A7RII"], sony("cam_sony_a7riv", "Sony a7R II", fallback: true))
        add(["ILCE6300", "A6300"], sony("cam_sony_a6400", "Sony a6300", fallback: true))
        add(["ILCE6500", "A6500"], sony("cam_sony_a6700", "Sony a6500", fallback: true))
        add(["ILCE6000", "A6000"], sony("cam_sony_a6400", "Sony a6000", fallback: true))
        add(["ILCE9M2", "A9II"], sony("cam_sony_a9iii", "Sony a9 II", fallback: true))
        add(["ILCE9", "A9"], sony("cam_sony_a9iii", "Sony a9", fallback: true))
        add(["ILCE7RM3", "A7RIII"], sony("cam_sony_a7riv", "Sony a7R III", fallback: true))
        add(["ILCE7SM2", "A7SII"], sony("cam_sony_a7siii", "Sony a7S II", fallback: true))
        add(["ILCE7M5", "A7V"], sony("cam_sony_a7iv", "Sony a7 V", fallback: true))
        add(["ILCE7M2", "A7II"], sony("cam_sony_a7iii", "Sony a7 II", fallback: true))
        add(["ILCE7C", "A7C"], sony("cam_sony_a7cii", "Sony a7C", fallback: true))
        add(["ZVE10"], sony("cam_sony_zve10ii", "Sony ZV-E10", fallback: true))
        add(["ILCE6600", "A6600"], sony("cam_sony_a6700", "Sony a6600", fallback: true))
        add(["ILCE6100", "A6100"], sony("cam_sony_a6400", "Sony a6100", fallback: true))
        add(["ILMEFX2", "FX2"], sony("cam_sony_fx3", "Sony FX2", fallback: true))

        return t
    }()
}


// MARK: - 索尼机型世代档案(1.2/build 20)
//
// 覆盖 a1/a1II、a9/a9II/a9III、a7SII/SIII、a7RII/III/IV/V、
// a7C/CII/CR、a7III/IV/V、ZV-E1/E10/E10II、
// a6000/6100/6300/6400/6500/6600/6700、FX3/FX30(/FX2)。
// 世代只决定「先试哪条序列 + 给什么指引」,不做硬拦截:
// 每条序列失败都会按顺序退到下一条(见 PTPIPClient/WiredPTPClient
// 的 GetStorageIDs 轮询升级),未知型号按 current 处理。

enum SonyGeneration: String {
    /// 2014–2017:a7SII/a7RII/a6300/a6500/a9 等。无访问认证概念;
    /// SDIO_OpenSession(0x9210)与内容传输模式可能不存在或行为不同,
    /// 协议版本先报 2.00;标准 OpenSession 优先。
    case legacy
    /// 2018–2020:a7III/a7RIII/a6400/a6100/a6600/a9II/ZV-E10/a7C。
    /// SDIO 序列基本齐全,访问认证可关(或无此项),协议 3.00→2.00。
    case transitional
    /// 2020 后主流:a1/a7SIII/a7IV/a7RV/a9III/a6700/ZV-E1/E10II/FX3/FX30 等。
    /// FunctionMode=2 + 内容传输模式(2,1,0);访问认证可关/不配对连接。
    case current
    /// A7M5 等最新机型:访问认证固定开启、菜单无关闭项,
    /// PTP/IP 只在 SSH 隧道内,无线直连会被挡(有线不受影响)。
    case authFixed
    case unknown

    var label: String {
        switch self {
        case .legacy: return "早期机型"
        case .transitional: return "过渡机型"
        case .current: return "主流机型"
        case .authFixed: return "新机型(访问认证固定开启)"
        case .unknown: return "未知型号(按主流机型处理)"
        }
    }

    /// 无线连接指引(按世代;连接页与失败文案共用)
    var wirelessGuidance: String {
        switch self {
        case .legacy:
            return "早期索尼:相机 网络/无线→发送到电脑或遥控拍摄相关功能开启后加入相机热点;这类机型没有「访问认证」开关,不用找。若无线读不到卡,优先改有线并在 USB 连接模式里试「影像传输/MTP」。"
        case .transitional:
            return "索尼:相机 网络→连接/遥控拍摄→遥控拍摄功能开启,选「Wi-Fi Direct 信息」加入热点;断开智能手机连接占用;若有「访问认证」请关闭,或开启「不配对连接」。「智能手机连接」是另一套协议,连不上。"
        case .current, .unknown:
            return "索尼:相机 网络→连接/遥控拍摄→遥控拍摄功能开启,选「Wi-Fi Direct 信息」加入热点(默认 192.168.122.1);断开智能手机连接;关闭「访问认证」或开启「不配对连接」。相机屏幕显示「正在从遥控连接的设备导入…」说明已进入内容传输,App 会等待存储卡就绪(最长约 30 秒),请勿退出该界面。"
        case .authFixed:
            return "A7M5 等新机型「访问认证」固定开启、无法关闭,PTP/IP 只在 SSH 隧道内,无线直连会被挡住(不是 IP 填错);在连接页填入用户名/密码/指纹后 App 自动走 SSH 隧道。访问认证信息在相机 网络→网络选项→访问认证信息。"
        }
    }

    /// SDIO_GetExtDeviceInfo 先报的协议版本顺序
    var protocolVersions: [UInt32] {
        self == .legacy ? [0x00C8, 0x012C] : [0x012C, 0x00C8]
    }

    /// 是否先试 SDIO_OpenSession(FunctionMode);早期机型先标准会话
    var prefersSDIOOpenSession: Bool { self != .legacy }
}

struct SonyModelProfile: Equatable {
    let displayName: String
    let generation: SonyGeneration
    /// 归一化型号代码,如 ILCE7M4
    let code: String

    static let unknown = SonyModelProfile(
        displayName: "Sony α 系列", generation: .unknown, code: "")

    /// 按 DeviceInfo 型号 / InitCommandAck 相机名 / 有线设备名识别。
    /// 识别不到返回 nil(调用方按 unknown 处理,不阻断连接)。
    static func detect(rawModel: String?) -> SonyModelProfile? {
        let key = CameraImageCatalog.normalize(rawModel ?? "")
        guard !key.isEmpty else { return nil }
        if let hit = table[key] { return hit }
        // 相机名可能带后缀(如 ILCE7M4 + 序列号片段):前缀匹配最长键
        let prefixHit = table.keys
            .filter { key.hasPrefix($0) }
            .max(by: { $0.count < $1.count })
        if let prefixHit { return table[prefixHit] }
        return nil
    }

    private static let table: [String: SonyModelProfile] = {
        var t: [String: SonyModelProfile] = [:]
        func add(_ keys: [String], _ name: String, _ gen: SonyGeneration) {
            for key in keys {
                t[key] = SonyModelProfile(displayName: name, generation: gen, code: key)
            }
        }
        // 主流 / 最新
        add(["ILCE1M2", "A1II"], "Sony a1 II", .current)
        add(["ILCE1", "A1"], "Sony a1", .current)
        add(["ILCE9M3", "A9III"], "Sony a9 III", .current)
        add(["ILCE7SM3", "A7SIII"], "Sony a7S III", .current)
        add(["ILCE7RM5", "A7RV"], "Sony a7R V", .current)
        add(["ILCE7RM4", "ILCE7RM4A", "A7RIV"], "Sony a7R IV", .current)
        add(["ILCE7M4", "A7IV"], "Sony a7 IV", .current)
        add(["ILCE7M5", "A7V"], "Sony a7 V", .authFixed)
        add(["ILCE7CM2", "A7CII"], "Sony a7C II", .current)
        add(["ILCE7CR", "A7CR"], "Sony a7CR", .current)
        add(["ZVE1"], "Sony ZV-E1", .current)
        add(["ZVE10M2", "ZVE10II"], "Sony ZV-E10 II", .current)
        add(["ILCE6700", "A6700"], "Sony a6700", .current)
        add(["ILMEFX3", "FX3"], "Sony FX3", .current)
        add(["ILMEFX30", "FX30"], "Sony FX30", .current)
        add(["ILMEFX2", "FX2"], "Sony FX2", .current)
        // 过渡
        add(["ILCE9M2", "A9II"], "Sony a9 II", .transitional)
        add(["ILCE7RM3", "A7RIII"], "Sony a7R III", .transitional)
        add(["ILCE7M3", "A7III"], "Sony a7 III", .transitional)
        add(["ILCE7C", "A7C"], "Sony a7C", .transitional)
        add(["ZVE10"], "Sony ZV-E10", .transitional)
        add(["ILCE6100", "A6100"], "Sony a6100", .transitional)
        add(["ILCE6400", "A6400"], "Sony a6400", .transitional)
        add(["ILCE6600", "A6600"], "Sony a6600", .transitional)
        // 早期
        add(["ILCE9", "A9"], "Sony a9", .legacy)
        add(["ILCE7SM2", "A7SII"], "Sony a7S II", .legacy)
        add(["ILCE7RM2", "A7RII"], "Sony a7R II", .legacy)
        add(["ILCE7M2", "A7II"], "Sony a7 II", .legacy)
        add(["ILCE6000", "A6000"], "Sony a6000", .legacy)
        add(["ILCE6300", "A6300"], "Sony a6300", .legacy)
        add(["ILCE6500", "A6500"], "Sony a6500", .legacy)
        return t
    }()
}
