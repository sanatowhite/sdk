import SwiftUI

/// Spacing scale — the SwiftUI equivalent of Android `:core-ui`'s spacing tokens.
///
/// Named steps instead of raw numbers so a layout review can say "this uses `l`, that
/// should be `m`" without diffing magic constants. Values are deliberately the same as the
/// Android side's token scale so a cross-platform screen diff is readable.
public enum AppSpacing: CaseIterable {
    case xxs
    case xs
    case s
    case m
    case l
    case xl
    case xxl

    public var value: CGFloat {
        switch self {
        case .xxs: return 2
        case .xs: return 4
        case .s: return 8
        case .m: return 16
        case .l: return 24
        case .xl: return 32
        case .xxl: return 48
        }
    }
}

extension View {
    public func appPadding(_ spacing: AppSpacing) -> some View {
        padding(spacing.value)
    }
}
