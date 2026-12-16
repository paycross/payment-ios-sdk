#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import PayCross
@testable import PayCrossCore

@MainActor
final class CardFormAccessibilityContractTests: XCTestCase {
    private let host = ViewHost()
    private let card = SavedCard(id: "card_1", brand: .visa, last4: "1111", expiryLabel: "12/30")

    private func picker(_ selection: CardEntrySource) -> SavedCardPicker {
        SavedCardPicker(
            cards: [card],
            selection: selection,
            allowsRemoval: false,
            isPaying: false,
            onSelect: { _ in },
            onRemoveRequested: { _ in }
        )
    }

    private func pickerHeight(_ size: DynamicTypeSize) -> CGFloat {
        UIHostingController(
            rootView: picker(.newCard).payCrossTypeScale(.unstyled).dynamicTypeSize(size)
        )
        .sizeThatFits(in: CGSize(width: 350, height: CGFloat.greatestFiniteMagnitude)).height
    }

    private func render(_ selection: CardEntrySource, style: AppearanceStyle) -> UIImage {
        let window = host(
            picker(selection)
                .padding(20)
                .background(Color(.systemGroupedBackground))
                .payCrossTypeScale(style)
        )
        return UIGraphicsImageRenderer(bounds: window.bounds).image { window.layer.render(in: $0.cgContext) }
    }

    func testASavedCardRowKeepsA44ptTargetAtTheSmallestTextAndGrowsWithTheText() {
        let smallest = pickerHeight(.xSmall)
        let large = pickerHeight(.large)
        let largest = pickerHeight(.accessibility3)
        XCTAssertGreaterThanOrEqual(smallest, 96 - 0.5)
        XCTAssertGreaterThan(largest, large + 40)
    }

    func testTheSelectedSavedCardIsMarkedByShapeNotOnlyColour() throws {
        let color = PayCrossColor(red: 0x1A, green: 0x73, blue: 0xE8)
        let appearance = PayCrossAppearance(
            light: PayCrossColors(brand: color, icon: color),
            dark: PayCrossColors(brand: color, icon: color)
        )
        let style = AppearanceStyle(resolved: AppearanceResolver.resolve(appearance: appearance))
        let selected = render(.saved(card), style: style)
        let unselected = render(.newCard, style: style)
        XCTAssertGreaterThan(try differingPixels(selected, unselected), 0)
    }
}
#endif
