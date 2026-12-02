import SwiftUI

/// Semantic colour + shape tokens for AppKit's standard components.
///
/// Android's `:core-ui` uses Material 3 dynamic colour; SwiftUI's equivalent is "let the
/// system palette do the work and only override the semantic accents". So most tokens here
/// are semantic (`danger`, `success`) rather than a full palette, and the surface token
/// defaults to a system colour so Dark Mode works with zero configuration.
public struct AppTheme: Sendable {
    public var accent: Color
    public var danger: Color
    public var success: Color
    public var warning: Color
    public var surface: Color
    public var onSurface: Color
    public var onSurfaceMuted: Color
    public var cornerRadius: CGFloat

    public init(
        accent: Color = .accentColor,
        danger: Color = Color(red: 0.784, green: 0.157, blue: 0.157),
        success: Color = Color(red: 0.086, green: 0.639, blue: 0.290),
        warning: Color = Color(red: 0.953, green: 0.545, blue: 0.000),
        surface: Color = AppTheme.systemSurface,
        onSurface: Color = .primary,
        onSurfaceMuted: Color = .secondary,
        cornerRadius: CGFloat = 12
    ) {
        self.accent = accent
        self.danger = danger
        self.success = success
        self.warning = warning
        self.surface = surface
        self.onSurface = onSurface
        self.onSurfaceMuted = onSurfaceMuted
        self.cornerRadius = cornerRadius
    }

    public static let standard = AppTheme()

    /// UIKit/AppKit-free fallback keeps this file compiling on a host with neither
    /// framework (there is none in practice, but the branch makes the intent explicit).
    public static var systemSurface: Color {
        #if canImport(UIKit)
        return Color(UIColor.secondarySystemBackground)
        #elseif canImport(AppKit)
        return Color(NSColor.windowBackgroundColor)
        #else
        return Color.gray.opacity(0.1)
        #endif
    }
}

private struct AppThemeKey: EnvironmentKey {
    static let defaultValue = AppTheme.standard
}

extension EnvironmentValues {
    public var appTheme: AppTheme {
        get { self[AppThemeKey.self] }
        set { self[AppThemeKey.self] = newValue }
    }
}

extension View {
    public func appTheme(_ theme: AppTheme) -> some View {
        environment(\.appTheme, theme)
    }
}
