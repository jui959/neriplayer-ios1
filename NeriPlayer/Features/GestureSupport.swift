import SwiftUI

// MARK: - iOS 側滑返回 / 彈窗右滑關閉
/// 給 sheet / 全屏彈層內容新增系統風格「左邊緣右滑關閉」手勢：
/// 僅當手指從螢幕左邊緣（預設 44pt 內）開始、以水平向右滑動為主且位移足夠時才觸發，
/// 不會干擾列表滾動、橫向封面滑動、Slider 拖動等手勢。
struct SwipeBackToDismiss: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    var edgeWidth: CGFloat = 44
    var threshold: CGFloat = 72

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 18, coordinateSpace: .local)
                    .onEnded { value in
                        guard value.startLocation.x <= edgeWidth else { return }
                        guard value.translation.width >= threshold else { return }
                        guard abs(value.translation.height) <= abs(value.translation.width) * 1.4 else { return }
                        dismiss()
                    }
            )
    }
}

extension View {
    /// 左邊緣右滑關閉（適配 iOS 返回手勢）
    func swipeBackToDismiss(edgeWidth: CGFloat = 44, threshold: CGFloat = 72) -> some View {
        modifier(SwipeBackToDismiss(edgeWidth: edgeWidth, threshold: threshold))
    }
}
