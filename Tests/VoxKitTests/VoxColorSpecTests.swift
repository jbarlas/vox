import CoreGraphics
import XCTest
@testable import VoxKit

/// Text on Vox's glass meets WCAG AA (4.5:1) on every surface it can sit
/// on, glass included (`darkSurfaceLimit` / `lightSurfaceLimit`).
final class VoxColorSpecTests: XCTestCase {
    typealias Spec = VoxColorSpec
    typealias RGB = VoxColorSpec.RGB

    private func assertText(
        _ text: RGB, alpha: Double = 1, on surfaces: [RGB], _ name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for surface in surfaces {
            let ratio = Spec.contrast(text.over(surface, alpha: alpha), surface)
            XCTAssertGreaterThanOrEqual(
                ratio, Spec.minimumTextContrast,
                "\(name) on \(surface): \(String(format: "%.2f", ratio)):1", file: file, line: line
            )
        }
    }

    func testContrastFormula() {
        XCTAssertEqual(Spec.contrast(.white, .black), 21, accuracy: 0.001)
        XCTAssertEqual(Spec.contrast(.grey(0.5), .grey(0.5)), 1, accuracy: 0.001)
        // A known pair: #767676 on white is the classic 4.54:1.
        XCTAssertEqual(Spec.contrast(.grey(118.0 / 255), .white), 4.54, accuracy: 0.01)
    }

    func testAccentTextOnEveryGlassSurface() {
        assertText(Spec.accentTextDark, on: Spec.darkSurfaces, "dark-mode link")
        assertText(Spec.accentTextLight, on: Spec.lightSurfaces, "light-mode link")
    }

    func testHeadersAndQuietLabels() {
        assertText(Spec.headerTextDark.color, alpha: Spec.headerTextDark.alpha, on: Spec.darkSurfaces, "dark header")
        assertText(Spec.headerTextLight.color, alpha: Spec.headerTextLight.alpha, on: Spec.lightSurfaces, "light header")
        assertText(.white, alpha: Spec.quietTextAlpha, on: Spec.darkSurfaces, "dark pill label")
        assertText(.black, alpha: Spec.quietTextAlpha, on: Spec.lightSurfaces, "light pill label")
    }

    func testDestructiveText() {
        assertText(Spec.destructiveTextDark, on: Spec.darkSurfaces, "dark destructive")
        assertText(Spec.destructiveTextLight, on: Spec.lightSurfaces, "light destructive")
    }

    func testWarningText() {
        assertText(Spec.warningTextDark, on: Spec.darkSurfaces, "dark warning")
        assertText(Spec.warningTextLight, on: Spec.lightSurfaces, "light warning")
    }

    func testWhiteOnIndigoFills() {
        // Primary buttons, the selected sidebar row and mode row.
        XCTAssertGreaterThanOrEqual(Spec.contrast(.white, Spec.accent), Spec.minimumTextContrast)
        XCTAssertGreaterThanOrEqual(Spec.contrast(.white, Spec.accentTop), Spec.minimumTextContrast)
    }

    /// The old values fail: indigo text that blended into dark glass.
    func testOldAccentTextWouldFail() {
        let old = RGB(0.66, 0.66, 1.0)
        XCTAssertLessThan(Spec.contrast(old, Spec.darkSurfaceLimit), Spec.minimumTextContrast)
        XCTAssertLessThan(Spec.contrast(Spec.accent, Spec.darkSurfaceLimit), Spec.minimumTextContrast)
    }
}

final class SidebarChromeTests: XCTestCase {
    private let panel = CGRect(x: 8, y: 8, width: 212, height: 624)

    func testLightsInsetOnThePanel() {
        // Where macOS 26+ lays them out with a unified toolbar.
        XCTAssertTrue(SidebarChrome.contains(panel: panel, radius: 16, CGRect(x: 19, y: 19, width: 60, height: 14), margin: 4))
    }

    func testLightsInTheWindowCornerAreOffThePanel() {
        // Without a toolbar: inside the panel's bounding box, but in its
        // rounded corner — floating outside the glass.
        let lights = CGRect(x: 9, y: 9, width: 60, height: 14)
        XCTAssertTrue(panel.contains(lights))
        XCTAssertFalse(SidebarChrome.contains(panel: panel, radius: 16, lights))
    }

    func testOutsideAndEdgeCases() {
        XCTAssertFalse(SidebarChrome.contains(panel: panel, radius: 16, CGRect(x: 2, y: 30, width: 20, height: 10)))
        XCTAssertFalse(SidebarChrome.contains(panel: panel, radius: 16, CGRect(x: 30, y: 30, width: 20, height: 10), margin: 30))
        XCTAssertTrue(SidebarChrome.contains(panel: panel, radius: 0, CGRect(x: 8, y: 8, width: 10, height: 10)))
        // Bottom-right corner, same arc rule.
        XCTAssertFalse(SidebarChrome.contains(panel: panel, radius: 16, CGRect(x: 210, y: 622, width: 9, height: 9)))
    }
}
