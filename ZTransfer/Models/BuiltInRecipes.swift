import SwiftUI
import UIKit
import CoreImage
import Foundation

/// 内置风格库(v5:云创 / RED / ARRI / 哈苏 / 飞思 / 富士 / 柯达 / 松下 / 经典,共 123 款)
///
/// 设计原则:打开 App 就有现成风格,点一下套用,
/// 拖强度滑杆,导出。绝不让用户自己下载/导入/管理 NP3 或 LUT 文件。
///
/// 诚实说明:这里全部是我们自己定义的参数化风格复刻,近似各品牌
/// 色彩方向,不打包、也不冒充尼康/RED/ARRI/哈苏/飞思/富士/柯达/松下官方 LUT/NP3 文件。
/// 引擎作用于 JPEG/预览图,导出 JPEG,原图不动。
struct BuiltInRecipe: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    /// 品牌分组:云创 / RED / ARRI / 哈苏 / 飞思 / 富士 / 柯达 / 松下 / 经典
    let group: String
    /// 子标签:电影 / 负片 / 人像 / 风光 / 日常 / 纪实 / 黑白 …
    let category: String
    // 外观参数:-100...100,0 为中性(exposure 为 -50...50)
    var contrast: Double = 0
    var saturation: Double = 0
    var temperature: Double = 0   // 正=暖,负=冷
    var tint: Double = 0          // 正=品红,负=绿
    var fade: Double = 0          // 褪色/黑位抬升
    var vignette: Double = 0
    var grain: Double = 0
    var exposure: Double = 0      // -50...50
    var monochrome: Bool = false
    /// 阴影分离色调:-100...100,负=阴影偏青,正=品红/暖调
    var splitTone: Double = 0
    /// 高光色调:-100...100,负=高光偏冷蓝,正=高光偏金黄
    var highlightTone: Double = 0
    var highlights: Double = 0    // 正=提亮高光,负=压高光
    var shadows: Double = 0       // 正=提阴影,负=压阴影
    var blackPoint: Double = 0    // 正=抬黑位,负=压黑位(更扎实)
    var vibrance: Double = 0      // 自然饱和度(优先抬低饱和色)
    var sepia: Double = 0         // 0...100 棕褐色调混合
    // 选择性色相偏移(度,-60...60)与饱和度增减(-100...100)
    var hueRed: Double = 0        // ~0°
    var hueSkin: Double = 0       // 肤色/橙 ~30°
    var hueYellow: Double = 0     // ~55°
    var hueGreen: Double = 0      // ~120°,正=偏青,负=偏黄绿
    var hueBlue: Double = 0       // ~220°,负=偏青,正=偏紫
    var satRed: Double = 0
    var satSkin: Double = 0
    var satYellow: Double = 0
    var satGreen: Double = 0
    var satBlue: Double = 0

    /// 缩略图生成前的占位渐变(按分组/色调方向推导)
    var previewColors: [Color] {
        if monochrome {
            return sepia > 30
                ? [Color(red: 0.88, green: 0.76, blue: 0.58), Color(red: 0.38, green: 0.28, blue: 0.18)]
                : [Color(white: 0.85), Color(white: 0.15)]
        }
        switch group {
        case "云创":
            return splitTone < -25
                ? [Color(red: 0.20, green: 0.55, blue: 0.62), Color(red: 0.08, green: 0.22, blue: 0.38)]
                : [Color(red: 0.35, green: 0.62, blue: 0.92), Color(red: 0.10, green: 0.30, blue: 0.62)]
        case "RED":
            return [Color(red: 0.16, green: 0.16, blue: 0.18), Color(red: 0.72, green: 0.10, blue: 0.12)]
        case "ARRI":
            return [Color(red: 0.45, green: 0.62, blue: 0.78), Color(red: 0.14, green: 0.28, blue: 0.44)]
        case "哈苏":
            return [Color(red: 0.72, green: 0.78, blue: 0.82), Color(red: 0.30, green: 0.38, blue: 0.46)]
        case "飞思":
            return [Color(red: 0.58, green: 0.52, blue: 0.70), Color(red: 0.24, green: 0.20, blue: 0.38)]
        case "富士":
            return [Color(red: 0.30, green: 0.68, blue: 0.52), Color(red: 0.12, green: 0.38, blue: 0.36)]
        case "柯达":
            return [Color(red: 0.96, green: 0.72, blue: 0.32), Color(red: 0.62, green: 0.36, blue: 0.16)]
        case "松下":
            return [Color(red: 0.30, green: 0.52, blue: 0.88), Color(red: 0.12, green: 0.24, blue: 0.52)]
        default:
            return [Color(red: 0.55, green: 0.70, blue: 0.88), Color(red: 0.25, green: 0.40, blue: 0.62)]
        }
    }
}

enum RecipeLibrary {
    /// 分组顺序(筛选标签顺序)
    static let groups: [String] = ["云创", "RED", "ARRI", "哈苏", "飞思", "富士", "柯达", "松下", "经典"]

    /// 兼容旧 API:分类即分组
    static var categories: [String] { groups }

    static func recipes(in group: String) -> [BuiltInRecipe] {
        all.filter { $0.group == group }
    }

    /// 紧凑构造器:短参数名,便于维护近百款预设
    private static func r(
        _ id: String, _ name: String, _ subtitle: String,
        _ group: String, _ category: String,
        c: Double = 0, s: Double = 0, temp: Double = 0, tint: Double = 0,
        fade: Double = 0, vig: Double = 0, grain: Double = 0, exp: Double = 0,
        mono: Bool = false, split: Double = 0, hiTone: Double = 0,
        hi: Double = 0, sh: Double = 0, bp: Double = 0,
        vib: Double = 0, sepia: Double = 0,
        hR: Double = 0, hSkin: Double = 0, hY: Double = 0,
        hG: Double = 0, hB: Double = 0,
        sR: Double = 0, sSkin: Double = 0, sY: Double = 0,
        sG: Double = 0, sB: Double = 0
    ) -> BuiltInRecipe {
        BuiltInRecipe(
            id: id, name: name, subtitle: subtitle, group: group, category: category,
            contrast: c, saturation: s, temperature: temp, tint: tint,
            fade: fade, vignette: vig, grain: grain, exposure: exp,
            monochrome: mono, splitTone: split, highlightTone: hiTone,
            highlights: hi, shadows: sh, blackPoint: bp,
            vibrance: vib, sepia: sepia,
            hueRed: hR, hueSkin: hSkin, hueYellow: hY, hueGreen: hG, hueBlue: hB,
            satRed: sR, satSkin: sSkin, satYellow: sY, satGreen: sG, satBlue: sB)
    }

    static let all: [BuiltInRecipe] = [
        // MARK: 云创 · CineBias 系列(by RED)
        r("nikon-cinebias-r1", "R1 CineBias", "by RED · 电影感 · 青影暖肤", "云创", "电影",
          c: 18, s: -6, temp: 4, fade: 6, vig: 14, grain: 3,
          split: -30, hiTone: 25, hi: -15, sh: -10, sSkin: 5, sB: 15),
        r("nikon-cinebias-r2", "R2 CineBias-T 冷色氛围", "by RED · 冷调氛围 · 压暗情绪", "云创", "电影",
          c: 14, s: -14, temp: -26, tint: -6, fade: 8, vig: 16, grain: 3, exp: -4,
          split: -45, hiTone: -20, hB: -8, sB: 20),
        r("nikon-cinebias-r3", "R3 CineBias-C 青色对比", "by RED · 强青调 · 高对比", "云创", "电影",
          c: 26, s: -4, temp: -10, tint: -14, fade: 2, vig: 18, grain: 3,
          split: -60, hiTone: 10, hG: 18, sG: -15, sB: 25),
        r("nikon-cinebias-r4", "R4 CineBias-CC 黑色电影", "by RED · 深黑位 · 低饱和硬调", "云创", "电影",
          c: 34, s: -28, temp: -6, fade: -10, vig: 26, grain: 4, exp: -8,
          split: -25, hi: -20, sh: -25, bp: -25),
        r("nikon-cinebias-r5", "R5 CineBias WC 颗粒光晕", "by RED · 浓颗粒 · 暖光晕感", "云创", "电影",
          c: 10, s: -8, temp: 14, fade: 16, vig: 20, grain: 11, exp: 4,
          split: 20, hiTone: 35, hi: 20),
        r("nikon-cinebias-r6", "R6 CineBias-TC 绿色边缘", "by RED · 绿调边缘 · 冷冽", "云创", "电影",
          c: 16, temp: -8, tint: -22, fade: 6, vig: 18, grain: 3,
          split: -35, hG: -15, sG: 30),
        r("nikon-cinebias-r7", "R7 CineBias Offset", "by RED · 胶印暖调 · 红橙突出", "云创", "电影",
          c: 20, s: 8, temp: 10, tint: 8, fade: 10, vig: 12, grain: 4,
          split: 15, hiTone: 30, sR: 15, sSkin: 10),
        r("nikon-cinebias-r8", "R8 CineBias Achromic 黑白", "by RED · 纯黑白 · 电影灰阶", "云创", "黑白",
          c: 30, fade: 4, vig: 20, grain: 6, exp: -2, mono: true, split: -10),
        r("nikon-cinebias-r9", "R9 CineBias Bleach Bypass 漂白", "by RED · 漂白工艺 · 银盐硬调", "云创", "电影",
          c: 32, s: -45, temp: -4, fade: -6, vig: 18, grain: 5,
          split: -20, hi: -10, bp: -15),
        // MARK: 云创 · Negative Film 系列(by Nikon)
        r("nikon-neg-cyan", "Negative Film Cyan 01a", "by Nikon · 负片青调", "云创", "负片",
          c: -6, s: -12, temp: -18, tint: -20, fade: 18, grain: 4, exp: 4,
          split: -55, hiTone: -15, hG: 20, sB: 20),
        r("nikon-neg-blue", "Negative Film Blue 01a", "by Nikon · 负片蓝调", "云创", "负片",
          c: -4, s: -10, temp: -34, tint: 6, fade: 16, grain: 4, exp: 2,
          split: -40, hiTone: -35, sB: 30),
        r("nikon-neg-yellow", "Negative Film Yellow 01a", "by Nikon · 负片黄调", "云创", "负片",
          c: -6, s: -6, temp: 30, tint: -8, fade: 20, grain: 4, exp: 6,
          split: 25, hiTone: 45, sY: 25),
        r("nikon-neg-yellow-cyan", "Negative Film Yellow&Cyan 01a", "by Nikon · 黄高光青阴影", "云创", "负片",
          c: 2, s: -2, temp: 8, tint: -16, fade: 16, grain: 4,
          split: -50, hiTone: 45, hG: 15, sY: 20, sB: 15),
        r("nikon-neg-green-cyan", "NegativeFilm Green&Cyan 01b", "by Nikon · 绿青负片", "云创", "负片",
          s: 4, temp: -14, tint: -28, fade: 14, grain: 4,
          split: -55, hG: -10, sG: 35, sB: 20),
        r("nikon-neg-tungsten", "Negative Film Tungsten 01a", "by Nikon · 钨丝灯负片 · 日光偏蓝", "云创", "负片",
          c: 4, s: -8, temp: -42, tint: 10, fade: 12, grain: 5, exp: -2,
          split: -30, hiTone: -45),
        r("nikon-bleach-bypass-01a", "Bleach Bypass 01a", "by Nikon · 漂白 · 低饱和强对比", "云创", "电影",
          c: 28, s: -38, temp: 6, fade: -4, vig: 14, grain: 6,
          split: -15, bp: -10),
        r("nikon-teal-orange-01a", "Teal&Orange 01a", "by Nikon · 青橙大片感", "云创", "电影",
          c: 24, s: 16, temp: 8, tint: -10, vig: 18, grain: 2,
          split: -55, hiTone: 35, hG: 20, sSkin: 20, sB: 25),
        // MARK: 云创 · 创作者风格
        r("nikon-bleach-blue", "Bleach Blue", "云创 · 漂白蓝 · 冷硬", "云创", "电影",
          c: 26, s: -30, temp: -28, fade: 2, vig: 16, grain: 5,
          split: -50, hiTone: -30, sB: 20),
        r("nikon-moody-greens", "Moody Greens", "云创 · 忧郁深绿", "云创", "风光",
          c: 18, s: -12, temp: -10, tint: -24, fade: 8, vig: 24, grain: 4, exp: -6,
          split: -40, hG: -12, sSkin: -20, sG: 25),
        r("nikon-neon-glow", "Neon Glow", "云创 · 霓虹夜色", "云创", "夜景",
          c: 20, s: 34, temp: -12, tint: 18, vig: 22, grain: 3, exp: 2,
          split: 30, hiTone: -20, vib: 20, sR: 35, sB: 40),
        r("nikon-golden-hour-glow", "Golden Hour Glow", "云创 · 黄金时刻光晕", "云创", "风光",
          c: -8, s: 14, temp: 36, tint: 6, fade: 14, vig: 12, grain: 3, exp: 8,
          split: 30, hiTone: 55, hi: 25, sSkin: 15, sY: 30),
        r("nikon-painterly-light", "Painterly Light", "云创 · 油画般柔光", "云创", "风光",
          c: -14, s: 10, temp: 16, fade: 22, grain: 2, exp: 10,
          split: 20, hiTone: 40, sh: 25, vib: 15),
        r("nikon-color-splash", "Color Splash", "云创 · 色彩泼溅 · 高饱和", "云创", "日常",
          c: 16, s: 42, temp: 4, exp: 4, vib: 30, sR: 30, sG: 30, sB: 30),
        r("nikon-moody-shadows", "Moody Shadows", "云创 · 沉郁暗影", "云创", "电影",
          c: 24, s: -18, temp: -8, fade: -8, vig: 28, grain: 4, exp: -10,
          split: -35, sh: -30, bp: -20),
        r("nikon-primary-pop", "Primary Pop", "云创 · 原色跳跃", "云创", "日常",
          c: 14, s: 36, temp: 2, exp: 4, vib: 25, sR: 35, sY: 30, sB: 35),
        r("nikon-british-bw", "British Film B&W", "云创 · 英伦胶片黑白 · 冷灰", "云创", "黑白",
          c: 22, fade: 10, vig: 16, grain: 7, exp: 2, mono: true, split: -18),
        r("nikon-euro-bw", "Euro Film B&W", "云创 · 欧洲胶片黑白 · 中性锐利", "云创", "黑白",
          c: 30, fade: 2, vig: 20, grain: 5, mono: true, split: 8),
        r("nikon-usa-bw", "USA Film B&W", "云创 · 美式胶片黑白 · 粗颗粒", "云创", "黑白",
          c: 36, fade: -6, vig: 22, grain: 9, exp: -4, mono: true, split: 20, bp: -18),
        r("nikon-miami-mellow", "Miami Mellow", "云创 · 迈阿密粉彩", "云创", "日常",
          c: -12, s: 12, temp: 18, tint: 14, fade: 24, grain: 3, exp: 10,
          split: 35, hiTone: 30, hB: -15, sSkin: 10, sB: -10),
        r("nikon-vintage-film", "Vintage Film", "云创 · 复古胶片", "云创", "胶片",
          c: -10, s: -16, temp: 22, fade: 30, vig: 18, grain: 8, exp: 4,
          split: 30, sepia: 18),
        r("nikon-golden-brown", "Golden Brown", "云创 · 金棕暖调", "云创", "胶片",
          c: 6, s: 8, temp: 34, tint: 4, fade: 14, vig: 14, grain: 5,
          split: 35, hiTone: 50, sepia: 22, sY: 25),
        r("nikon-movie-green-orange", "Movie Green Orange", "云创 · 电影绿橙", "云创", "电影",
          c: 22, s: 14, temp: 10, tint: -18, vig: 18, grain: 3,
          split: -30, hiTone: 35, hG: -15, sSkin: 25, sG: 25),
        r("nikon-call-it-love", "Call It Love", "云创 · 粉色柔情", "云创", "人像",
          c: -16, s: -4, temp: 20, tint: 22, fade: 26, grain: 3, exp: 10,
          split: 45, hiTone: 35, sSkin: 15),
        r("nikon-warm-portrait", "Warm-toned Portrait", "云创 · 暖调人像", "云创", "人像",
          c: -10, s: 6, temp: 28, tint: 8, fade: 10, grain: 2, exp: 8,
          split: 25, hiTone: 40, sR: 10, sSkin: 20),
        r("nikon-cyanora", "Cyanora", "云创 · 青色极光感", "云创", "风光",
          c: 8, s: 10, temp: -20, tint: -18, fade: 10, grain: 3, exp: 4,
          split: -60, hG: 25, sB: 35),
        r("nikon-nature", "Nature", "云创 · 自然鲜活", "云创", "风光",
          c: 10, s: 24, temp: -4, tint: -14, exp: 4, vib: 20, sG: 35, sB: 20),
        r("nikon-vitality-film", "Vitality Film", "云创 · 元气胶片", "云创", "日常",
          c: 8, s: 26, temp: 12, fade: 12, grain: 4, exp: 8,
          vib: 20, sY: 20, sG: 20),
        r("nikon-hidamari", "Hidamari Color", "云创 · 阳光暖阳色", "云创", "日常",
          c: -12, s: 8, temp: 26, tint: 10, fade: 20, grain: 3, exp: 12,
          split: 35, hiTone: 45),
        r("nikon-filmic", "Filmic", "云创 · 胶片电影感", "云创", "电影",
          c: 18, s: -10, temp: 2, fade: 8, vig: 20, grain: 5,
          split: -35, hiTone: 20, hi: -15, sh: -10),
        r("nikon-vintage-mellow", "Vintage Mellow", "云创 · 复古柔和", "云创", "胶片",
          c: -18, s: -14, temp: 18, fade: 32, vig: 12, grain: 6, exp: 8,
          split: 30, sepia: 14),
        r("nikon-heartwarming", "Heartwarming", "云创 · 温暖治愈", "云创", "人像",
          c: -10, s: 10, temp: 24, tint: 12, fade: 16, grain: 2, exp: 10,
          split: 40, hiTone: 40, sSkin: 18),
        r("nikon-cine-mood", "Cine Mood", "云创 · 电影情绪", "云创", "电影",
          c: 22, s: -16, temp: -12, fade: 4, vig: 26, grain: 4, exp: -6,
          split: -45, hiTone: -10),
        r("nikon-clear-portrait", "Clear Portrait", "云创 · 清透人像", "云创", "人像",
          c: -14, s: -8, temp: -4, tint: 4, fade: 12, exp: 12,
          split: -5, sh: 20, sSkin: 10),
        r("nikon-cloudy-forest", "Cloudy Forest", "云创 · 阴天森林", "云创", "风光",
          c: 6, s: -14, temp: -16, tint: -20, fade: 18, vig: 18, grain: 3,
          split: -40, sSkin: -25, sG: 15),
        r("nikon-japanesque", "Japanesque Film", "云创 · 和风胶片 · 低饱和", "云创", "胶片",
          c: -8, s: -18, temp: -6, tint: -10, fade: 22, grain: 4, exp: 8,
          split: -25, hG: 15, sG: -10),
        r("nikon-blue-mood", "Blue Mood", "云创 · 蓝色情绪", "云创", "夜景",
          c: 12, s: -6, temp: -36, tint: 4, fade: 10, vig: 20, grain: 3, exp: -4,
          split: -50, hiTone: -40, sB: 35),
        r("nikon-pale-tale", "Pale Tale", "云创 · 淡彩童话", "云创", "人像",
          c: -22, s: -26, temp: 6, tint: 14, fade: 34, grain: 2, exp: 14,
          split: 35, sh: 30),
        r("nikon-red-mood", "Red Mood", "云创 · 红色情绪", "云创", "夜景",
          c: 16, s: 18, temp: 20, tint: 16, fade: 6, vig: 20, grain: 3, exp: -2,
          split: 40, hR: -5, sR: 45),
        r("nikon-boho", "Boho Look", "云创 · 波西米亚暖褐", "云创", "胶片",
          c: -12, s: -6, temp: 28, tint: 6, fade: 28, vig: 12, grain: 5, exp: 8,
          split: 35, sepia: 20, sY: 20),
        r("nikon-honey", "Honey", "云创 · 蜂蜜金黄", "云创", "日常",
          c: -6, s: 16, temp: 38, tint: 8, fade: 12, grain: 3, exp: 8,
          split: 30, hiTone: 60, sSkin: 20, sY: 35),
        r("nikon-air-green", "Air Green", "云创 · 空气感绿", "云创", "风光",
          c: -14, s: 6, temp: -10, tint: -18, fade: 20, grain: 2, exp: 12,
          split: -35, sh: 20, hG: -8, sG: 25),
        r("nikon-calm-breeze", "Calm Breeze", "云创 · 静谧微风 · 冷淡", "云创", "风光",
          c: -12, s: -10, temp: -18, tint: -6, fade: 18, grain: 2, exp: 10,
          split: -40, hiTone: -15, sB: 20),
        r("nikon-dg-film", "DG Film Look", "云创 · 数码胶片感", "云创", "胶片",
          c: 14, s: -4, temp: 10, fade: 16, vig: 14, grain: 7,
          split: 20, hiTone: 30, sSkin: 10),
        r("nikon-golden-dusk", "Golden Dusk", "云创 · 金色黄昏", "云创", "风光",
          c: 4, s: 18, temp: 40, tint: 10, fade: 10, vig: 16, grain: 3, exp: 4,
          split: 25, hiTone: 65, sSkin: 15, sY: 30),

        // MARK: RED(参数化复刻 · 非官方 IPP2/REDWideGamut 文件)
        r("red-ipp2-soft", "IPP2 Soft", "RED 风 · 参数化复刻 · 柔和高光滚降", "RED", "电影",
          c: -4, s: -4, temp: 2, fade: 8, grain: 2, exp: 4,
          split: -12, hiTone: 12, hi: -28, sh: 14, sSkin: 10),
        r("red-ipp2-high-contrast", "IPP2 High Contrast", "RED 风 · 参数化复刻 · 高对比硬调", "RED", "电影",
          c: 30, s: 2, temp: 0, fade: -8, vig: 14, grain: 2, exp: -4,
          split: -18, hiTone: 8, hi: -12, sh: -22, bp: -22, sSkin: 8),
        r("red-wide-gamut", "REDWideGamut 还原", "RED 风 · 参数化复刻 · 宽色域通透还原", "RED", "日常",
          c: 8, s: 16, temp: -2, exp: 4, vib: 18, sR: 14, sSkin: 10, sG: 12, sB: 16),
        r("red-film-bias", "FilmBias", "RED 风 · 参数化复刻 · 胶片偏置暖肤青影", "RED", "电影",
          c: 14, s: -6, temp: 8, fade: 10, vig: 16, grain: 5,
          split: -38, hiTone: 28, hi: -18, sh: -8, sSkin: 16, sB: 12),
        r("red-log3g10", "Log3G10 还原", "RED 风 · 参数化复刻 · Log 还原中性", "RED", "电影",
          c: 12, s: 8, temp: 0, exp: 4, hi: -14, sh: 10, vib: 8, sSkin: 10),
        r("red-monochrome", "RED Monochrome", "RED 风 · 参数化复刻 · 深邃黑白", "RED", "黑白",
          c: 32, fade: -4, vig: 20, grain: 4, exp: -4, mono: true, split: -8, bp: -18),

        // MARK: ARRI(参数化复刻 · 非官方 LogC/709 文件)
        r("arri-logc-restore", "ALEXA LogC 还原", "ARRI 风 · 参数化复刻 · LogC 通透还原", "ARRI", "电影",
          c: 10, s: 12, temp: 2, exp: 4, hi: -20, sh: 12, vib: 10, sSkin: 14, sG: 8),
        r("arri-709", "ARRI 709", "ARRI 风 · 参数化复刻 · 709 直出干净", "ARRI", "日常",
          c: 12, s: 10, temp: 0, exp: 2, sSkin: 10, sB: 8),
        r("arri-alexa-classic", "ALEXA Classic", "ARRI 风 · 参数化复刻 · 经典柔润肤色", "ARRI", "人像",
          c: -6, s: 2, temp: 10, tint: 4, fade: 10, grain: 3, exp: 6,
          split: -10, hiTone: 22, hi: -24, sh: 16, sSkin: 22),
        r("arri-film-soft", "ARRI Film Soft", "ARRI 风 · 参数化复刻 · 柔胶片低对比", "ARRI", "电影",
          c: -14, s: -12, temp: 6, fade: 18, vig: 12, grain: 5, exp: 6,
          split: -20, hiTone: 18, hi: -26, sh: 22, sSkin: 12),
        r("arri-night", "ARRI Night", "ARRI 风 · 参数化复刻 · 夜景冷蓝保高光", "ARRI", "夜景",
          c: 16, s: -4, temp: -22, tint: -4, vig: 18, grain: 3, exp: -2,
          split: -42, hiTone: -24, hi: -20, sB: 24),
        r("arri-documentary", "ARRI 纪实", "ARRI 风 · 参数化复刻 · 纪实中性低饱和", "ARRI", "纪实",
          c: 6, s: -16, temp: -2, fade: 8, grain: 3, exp: 2,
          split: -14, sSkin: 6),

        // MARK: 哈苏(参数化复刻 · 非官方 HNCS/Phocus 文件)
        r("hasselblad-hncs-natural", "HNCS Natural", "哈苏风 · 参数化复刻 · 自然色彩科学", "哈苏", "日常",
          c: 4, s: 6, temp: 2, exp: 4, vib: 8, sSkin: 12, sG: 10, sB: 8),
        r("hasselblad-x2d-portrait", "X2D Portrait", "哈苏风 · 参数化复刻 · 中画幅柔润人像", "哈苏", "人像",
          c: -12, s: -2, temp: 8, tint: 6, fade: 10, exp: 10, hi: -14, sh: 20, sR: 6, sSkin: 24),
        r("hasselblad-phocus-film", "Phocus Film", "哈苏风 · 参数化复刻 · 胶片扫描感", "哈苏", "胶片",
          c: -8, s: -8, temp: 14, fade: 20, vig: 10, grain: 5, exp: 6,
          split: 16, hiTone: 30, sepia: 10, sSkin: 14),
        r("hasselblad-nordic-light", "Nordic Light", "哈苏风 · 参数化复刻 · 北欧清冷光", "哈苏", "风光",
          c: -6, s: -10, temp: -16, tint: -6, fade: 14, exp: 10,
          split: -28, hiTone: -12, sh: 18, sB: 16),
        r("hasselblad-landscape", "哈苏风光", "哈苏风 · 参数化复刻 · 通透层次风光", "哈苏", "风光",
          c: 10, s: 16, temp: -4, tint: -10, exp: 4, vib: 14, sG: 22, sB: 20),
        r("hasselblad-mono", "哈苏黑白", "哈苏风 · 参数化复刻 · 细腻中画幅灰阶", "哈苏", "黑白",
          c: 20, fade: 8, vig: 12, grain: 3, exp: 4, mono: true, split: -6, sh: 12),

        // MARK: 飞思 / Capture One(参数化复刻 · 非官方 ICC/曲线文件)
        r("phaseone-iq-film", "IQ Film", "飞思风 · 参数化复刻 · 数码后背胶片感", "飞思", "胶片",
          c: 2, s: -4, temp: 12, fade: 16, vig: 10, grain: 4, exp: 6,
          split: 14, hiTone: 28, hi: -16, sSkin: 16, sY: 12),
        r("phaseone-c1-prostandard", "Capture One ProStandard", "飞思风 · 参数化复刻 · ProStandard 中性", "飞思", "日常",
          c: 8, s: 8, temp: 0, exp: 2, vib: 6, sSkin: 10, sG: 8, sB: 8),
        r("phaseone-c1-portrait", "Capture One Portrait", "飞思风 · 参数化复刻 · 肤色优先人像", "飞思", "人像",
          c: -10, s: 0, temp: 10, tint: 8, fade: 8, exp: 8, hi: -12, sh: 16, hSkin: 4, sR: 8, sSkin: 26),
        r("phaseone-iq-landscape", "IQ 风光", "飞思风 · 参数化复刻 · 高解析通透风光", "飞思", "风光",
          c: 12, s: 18, temp: -2, tint: -8, exp: 2, vib: 12, sR: 10, sG: 20, sB: 18),
        r("phaseone-editorial", "Editorial 杂志", "飞思风 · 参数化复刻 · 杂志编辑冷调", "飞思", "纪实",
          c: 14, s: -18, temp: -10, fade: 6, vig: 12, grain: 2, exp: 2,
          split: -24, hiTone: -8, sSkin: 4),
        r("phaseone-bw", "飞思黑白", "飞思风 · 参数化复刻 · 高动态黑白", "飞思", "黑白",
          c: 24, fade: 6, vig: 14, grain: 3, exp: 2, mono: true, hi: -14, sh: 14),

        // MARK: 富士胶片模拟
        r("fuji-provia", "Provia 标准", "富士 · 标准色彩 · 均衡", "富士", "日常",
          c: 8, s: 10, exp: 2, vib: 10, sG: 15, sB: 15),
        r("fuji-velvia", "Velvia 鲜艳", "富士 · 风光反转片 · 浓艳", "富士", "风光",
          c: 16, s: 38, temp: -2, vib: 25, sR: 25, sG: 40, sB: 35),
        r("fuji-astia", "Astia 柔和", "富士 · 柔和人像反转", "富士", "人像",
          c: -12, s: 2, temp: 8, tint: 6, fade: 10, exp: 8, sSkin: 20),
        r("fuji-classic-chrome", "Classic Chrome 经典正片", "富士 · 纪实低饱和 · 青影", "富士", "纪实",
          c: 10, s: -32, temp: -6, fade: 14, grain: 3, exp: 2,
          split: -35, hiTone: -10, sR: -20, sG: -15),
        r("fuji-classic-neg", "Classic Neg. 经典负片", "富士 · 硬光负片 · 青影暖光", "富士", "纪实",
          c: 18, s: -14, temp: 6, fade: 16, grain: 4,
          split: -25, hiTone: 30, hG: 15, sSkin: -5),
        r("fuji-nostalgic-neg", "Nostalgic Neg. 怀旧负片", "富士 · 琥珀怀旧负片", "富士", "胶片",
          c: -8, s: -6, temp: 24, fade: 24, grain: 4, exp: 8,
          split: 30, hiTone: 45, sepia: 12, sY: 20),
        r("fuji-eterna", "Eterna 电影", "富士 · 电影负片 · 平柔", "富士", "电影",
          c: -16, s: -24, fade: 14, grain: 2, hi: -20, sh: 20, sSkin: 5),
        r("fuji-eterna-bleach", "Eterna Bleach Bypass 漂白", "富士 · 漂白电影调", "富士", "电影",
          c: 26, s: -42, temp: -4, grain: 4, split: -20, bp: -12),
        r("fuji-pro-neg-hi", "Pro Neg Hi", "富士 · 人像负片 · 对比稍高", "富士", "人像",
          c: 12, s: -4, temp: 4, fade: 6, exp: 4, sSkin: 15),
        r("fuji-pro-neg-std", "Pro Neg Std", "富士 · 人像负片 · 柔和", "富士", "人像",
          c: -10, s: -8, temp: 4, fade: 10, exp: 8, sh: 15, sSkin: 18),
        r("fuji-reala-ace", "Reala Ace", "富士 · 真实色彩 · 通透", "富士", "日常",
          c: 6, s: 14, temp: 2, exp: 4, vib: 15, sG: 20, sB: 15),
        r("fuji-acros", "Acros", "富士 · 细腻黑白 · 丰富灰阶", "富士", "黑白",
          c: 26, fade: 4, vig: 14, grain: 5, mono: true, split: -5),
        r("fuji-monochrome", "Monochrome", "富士 · 标准黑白", "富士", "黑白",
          c: 14, fade: 8, grain: 3, exp: 4, mono: true),
        r("fuji-sepia", "Sepia", "富士 · 棕褐色调", "富士", "黑白",
          c: 10, fade: 16, grain: 4, exp: 6, mono: true, split: 25, sepia: 85),

        // MARK: 柯达
        r("kodak-2383", "2383 Print", "柯达 · 电影拷贝片 · 青橙强对比", "柯达", "电影",
          c: 30, s: 14, temp: 6, tint: -8, fade: -6, vig: 16, grain: 3,
          split: -55, hiTone: 40, bp: -12, sSkin: 25, sB: 30),
        r("kodak-5219", "5219", "柯达 · Vision3 500T · 柔暖低对比", "柯达", "电影",
          c: -10, s: -8, temp: 10, fade: 14, grain: 5, exp: 4,
          split: -15, hiTone: 25, hi: -15, sh: 15, sSkin: 15),
        r("kodak-5207", "5207", "柯达 · Vision3 250D · 日光暖调", "柯达", "电影",
          c: -6, s: -2, temp: 14, fade: 12, grain: 4, exp: 6,
          split: -10, hiTone: 35, sSkin: 15),
        r("kodak-portra-400", "Portra 400", "柯达 · 粉彩肤色 · 人像负片", "柯达", "人像",
          c: -12, s: -6, temp: 16, tint: 6, fade: 16, grain: 3, exp: 10,
          split: 20, hiTone: 35, sSkin: 22, sG: -10),
        r("kodak-portra-160", "Portra 160", "柯达 · 细腻粉彩 · 更柔", "柯达", "人像",
          c: -14, s: -10, temp: 12, fade: 18, grain: 2, exp: 10,
          sh: 20, sSkin: 20),
        r("kodak-portra-800", "Portra 800", "柯达 · 高感人像 · 暖颗粒", "柯达", "人像",
          c: -8, temp: 18, fade: 14, grain: 7, exp: 8,
          split: 25, hiTone: 40, sSkin: 20),
        r("kodak-gold-200", "Gold 200", "柯达 · 金黄日常负片", "柯达", "日常",
          c: 2, s: 18, temp: 30, tint: 4, fade: 14, grain: 5, exp: 8,
          split: 30, hiTone: 50, sSkin: 15, sY: 35),
        r("kodak-ektar-100", "Ektar 100", "柯达 · 高饱和风光负片", "柯达", "风光",
          c: 14, s: 34, temp: -2, grain: 1, vib: 20, sR: 35, sG: 25, sB: 30),
        r("kodak-ultramax-400", "Ultramax 400", "柯达 · 日常万能卷 · 暖艳", "柯达", "日常",
          c: 8, s: 22, temp: 16, fade: 10, grain: 6, exp: 6,
          split: 20, sR: 20, sY: 25),
        r("kodak-trix-400", "Tri-X 400", "柯达 · 经典黑白 · 粗颗粒强对比", "柯达", "黑白",
          c: 38, fade: -4, vig: 18, grain: 10, exp: -2, mono: true, bp: -20),

        // MARK: 松下
        r("pana-like709", "Like709", "松下 · 广播级干净还原", "松下", "日常",
          c: 10, s: 8, exp: 2, sSkin: 10),
        r("pana-vlog", "V-Log 还原", "松下 · Log 还原 · 通透电影感", "松下", "电影",
          c: 16, s: 18, temp: 2, exp: 4, vib: 12, sSkin: 12),
        r("pana-cinelike-d2", "Cinelike D2", "松下 · 宽动态平调", "松下", "电影",
          c: -14, s: -12, temp: 2, fade: 12, grain: 2, hi: -25, sh: 25),
        r("pana-cinelike-v2", "Cinelike V2", "松下 · 电影对比调", "松下", "电影",
          c: 20, s: 12, temp: 4, vig: 10, grain: 2, split: -10, hiTone: 15),
        r("pana-natural", "自然", "松下 · 自然色彩", "松下", "日常",
          c: 4, s: 6, temp: 2, exp: 4, sSkin: 10),
        r("pana-vivid", "鲜艳", "松下 · 鲜艳模式", "松下", "日常",
          c: 10, s: 32, vib: 20, sR: 20, sG: 25, sB: 25),
        r("pana-portrait", "人像", "松下 · 人像肤色优化", "松下", "人像",
          c: -12, s: 2, temp: 10, tint: 6, fade: 8, grain: 0, exp: 8, sSkin: 25),
        r("pana-mono", "单色", "松下 · Leica Monochrome 风黑白", "松下", "黑白",
          c: 34, fade: -2, vig: 20, grain: 4, exp: -2, mono: true, split: -8, bp: -15),
        r("pana-709", "709", "松下 · Rec.709 标准", "松下", "日常",
          c: 12, s: 10, temp: -2, sB: 10),

        // MARK: 经典(v2 原有 12 款,参数不变)
        r("classic-film", "经典胶片", "暖调 · 柔和对比 · 轻微褪色", "经典", "胶片",
          c: -12, s: -8, temp: 18, fade: 22, vig: 15, grain: 5, exp: 2, split: 14),
        r("retro-warm-yellow", "复古暖黄", "金黄高光 · 褪色绿影 · 浓郁颗粒", "经典", "胶片",
          c: -6, s: 10, temp: 34, tint: -10, fade: 28, vig: 20, grain: 8, exp: 4, split: 30),
        r("japanese-clear", "日系清透", "明亮 · 低饱和 · 偏青", "经典", "人像",
          c: -18, s: -22, temp: -10, tint: -8, fade: 12, exp: 10, split: -18),
        r("warm-portrait", "暖阳人像", "肤色友好 · 柔光感", "经典", "人像",
          c: -8, s: 6, temp: 24, tint: 6, fade: 8, vig: 10, exp: 6, split: 18),
        r("soft-pastel", "柔光粉彩", "奶油粉调 · 低对比 · 梦幻柔光", "经典", "人像",
          c: -24, s: -14, temp: 10, tint: 20, fade: 26, vig: 6, grain: 2, exp: 12, split: 42),
        r("forest-green", "森系绿调", "深绿层次 · 清冷空气感", "经典", "风光",
          c: 10, s: 16, temp: -14, tint: -26, fade: 4, vig: 16, exp: -2, split: -34),
        r("island-holiday", "海岛假日", "碧海蓝天 · 明亮通透 · 高饱和", "经典", "风光",
          c: 8, s: 30, temp: 8, tint: -14, vig: 8, exp: 8, split: -24),
        r("teal-orange", "青橙电影", "高对比 · 青影橙肤", "经典", "电影",
          c: 22, s: 14, temp: 6, tint: -12, vig: 20, exp: -2, split: -48),
        r("urban-gray", "城市灰调", "低饱和灰 · 冷峻建筑感", "经典", "电影",
          c: 16, s: -42, temp: -18, tint: 4, fade: 10, vig: 22, grain: 4, exp: -4, split: -20),
        r("mono-doc", "黑白纪实", "强对比 · 颗粒感", "经典", "黑白",
          c: 28, fade: 6, vig: 18, grain: 8, mono: true),
        r("night-neon", "夜景霓虹", "冷调 · 高饱和 · 深邃黑位", "经典", "夜景",
          c: 18, s: 26, temp: -16, tint: 10, vig: 24, exp: -4, split: 26),
        r("deep-blue", "深邃蓝调", "午夜蓝 · 静谧冷调 · 压暗高光", "经典", "夜景",
          c: 14, s: 12, temp: -38, tint: -6, fade: 6, vig: 28, grain: 3, exp: -10, split: -56),
    ]
}

// MARK: - 套用引擎(CIColorCube 参数化 LUT)

/// Core Image 风格引擎:每款预设生成一张 32³ 的 CIColorCube(按 id 缓存),
/// 立方体内完成曝光/高光阴影/S 曲线/褪色黑位/饱和度与选择性 HSL/
/// 分离色调/黑白/棕褐;色温色调、暗角、颗粒走独立滤镜。
/// 强度通过把处理结果以 alpha=strength 叠回原图实现,0=原图,1=全效。
enum RecipeEngine {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    private static let cubeDimension = 32

    private static var cubeCache: [String: Data] = [:]
    private static var thumbnailCache: [String: UIImage] = [:]
    private static var sampleBaseCache: UIImage?
    private static let cacheLock = NSLock()

    /// 把风格套到图片上。
    /// - strength:0...1,只控制色彩/暗角混合(0=原图色彩,1=全效),不影响颗粒。
    /// - grainSlider:0...100,颗粒独立滑杆(默认 0 = 无颗粒,用户需要时再拉);
    ///   非线性映射,15 时约等于预设颗粒量,往上拉颗粒迅速变浓。
    /// 输出像素已按 EXIF 方向转正、orientation=.up、scale=1,
    /// 尺寸与输入像素一致(不降采样),供导出保留原始分辨率。
    static func render(image: UIImage, recipe: BuiltInRecipe,
                       strength: Double, grainSlider: Double = 0) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        // 先转正:后续所有处理与导出都在正向像素上进行
        let oriented = CIImage(cgImage: cgImage)
            .oriented(forExifOrientation: ImageDownscaler.exifOrientation(forUI: image.imageOrientation))
        let extent = oriented.extent
        let current = applyStyle(to: oriented, recipe: recipe,
                                 strength: strength, grainSlider: grainSlider)
        guard let outputCG = context.createCGImage(current, from: extent) else { return nil }
        return UIImage(cgImage: outputCG, scale: 1, orientation: .up)
    }

    /// 把风格套到一张 CIImage 上(照片与视频逐帧共用同一条管线)。
    /// 输入 extent 即输出 extent;grainOffset 供视频逐帧平移颗粒采样窗,
    /// 避免颗粒在画面上静止不动(照片传 .zero 即可)。
    static func applyStyle(to input: CIImage, recipe: BuiltInRecipe,
                           strength: Double, grainSlider: Double = 0,
                           grainOffset: CGPoint = .zero) -> CIImage {
        let clamped = min(max(strength, 0), 1)
        let extent = input.extent
        var current = input

        if clamped > 0.001 {
            // 1) 色温/色调:中性点 6500K,目标点随 temperature/tint 偏移。
            if recipe.temperature != 0 || recipe.tint != 0 {
                current = apply("CITemperatureAndTint", to: current) { filter in
                    filter.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                    filter.setValue(
                        CIVector(x: 6500 - recipe.temperature * 20, y: recipe.tint * 0.5),
                        forKey: "inputTargetNeutral")
                }
            }

            // 2) 参数化色彩立方体(sRGB 空间,所见即所得)
            let cubeData = cubeData(for: recipe)
            current = apply("CIColorCubeWithColorSpace", to: current) { filter in
                filter.setValue(cubeDimension, forKey: "inputCubeDimension")
                filter.setValue(cubeData, forKey: "inputCubeData")
                if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
                    filter.setValue(srgb, forKey: "inputColorSpace")
                }
            }

            // 3) 暗角
            if recipe.vignette > 0 {
                current = apply("CIVignette", to: current) { filter in
                    filter.setValue(recipe.vignette / 100 * 1.4, forKey: kCIInputIntensityKey)
                    filter.setValue(1.1, forKey: kCIInputRadiusKey)
                }
            }

            // 4) 强度混合:处理结果以 alpha=strength 叠回原图(颗粒不在此列)
            if clamped < 0.999 {
                current = blendWithAlphaMask(foreground: current, background: input,
                                             alpha: clamped, extent: extent)
            }
        }

        // 5) 颗粒:独立于强度,最后叠加
        let grainAmount = effectiveGrain(recipe: recipe, grainSlider: grainSlider)
        if grainAmount > 0.001 {
            current = addGrain(to: current, extent: extent, amount: grainAmount,
                               offset: grainOffset)
        }
        return current.cropped(to: extent)
    }

    /// 色调曲线采样:对参数化变换在 0...1 上取样,供界面画 RGB + 亮度曲线。
    /// 亮度曲线走中性灰阶坡道;RGB 曲线走单通道坡道;色温/色调以通道增益近似并入
    /// (真实管线中是 CITemperatureAndTint),暗角与颗粒不入曲线。
    /// strength 把曲线在恒等线与全效之间插值,与预览混合方式一致。
    static func toneCurves(recipe: BuiltInRecipe, strength: Double,
                           samples: Int = 33)
        -> (red: [Double], green: [Double], blue: [Double], luma: [Double]) {
        let clamped = min(max(strength, 0), 1)
        let count = max(samples, 2)
        // 色温/色调近似增益:暖=红升蓝降,品红=绿降
        let gainR = 1 + recipe.temperature / 100 * 0.10
        let gainG = 1 - recipe.tint / 100 * 0.06
        let gainB = 1 - recipe.temperature / 100 * 0.12
        func blended(_ x: Double, _ y: Double) -> Double {
            clamp01(x + (clamp01(y) - x) * clamped)
        }
        var red: [Double] = [], green: [Double] = [], blue: [Double] = [], luma: [Double] = []
        for i in 0..<count {
            let x = Double(i) / Double(count - 1)
            red.append(blended(x, transform(red: x * gainR, green: 0, blue: 0,
                                            recipe: recipe).0))
            green.append(blended(x, transform(red: 0, green: x * gainG, blue: 0,
                                              recipe: recipe).1))
            blue.append(blended(x, transform(red: 0, green: 0, blue: x * gainB,
                                             recipe: recipe).2))
            let gray = transform(red: x * gainR, green: x * gainG, blue: x * gainB,
                                 recipe: recipe)
            luma.append(blended(x, luminance(gray.0, gray.1, gray.2)))
        }
        return (red, green, blue, luma)
    }

    /// 按归一化矩形(左上原点,0...1)裁切已转正的图片;矩形无效或近乎全图时原样返回。
    static func cropped(_ image: UIImage, normalizedRect: CGRect?) -> UIImage {
        guard let rect = normalizedRect, let cg = image.cgImage else { return image }
        let pixelRect = CGRect(
            x: rect.minX * CGFloat(cg.width), y: rect.minY * CGFloat(cg.height),
            width: rect.width * CGFloat(cg.width), height: rect.height * CGFloat(cg.height))
            .integral
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard pixelRect.width >= 16, pixelRect.height >= 16,
              pixelRect.width < CGFloat(cg.width) || pixelRect.height < CGFloat(cg.height),
              let croppedCG = cg.cropping(to: pixelRect)
        else { return image }
        return UIImage(cgImage: croppedCG, scale: 1, orientation: .up)
    }

    /// 有效颗粒量 0...1:预设颗粒(v4 下调后多为 0...10)为基准,
    /// 滑杆 15 = 基准,非线性(指数 1.6)放大/缩小;基准为 0 的干净预设
    /// 给 1% 地板,滑杆拉满也能加上可见颗粒。滑杆默认 0,完全无颗粒。
    static func effectiveGrain(recipe: BuiltInRecipe, grainSlider: Double) -> Double {
        let slider = min(max(grainSlider, 0), 100)
        if slider <= 0.01 { return 0 }
        let base = recipe.grain / 100 + 0.01
        let factor = pow(slider / 15, 1.6)
        return min(base * factor, 1)
    }

    /// 前景以常量 alpha 叠到背景上(CIBlendWithAlphaMask)
    private static func blendWithAlphaMask(foreground: CIImage, background: CIImage,
                                           alpha: Double, extent: CGRect) -> CIImage {
        guard let maskFilter = CIFilter(name: "CIConstantColorGenerator") else { return foreground }
        maskFilter.setValue(
            CIColor(red: 1, green: 1, blue: 1, alpha: CGFloat(min(max(alpha, 0), 1))),
            forKey: kCIInputColorKey)
        guard let mask = maskFilter.outputImage?.cropped(to: extent),
              let blend = CIFilter(name: "CIBlendWithAlphaMask")
        else { return foreground }
        blend.setValue(foreground, forKey: kCIInputImageKey)
        blend.setValue(background, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return blend.outputImage ?? foreground
    }

    /// 示例图缩略图(480px 宽,强度 100%),带缓存,可在后台线程调用。
    /// 供网格按需懒加载:每个可见 cell 出现时才渲染,不全量预渲染。
    static func sampleThumbnail(recipe: BuiltInRecipe) -> UIImage? {
        cacheLock.lock()
        let cached = thumbnailCache[recipe.id]
        cacheLock.unlock()
        if let cached { return cached }

        let base = sampleBase()
        let thumb = render(image: base, recipe: recipe, strength: 1) ?? base

        cacheLock.lock()
        if thumbnailCache.count >= 48 { thumbnailCache.removeAll() }
        thumbnailCache[recipe.id] = thumb
        cacheLock.unlock()
        return thumb
    }

    /// 缩略图共用的降采样示例图,只生成一次
    private static func sampleBase() -> UIImage {
        cacheLock.lock()
        let cached = sampleBaseCache
        cacheLock.unlock()
        if let cached { return cached }

        let sample = SampleImageFactory.sampleImage()
        let targetWidth: CGFloat = 480
        let scale = targetWidth / max(sample.size.width, 1)
        let targetSize = CGSize(width: targetWidth, height: sample.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let downscaled = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            sample.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        cacheLock.lock()
        sampleBaseCache = downscaled
        cacheLock.unlock()
        return downscaled
    }

    // MARK: 色彩立方体生成

    private static func cubeData(for recipe: BuiltInRecipe) -> Data {
        cacheLock.lock()
        let cached = cubeCache[recipe.id]
        cacheLock.unlock()
        if let cached { return cached }

        let data = makeCubeData(recipe: recipe)
        cacheLock.lock()
        if cubeCache.count >= 24 { cubeCache.removeAll() }
        cubeCache[recipe.id] = data
        cacheLock.unlock()
        return data
    }

    /// 32³ = 32768 条目,红通道变化最快(CIColorCube 约定顺序)。
    private static func makeCubeData(recipe: BuiltInRecipe) -> Data {
        let dim = cubeDimension
        let denom = Double(dim - 1)
        var floats: [Float] = []
        floats.reserveCapacity(dim * dim * dim * 4)
        for b in 0..<dim {
            for g in 0..<dim {
                for r in 0..<dim {
                    let out = transform(
                        red: Double(r) / denom,
                        green: Double(g) / denom,
                        blue: Double(b) / denom,
                        recipe: recipe)
                    floats.append(Float(out.0))
                    floats.append(Float(out.1))
                    floats.append(Float(out.2))
                    floats.append(1)
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 单个像素的完整色彩变换(输入/输出均为 sRGB 0...1)
    private static func transform(
        red: Double, green: Double, blue: Double, recipe: BuiltInRecipe
    ) -> (Double, Double, Double) {
        var r = red, g = green, b = blue

        // 曝光
        if recipe.exposure != 0 {
            let scale = 1 + recipe.exposure / 200
            r *= scale; g *= scale; b *= scale
        }

        // 高光 / 阴影(按亮度权重缩放)
        if recipe.highlights != 0 || recipe.shadows != 0 {
            let lum = luminance(r, g, b)
            let shadowWeight = (1 - lum) * (1 - lum)
            let highlightWeight = lum * lum
            let factor = 1
                + recipe.shadows / 100 * 0.35 * shadowWeight
                + recipe.highlights / 100 * 0.35 * highlightWeight
            r *= factor; g *= factor; b *= factor
        }

        // 对比度 S 曲线(正=加对比,负=压向中灰)
        if recipe.contrast != 0 {
            let k = recipe.contrast / 100
            r = contrastCurve(r, k)
            g = contrastCurve(g, k)
            b = contrastCurve(b, k)
        }

        // 褪色 + 黑位:抬升(正)或压实(负)
        let lift = recipe.fade / 100 * 0.16 + recipe.blackPoint / 100 * 0.12
        if lift != 0 {
            r = r * (1 - lift) + lift
            g = g * (1 - lift) + lift
            b = b * (1 - lift) + lift
        }

        r = clamp01(r); g = clamp01(g); b = clamp01(b)

        if recipe.monochrome {
            let lum = luminance(r, g, b)
            r = lum; g = lum; b = lum
        } else {
            // 饱和度 + 自然饱和度 + 选择性 HSL(HSV 空间)
            var (h, s, v) = rgbToHSV(r, g, b)
            var satScale = 1 + recipe.saturation / 100
            if recipe.vibrance != 0 {
                satScale *= 1 + recipe.vibrance / 100 * (1 - s) * 0.8
            }
            // 选择性色区:中心色相 / 宽度 / 色相偏移 / 饱和增减
            let ranges: [(center: Double, width: Double, hue: Double, sat: Double)] = [
                (0, 35, recipe.hueRed, recipe.satRed),
                (30, 30, recipe.hueSkin, recipe.satSkin),
                (55, 30, recipe.hueYellow, recipe.satYellow),
                (120, 55, recipe.hueGreen, recipe.satGreen),
                (220, 55, recipe.hueBlue, recipe.satBlue),
            ]
            // 灰色像素不受选择性调整影响,避免中性色被染色
            let chromaGate = min(1, s * 2.5)
            if chromaGate > 0 {
                for range in ranges where range.hue != 0 || range.sat != 0 {
                    var distance = abs(h - range.center)
                    if distance > 180 { distance = 360 - distance }
                    guard distance < range.width else { continue }
                    let t = 1 - distance / range.width
                    let weight = t * t * (3 - 2 * t) * chromaGate
                    h += range.hue * weight
                    satScale *= 1 + range.sat / 100 * weight
                }
            }
            s = clamp01(s * max(satScale, 0))
            h = h.truncatingRemainder(dividingBy: 360)
            if h < 0 { h += 360 }
            (r, g, b) = hsvToRGB(h, s, v)
        }

        // 分离色调:阴影(splitTone)与高光(highlightTone)分别染色
        if recipe.splitTone != 0 || recipe.highlightTone != 0 {
            let lum = luminance(r, g, b)
            let shadowWeight = (1 - lum) * (1 - lum)
            let highlightWeight = lum * lum
            let shadow = recipe.splitTone / 100
            if shadow < 0 {
                // 青色阴影
                let t = -shadow
                r -= 0.10 * t * shadowWeight
                g += 0.04 * t * shadowWeight
                b += 0.08 * t * shadowWeight
            } else if shadow > 0 {
                // 品红/暖色阴影
                r += 0.07 * shadow * shadowWeight
                g += 0.01 * shadow * shadowWeight
                b += 0.03 * shadow * shadowWeight
            }
            let highlight = recipe.highlightTone / 100
            if highlight > 0 {
                // 金黄高光
                r += 0.07 * highlight * highlightWeight
                g += 0.03 * highlight * highlightWeight
                b -= 0.06 * highlight * highlightWeight
            } else if highlight < 0 {
                // 冷蓝高光
                let t = -highlight
                r -= 0.05 * t * highlightWeight
                g += 0.01 * t * highlightWeight
                b += 0.07 * t * highlightWeight
            }
        }

        // 棕褐混合(黑白时更强)
        if recipe.sepia > 0 {
            let lum = luminance(r, g, b)
            let mix = recipe.sepia / 100 * (recipe.monochrome ? 0.85 : 0.45)
            r += (lum * 1.07 - r) * mix
            g += (lum * 0.95 - g) * mix
            b += (lum * 0.78 - b) * mix
        }

        return (clamp01(r), clamp01(g), clamp01(b))
    }

    private static func contrastCurve(_ x: Double, _ k: Double) -> Double {
        let clamped = clamp01(x)
        if k >= 0 {
            let smooth = clamped * clamped * (3 - 2 * clamped)
            return clamped + k * 0.6 * (smooth - clamped)
        }
        return clamped + k * 0.45 * (clamped - 0.5)
    }

    private static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func clamp01(_ x: Double) -> Double {
        min(max(x, 0), 1)
    }

    private static func rgbToHSV(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let maxV = max(r, g, b)
        let minV = min(r, g, b)
        let delta = maxV - minV
        var h = 0.0
        if delta > 0.000001 {
            if maxV == r {
                h = 60 * ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxV == g {
                h = 60 * ((b - r) / delta + 2)
            } else {
                h = 60 * ((r - g) / delta + 4)
            }
            if h < 0 { h += 360 }
        }
        let s = maxV > 0.000001 ? delta / maxV : 0
        return (h, s, maxV)
    }

    private static func hsvToRGB(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
        if s <= 0.000001 { return (v, v, v) }
        let sector = h / 60
        let i = Int(floor(sector)) % 6
        let f = sector - floor(sector)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    // MARK: 私有工具

    /// 应用单个滤镜;滤镜不存在或无输出时原样返回输入(跳过该步)。
    private static func apply(
        _ name: String,
        to input: CIImage,
        configure: (CIFilter) -> Void
    ) -> CIImage {
        guard let filter = CIFilter(name: name) else { return input }
        filter.setValue(input, forKey: kCIInputImageKey)
        configure(filter)
        return filter.outputImage ?? input
    }

    private static func addGrain(to input: CIImage, extent: CGRect, amount: Double,
                                 offset: CGPoint = .zero) -> CIImage {
        guard let random = CIFilter(name: "CIRandomGenerator")?.outputImage else { return input }
        // 采样窗可平移(视频逐帧换窗,颗粒才会动);平移回 extent 原点对齐
        let sampleRect = extent.offsetBy(dx: offset.x, dy: offset.y)
        var grain = random.cropped(to: sampleRect)
            .transformed(by: CGAffineTransform(translationX: -offset.x, y: -offset.y))
        // 轻微模糊让颗粒成团而非单像素噪点;半径随图尺寸缩放,预览/导出观感一致
        let blurRadius = min(max(min(extent.width, extent.height) / 2200, 0.5), 2.0)
        grain = apply("CIGaussianBlur", to: grain) { filter in
            filter.setValue(blurRadius, forKey: kCIInputRadiusKey)
        }.cropped(to: extent)

        // 去色,只留明暗噪声
        grain = apply("CIColorControls", to: grain) { filter in
            filter.setValue(0.0, forKey: kCIInputSaturationKey)
            filter.setValue(0.85, forKey: kCIInputContrastKey)
            filter.setValue(0.0, forKey: kCIInputBrightnessKey)
        }
        // 强制 alpha=1(随机噪声自带随机 alpha,会干扰蒙版混合)
        grain = apply("CIColorMatrix", to: grain) { filter in
            filter.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
            filter.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 1, w: 0), forKey: "inputBVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputAVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputBiasVector")
        }

        // 常量色 alpha 蒙版:alpha 决定颗粒浓度
        let alpha = min(max(amount, 0), 1) * 0.22
        guard let maskFilter = CIFilter(name: "CIConstantColorGenerator") else { return input }
        maskFilter.setValue(
            CIColor(red: 1, green: 1, blue: 1, alpha: CGFloat(alpha)),
            forKey: kCIInputColorKey)
        guard let mask = maskFilter.outputImage?.cropped(to: extent) else { return input }

        guard let blend = CIFilter(name: "CIBlendWithAlphaMask") else { return input }
        blend.setValue(grain, forKey: kCIInputImageKey)
        blend.setValue(input, forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return blend.outputImage ?? input
    }
}

// MARK: - 示例图(用户实拍照片,打包为 SamplePhoto 资源)

/// 没有照片时给风格预览用的示例图:实拍「彩虹湖畔」,
/// 打包在 Assets.xcassets/SamplePhoto.imageset。资源缺失时回退到
/// 简单的蓝白渐变,保证界面永远有图。静态缓存,只载入一次。
enum SampleImageFactory {
    private static let cached: UIImage = UIImage(named: "SamplePhoto") ?? makeFallbackImage()

    static func sampleImage() -> UIImage { cached }

    private static func makeFallbackImage() -> UIImage {
        let size = CGSize(width: 1200, height: 800)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let ctx = rendererContext.cgContext
            let colors = [
                UIColor(red: 0.75, green: 0.86, blue: 1.00, alpha: 1).cgColor,
                UIColor(red: 0.30, green: 0.55, blue: 0.92, alpha: 1).cgColor,
                UIColor(red: 0.08, green: 0.28, blue: 0.62, alpha: 1).cgColor,
            ] as CFArray
            guard let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 0.55, 1]) else { return }
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: size.height),
                options: [])
        }
    }
}
