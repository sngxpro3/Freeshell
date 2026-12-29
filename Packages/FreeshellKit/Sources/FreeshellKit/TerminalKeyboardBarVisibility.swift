import Foundation

/// 终端快捷菜单（命令一键条 + 核心键行 + 符号行）的挂载判定。
///
/// v1.0.6 曾在 TerminalScreen 里无条件渲染一份 keyboardBar，又在
/// showsKeyboardBar 为真时条件渲染第二份，默认/焦点窗格整套菜单
/// 重复两遍，分屏非焦点窗格也藏不掉。判定收敛到这里：
/// 每个窗格至多挂载一份，分屏时只有焦点窗格挂载。
public enum TerminalKeyboardBarVisibility {
    /// 单个窗格是否挂载快捷菜单。
    public static func isVisible(showsKeyboardBar: Bool) -> Bool {
        showsKeyboardBar
    }

    /// 单个窗格实际挂载的快捷菜单份数，恒为 0 或 1。
    public static func renderedCount(showsKeyboardBar: Bool) -> Int {
        isVisible(showsKeyboardBar: showsKeyboardBar) ? 1 : 0
    }

    /// 分屏窗格是否挂载快捷菜单：未定焦点时先挂载（随后 onAppear
    /// 把焦点定到主窗格），定焦点后只有焦点窗格挂载。
    public static func splitPaneShowsKeyboardBar(focusedPaneID: UUID?,
                                                 paneID: UUID) -> Bool {
        focusedPaneID == nil || focusedPaneID == paneID
    }
}
