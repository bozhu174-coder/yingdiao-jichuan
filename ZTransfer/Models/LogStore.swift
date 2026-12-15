import Foundation
import Combine
import UIKit

/// 全局诊断日志:一键分享全部日志便于远程排查。
/// append 可从任意线程调用。v5:写入合并(coalesce)——高频回调
/// (如有线 didAdd 一次枚举近两千条)先进缓冲,每 0.3 秒批量发布一次,
/// 连续重复行折叠为「×N」,不再逐条触发 UI 刷新、也不再刷满 2000 行上限
/// 把真正的关键日志挤掉。每行只有一个时间戳,由这里统一添加,
/// 调用方不要再自带时间戳。
final class LogStore: ObservableObject {
    @Published private(set) var lines: [String] = []

    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private let lock = NSLock()
    /// 待发布缓冲(任意线程写入,主线程 flush)
    private var pending: [String] = []
    private var flushScheduled = false
    private var droppedPending = 0
    private let maxLines = 2000
    /// 待发布缓冲上限:枚举/事件洪水时无界积压,flush 在主线程
    /// 一次合并数万行会冻结界面;超限丢弃并在 flush 时记一行。
    private let maxPending = 4000
    private let flushInterval: TimeInterval = 0.3

    func append(_ message: String) {
        lock.lock()
        if pending.count >= maxPending {
            droppedPending += 1
            lock.unlock()
            return
        }
        let stamp = formatter.string(from: Date())
        pending.append("[\(stamp)] \(message)")
        let shouldSchedule = !flushScheduled
        if shouldSchedule { flushScheduled = true }
        lock.unlock()
        guard shouldSchedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
            self?.flush()
        }
    }

    /// 主线程批量发布:折叠连续重复(忽略时间戳差异),封顶 maxLines。
    private func flush() {
        lock.lock()
        var batch = pending
        pending.removeAll()
        flushScheduled = false
        let dropped = droppedPending
        droppedPending = 0
        lock.unlock()
        if dropped > 0 {
            batch.append("[日志] 高频日志超限,已丢弃 \(dropped) 行")
        }
        guard !batch.isEmpty else { return }

        var merged: [String] = []
        var lastBody: String?
        var repeatCount = 0
        func body(of line: String) -> String {
            // 去掉 "[HH:mm:ss.SSS] " 前缀后比较正文
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return line }
            return String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        for line in batch {
            let text = body(of: line)
            if text == lastBody {
                repeatCount += 1
                if repeatCount >= 2, !merged.isEmpty {
                    merged[merged.count - 1] = "\(line) ×\(repeatCount)"
                }
            } else {
                lastBody = text
                repeatCount = 1
                merged.append(line)
            }
        }
        lines.append(contentsOf: merged)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    func clear() {
        lock.lock()
        pending.removeAll()
        lock.unlock()
        lines.removeAll()
        append("日志已清空")
    }

    var fullText: String {
        // 导出前先把缓冲里的日志刷出来,避免漏掉最近 0.3 秒的关键行
        if Thread.isMainThread { flush() }
        let header = """
        === 影调即传 v\(AppVersion.marketing) (build \(AppVersion.build)) 诊断日志 ===
        设备:\(UIDevice.current.model) / \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
        导出时间:\(Date())
        ============================

        """
        return header + lines.joined(separator: "\n")
    }
}
