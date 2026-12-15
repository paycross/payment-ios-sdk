#if os(iOS)
import XCTest
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
final class DefaultPaletteContrastTests: XCTestCase {

    func testTheDefaultColoursKeepTheirContrastInLightAndDark() throws {
        for (mode, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let surface = try color(UIColor.systemGroupedBackground, traits)
            let component = try color(UIColor.secondarySystemGroupedBackground, traits)
            let label = try color(UIColor.label, traits)
            let secondary = try color(DefaultColors.secondaryText, traits)
            let error = try color(DefaultColors.error, traits)
            let border = try color(DefaultColors.border, traits)
            let tint = banner(error, over: surface)

            let pairs: [(String, PayCrossColor, PayCrossColor, Double)] = [
                ("label on the surface", label, surface, 4.5),
                ("label on the component", label, component, 4.5),
                ("secondary text on the surface", secondary, surface, 4.5),
                ("secondary text on the component", secondary, component, 4.5),
                ("error on the surface", error, surface, 4.5),
                ("error on the component", error, component, 4.5),
                ("error on the banner", error, tint, 4.5),
                ("border on the surface", border, surface, 3.0),
                ("border on the component", border, component, 3.0),
            ]
            for (pair, text, background, minimum) in pairs {
                let ratio = AppearanceResolver.contrastRatio(text, background)
                XCTAssertGreaterThanOrEqual(
                    ratio, minimum,
                    "\(pair) is \(String(format: "%.2f", ratio)):1 in \(mode), below \(minimum):1"
                )
            }
        }
    }

    func testTheViewsResolveTheDefaultColoursWithNoMerchantAppearance() throws {
        let style = AppearanceStyle.unstyled
        let roles: [(String, UIColor, UIColor)] = [
            ("secondary text", style.secondaryTextColor, DefaultColors.secondaryText),
            ("error", style.errorColor, DefaultColors.error),
            ("component border", style.componentBorderColor, DefaultColors.border),
        ]
        for (mode, interface) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            let traits = UITraitCollection(userInterfaceStyle: interface)
            for (role, resolved, expected) in roles {
                let actual = try color(resolved, traits)
                let fallback = try color(expected, traits)
                XCTAssertEqual(actual, fallback, "\(role) in \(mode) is not the default colour")
            }
        }
    }

    private func color(_ color: UIColor, _ traits: UITraitCollection) throws -> PayCrossColor {
        try XCTUnwrap(color.resolvedColor(with: traits).payCrossColor)
    }

    private func banner(_ tint: PayCrossColor, over surface: PayCrossColor) -> PayCrossColor {
        func mixed(_ shift: UInt32) -> UInt8 {
            let tinted = Double((tint.argb >> shift) & 0xFF)
            let base = Double((surface.argb >> shift) & 0xFF)
            return UInt8((base * 0.9 + tinted * 0.1).rounded())
        }
        return PayCrossColor(red: mixed(16), green: mixed(8), blue: mixed(0))
    }
}
#endif
