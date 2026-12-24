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
        assertText(Spec.secondaryTextDark.color, alpha: Spec.secondaryTextDark.alpha, on: Spec.darkSurfaces, "dark secondary")
        assertText(Spec.secondaryTextLight.color, alpha: Spec.secondaryTextLight.alpha, on: Spec.lightSurfaces, "light secondary")
    }

    /// The pill's bubble, on Vox's glass card: every text colour on every
    /// surface, and the volatile tail visibly dimmer than the settled words.
    func testPillBubbleText() {
        let dark = Spec.darkSurfaces, light = Spec.lightSurfaces
        assertText(.white, on: dark, "dark bubble final")
        assertText(.black, on: light, "light bubble final")
        assertText(Spec.secondaryTextDark.color, alpha: Spec.secondaryTextDark.alpha, on: dark, "dark bubble settled")
        assertText(Spec.secondaryTextLight.color, alpha: Spec.secondaryTextLight.alpha, on: light, "light bubble settled")
        assertText(Spec.previewTailTextDark.color, alpha: Spec.previewTailTextDark.alpha, on: dark, "dark bubble tail")
        assertText(Spec.previewTailTextLight.color, alpha: Spec.previewTailTextLight.alpha, on: light, "light bubble tail")
        assertText(Spec.accentTextDark, on: dark, "dark bubble cursor and Copy")
        assertText(Spec.accentTextLight, on: light, "light bubble cursor and Copy")
        XCTAssertLessThan(Spec.previewTailTextDark.alpha, Spec.secondaryTextDark.alpha)
        XCTAssertLessThan(Spec.previewTailTextLight.alpha, Spec.secondaryTextLight.alpha)
    }

    // Text on a control sits on the control's fill over the surface.

    private func layered(_ surfaces: [RGB], _ layers: [(RGB, Double)]) -> [RGB] {
        surfaces.map { surface in layers.reduce(surface) { $1.0.over($0, alpha: $1.1) } }
    }

    func testDestructiveTextOnItsCapsule() {
        let dark = layered(Spec.darkSurfaces, [Spec.destructiveFillDark])
        let light = layered(Spec.lightSurfaces, [Spec.destructiveFillLight])
        assertText(Spec.destructiveTextDark, on: dark, "dark destructive capsule")
        assertText(Spec.destructiveTextLight, on: light, "light destructive capsule")
    }

    func testSecondaryCapsuleText() {
        let top = Spec.controlFillTopStep
        assertText(.white, on: layered(Spec.darkSurfaces, [(.white, Spec.controlFillDark + top)]), "dark secondary capsule")
        assertText(.black, on: layered(Spec.lightSurfaces, [(.black, Spec.controlFillLight + top)]), "light secondary capsule")
        assertText(.black, on: layered(Spec.lightSurfaces, [(.black, Spec.controlFillLightIncreased + top)]), "light capsule, Increase Contrast")
    }

    /// Search matches and re-transcription additions: primary text on the
    /// tint over every surface, the text well included.
    func testTextOnHighlightFills() {
        let darkWells = Spec.darkSurfaces + [.grey(0.12)]
        let lightWells = Spec.lightSurfaces + [.white]
        for (name, dark, light) in [
            ("highlight", Spec.highlightFillDark, Spec.highlightFillLight),
            ("current match", Spec.currentMatchFillDark, Spec.currentMatchFillLight),
            ("added", Spec.addedFillDark, Spec.addedFillLight),
        ] {
            assertText(.white, on: layered(darkWells, [dark]), "dark \(name)")
            assertText(.black, on: layered(lightWells, [light]), "light \(name)")
            assertText(Spec.secondaryTextDark.color, alpha: Spec.secondaryTextDark.alpha, on: layered(darkWells, [dark]), "dark \(name), secondary")
            assertText(Spec.secondaryTextLight.color, alpha: Spec.secondaryTextLight.alpha, on: layered(lightWells, [light]), "light \(name), secondary")
        }
        // The old search highlight, yellow at 40%, fails in dark mode.
        XCTAssertLessThan(Spec.contrast(.white, RGB(1, 0.8, 0).over(Spec.darkSurfaceLimit, alpha: 0.4)), Spec.minimumTextContrast)
    }

    func testPressedCapsules() {
        let top = Spec.controlFillTopStep
        assertText(.white, on: layered(Spec.darkSurfaces, [(.white, Spec.controlFillDark + Spec.controlPressedStepDark + top)]), "dark pressed capsule")
        assertText(.black, on: layered(Spec.lightSurfaces, [(.black, Spec.controlFillLightIncreased + Spec.controlPressedStepLight + top)]), "light pressed capsule, Increase Contrast")
        let dark = Spec.destructiveFillDark, light = Spec.destructiveFillLight
        assertText(Spec.destructiveTextDark, on: layered(Spec.darkSurfaces, [(dark.color, dark.alpha * Spec.destructivePressedScale)]), "dark pressed destructive")
        assertText(Spec.destructiveTextLight, on: layered(Spec.lightSurfaces, [(light.color, light.alpha * Spec.destructivePressedScale)]), "light pressed destructive")
    }

    /// Light-mode Increase Contrast cards are whiter, so primary-on-white
    /// rules apply; dark-mode ones keep the normal fill (in `darkSurfaces`).
    func testIncreasedContrastCards() {
        let cards = [Spec.lightBackdropLimit, .grey(0.9)].map { RGB.white.over($0, alpha: Spec.cardFillLightIncreased.bottom) }
        assertText(Spec.secondaryTextLight.color, alpha: Spec.secondaryTextLight.alpha, on: cards, "light IC card secondary")
        assertText(Spec.accentTextLight, on: cards, "light IC card link")
        assertText(Spec.warningTextLight, on: cards, "light IC card warning")
    }

    func testPillLabels() {
        let darkTrack = layered(Spec.darkSurfaces, [(.white, Spec.pillTrackDark)])
        let lightTrack = layered(Spec.lightSurfaces, [(.black, Spec.pillTrackLight)])
        assertText(.white, alpha: Spec.quietTextAlphaDark, on: darkTrack, "dark pill label")
        assertText(.black, alpha: Spec.quietTextAlphaLight, on: lightTrack, "light pill label")
        assertText(.black, on: layered(Spec.lightSurfaces, [(.black, Spec.pillTrackLightIncreased)]), "light pill, Increase Contrast")
        // Selected: primary text on the raised pill.
        assertText(.white, on: layered(Spec.darkSurfaces, [(.white, Spec.pillTrackDark), (.white, Spec.pillSelectedDark)]), "dark selected pill")
        assertText(.black, on: layered(Spec.lightSurfaces, [(.black, Spec.pillTrackLight), (.white, 1)]), "light selected pill")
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
    func testLightsSitInsideThePanelCorner() {
        let panel = SidebarChrome.defaultPanel(width: 212, height: 640)
        XCTAssertEqual(panel, CGRect(x: 8, y: 8, width: 212, height: 624))
        let sizes = Array(repeating: CGSize(width: 14, height: 16), count: 3)
        let origins = SidebarChrome.lightOrigins(panel: panel, sizes: sizes, spacing: 6)
        XCTAssertEqual(origins, [CGPoint(x: 20, y: 20), CGPoint(x: 40, y: 20), CGPoint(x: 60, y: 20)])
        let row = zip(origins, sizes).map { CGRect(origin: $0, size: $1) }.reduce(CGRect.null) { $0.union($1) }
        XCTAssertTrue(SidebarChrome.contains(panel: panel, radius: 16, row, margin: 4))
        // AppKit's default spot, the window's own corner, is off the panel.
        XCTAssertFalse(SidebarChrome.contains(panel: panel, radius: 16, CGRect(x: 7, y: 6, width: 54, height: 16)))
    }

    func testRightToLeftMirrorsTheRowWithCloseNearestTheCorner() {
        let panel = SidebarChrome.defaultPanel(width: 212, height: 640, windowWidth: 900, rightToLeft: true)
        XCTAssertEqual(panel, CGRect(x: 680, y: 8, width: 212, height: 624))
        let sizes = Array(repeating: CGSize(width: 14, height: 16), count: 3)
        let origins = SidebarChrome.lightOrigins(panel: panel, sizes: sizes, spacing: 6, rightToLeft: true)
        // Close, minimise, zoom from the right: 12 pt in from the panel's right edge (892).
        XCTAssertEqual(origins, [CGPoint(x: 866, y: 20), CGPoint(x: 846, y: 20), CGPoint(x: 826, y: 20)])
        let frames = zip(origins, sizes).map { CGRect(origin: $0, size: $1) }
        // They don't touch or overlap.
        XCTAssertEqual(SidebarChrome.spacing(between: frames[0], and: frames[1]), 6)
        XCTAssertEqual(SidebarChrome.spacing(between: frames[1], and: frames[2]), 6)
        let row = frames.reduce(CGRect.null) { $0.union($1) }
        XCTAssertTrue(SidebarChrome.contains(panel: panel, radius: 16, row, margin: 4))
    }

    func testSpacingReadsEitherOrder() {
        let close = CGRect(x: 60, y: 0, width: 14, height: 16)
        let minimise = CGRect(x: 40, y: 0, width: 14, height: 16)
        XCTAssertEqual(SidebarChrome.spacing(between: close, and: minimise), 6)
        XCTAssertEqual(SidebarChrome.spacing(between: minimise, and: close), 6)
    }

    func testLightsKeepEachButtonsSizeAndCentreTheRow() {
        let panel = CGRect(x: 8, y: 8, width: 200, height: 400)
        let origins = SidebarChrome.lightOrigins(
            panel: panel, sizes: [CGSize(width: 14, height: 16), CGSize(width: 12, height: 12), CGSize(width: 14, height: 16)], spacing: 8
        )
        XCTAssertEqual(origins, [CGPoint(x: 20, y: 20), CGPoint(x: 42, y: 22), CGPoint(x: 62, y: 20)])
    }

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
