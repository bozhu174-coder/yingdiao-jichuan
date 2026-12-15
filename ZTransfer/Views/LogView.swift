import SwiftUI
import UIKit

/// 诊断日志:远程调试的生命线,一键分享全部日志
struct LogView: View {
    @EnvironmentObject private var log: LogStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var isPhoneLayout: Bool { sizeClass == .compact || vSizeClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: isPhoneLayout ? 8 : 12) {
                ShareLink(item: log.fullText) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text("分享日志").fontWeight(.semibold)
                    }
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, isPhoneLayout ? 14 : 16)
                    // 手机触控高度 ≥44pt(原约 40)
                    .frame(minHeight: isPhoneLayout ? 44 : nil)
                    .padding(.vertical, isPhoneLayout ? 0 : 10)
                    .background(Theme.accent).foregroundColor(.white)
                    .contentShape(Rectangle())
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Button {
                    UIPasteboard.general.string = log.fullText
                    log.append("日志已复制到剪贴板")
                } label: {
                    Text("复制").fontWeight(.medium).lineLimit(1)
                        .padding(.horizontal, isPhoneLayout ? 14 : 16)
                        .frame(minHeight: isPhoneLayout ? 44 : nil)
                        .padding(.vertical, isPhoneLayout ? 0 : 10)
                        .background(Theme.chip).foregroundColor(Theme.ink)
                        .contentShape(Rectangle())
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Spacer(minLength: 0)
                Button("清空") { log.clear() }.foregroundColor(Theme.danger)
                    // 手机:纯文字钮触控区 ≥52×44(原约 32×20)
                    .frame(minWidth: isPhoneLayout ? 52 : nil,
                           minHeight: isPhoneLayout ? 44 : nil)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, isPhoneLayout ? 12 : 16)
            .padding(.vertical, isPhoneLayout ? 8 : 16)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(log.lines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(Theme.ink)
                                // 长路径/URL 在手机窄屏完整换行不溢出,
                                // 可长按选中复制单行
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(.horizontal, isPhoneLayout ? 12 : 16)
                    .padding(.bottom, 16)
                }
                .onChange(of: log.lines.count) { _, _ in
                    if let last = log.lines.indices.last {
                        withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
            }
        }
        .background(Theme.background)
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
    }
}
